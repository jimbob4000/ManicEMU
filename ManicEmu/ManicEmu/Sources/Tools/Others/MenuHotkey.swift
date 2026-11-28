//
//  MenuHotkey.swift
//  ManicEmu
//
//  Open the in-game menu by holding a button combination on any controller.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import GameController

/// A physical controller button that can be part of the menu hotkey. The controller mapping
/// does not apply, so one hotkey works for every system.
enum HotkeyButton: String, CaseIterable {
    // Declaration order is the display order: "L1 + R1 + Start".
    case l1, r1, l2, r2, l3, r3, start, select, a, b, x, y, up, down, left, right

    var title: String {
        switch self {
        case .start: "Start"
        case .select: "Select"
        case .l1: "L1"
        case .r1: "R1"
        case .l2: "L2"
        case .r2: "R2"
        case .l3: "L3"
        case .r3: "R3"
        case .a: "A"
        case .b: "B"
        case .x: "X"
        case .y: "Y"
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        }
    }

    func isPressed(on controller: GCController) -> Bool {
        let profile = controller.physicalInputProfile
        if let pad = profile.dpads[GCInputDirectionPad] {
            switch self {
            case .up: return pad.up.isPressed
            case .down: return pad.down.isPressed
            case .left: return pad.left.isPressed
            case .right: return pad.right.isPressed
            default: break
            }
        }
        let name: String
        switch self {
        case .start: name = GCInputButtonMenu
        case .select: name = GCInputButtonOptions
        case .l1: name = GCInputLeftShoulder
        case .r1: name = GCInputRightShoulder
        case .l2: name = GCInputLeftTrigger
        case .r2: name = GCInputRightTrigger
        case .l3: name = GCInputLeftThumbstickButton
        case .r3: name = GCInputRightThumbstickButton
        case .a: name = GCInputButtonA
        case .b: name = GCInputButtonB
        case .x: name = GCInputButtonX
        case .y: name = GCInputButtonY
        case .up, .down, .left, .right: return false
        }
        return profile.buttons[name]?.isPressed ?? false
    }

    /// Buttons currently held on the controller.
    static func pressed(on controller: GCController) -> Set<HotkeyButton> {
        Set(allCases.filter { $0.isPressed(on: controller) })
    }

    /// "L1 + R1 + Start", in a fixed order.
    static func title(for buttons: Set<HotkeyButton>) -> String {
        allCases.filter { buttons.contains($0) }.map(\.title).joined(separator: " + ")
    }
}

/// The "Menu Hotkey" setting: off, a preset combination, or a recorded custom one.
enum MenuHotkey: String, CaseIterable {
    case off, startSelect, l3r3, l1r1Start, custom

    private static let settingKey = "menuHotkey"
    private static let customKey = "menuHotkeyCustom"
    /// How long the combination must be held before the menu opens.
    static let holdDuration: TimeInterval = 0.5

    static var settingTitle: String {
        NSLocalizedString("MenuHotkey", value: "Menu Hotkey", comment: "Controller setting")
    }

    static var settingDetail: String {
        NSLocalizedString("MenuHotkeyDetail",
                          value: "Open the game menu by holding a button combination on any controller.",
                          comment: "Controller setting description")
    }

    // Cached so the in-game check doesn't read the database several times a second.
    private static var cachedCurrent: MenuHotkey?
    private static var cachedCustomButtons: Set<HotkeyButton>?

    static var current: MenuHotkey {
        if let cachedCurrent { return cachedCurrent }
        let value = Settings.defalut.getExtraString(key: settingKey).flatMap(MenuHotkey.init(rawValue:)) ?? .off
        cachedCurrent = value
        return value
    }

    static var customButtons: Set<HotkeyButton> {
        if let cachedCustomButtons { return cachedCustomButtons }
        let raw = Settings.defalut.getExtraString(key: customKey) ?? ""
        let buttons = Set(raw.split(separator: ",").compactMap { HotkeyButton(rawValue: String($0)) })
        cachedCustomButtons = buttons
        return buttons
    }

    static func setCurrent(_ value: MenuHotkey) {
        cachedCurrent = value
        Settings.defalut.updateExtra(key: settingKey, value: value.rawValue)
    }

    static func setCustomButtons(_ buttons: Set<HotkeyButton>) {
        cachedCustomButtons = buttons
        let raw = HotkeyButton.allCases.filter { buttons.contains($0) }.map(\.rawValue).joined(separator: ",")
        Settings.defalut.updateExtra(key: customKey, value: raw)
    }

    var buttons: Set<HotkeyButton> {
        switch self {
        case .off: []
        case .startSelect: [.start, .select]
        case .l3r3: [.l3, .r3]
        case .l1r1Start: [.l1, .r1, .start]
        case .custom: Self.customButtons
        }
    }

    var title: String {
        switch self {
        case .off: NSLocalizedString("MenuHotkeyOff", value: "Off", comment: "Menu hotkey option")
        case .custom: NSLocalizedString("MenuHotkeyCustom", value: "Custom", comment: "Menu hotkey option")
        default: HotkeyButton.title(for: buttons)
        }
    }

    /// Short text for the settings row.
    static var summary: String {
        let value = current
        if value == .custom {
            let buttons = customButtons
            return buttons.count >= 2 ? HotkeyButton.title(for: buttons) : MenuHotkey.off.title
        }
        return value.title
    }
}

/// iOS uses the Select button (Create/Share on some controllers) for screenshots and screen
/// recording, so holding it never reaches the app. While claimed, iOS leaves the button to
/// the app; `release()` gives it back. The Home button is handled the same way by DeltaCore.
final class SelectButtonClaim {
    private var claimed: [ObjectIdentifier: (element: GCControllerElement, previous: GCControllerElement.SystemGestureState)] = [:]

    /// Claims Select on every connected controller not claimed yet (controllers can connect mid-game).
    func claim() {
        for controller in GCController.controllers() {
            guard let button = controller.physicalInputProfile.buttons[GCInputButtonOptions] else { continue }
            let key = ObjectIdentifier(button)
            guard claimed[key] == nil else { continue }
            claimed[key] = (button, button.preferredSystemGestureState)
            button.preferredSystemGestureState = .disabled
        }
    }

    func release() {
        for (element, previous) in claimed.values {
            element.preferredSystemGestureState = previous
        }
        claimed.removeAll()
    }

    deinit {
        release()
    }
}

/// Watches connected controllers during a game and calls `trigger` once the menu hotkey
/// has been held for `MenuHotkey.holdDuration`. Reads the physical buttons directly, so
/// buttons the current system doesn't use still count.
final class MenuHotkeyMonitor {
    /// Return false while the menu can't open (paused, a sheet is showing, …).
    var shouldTrigger: () -> Bool = { true }
    var trigger: () -> Void = {}

    private var timer: Timer?
    private var heldSince: Date?
    private let selectClaim = SelectButtonClaim()
    /// After triggering, wait until the buttons are let go before it can trigger again.
    private var waitingForRelease = false

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        heldSince = nil
        waitingForRelease = false
        selectClaim.release()
    }

    deinit {
        timer?.invalidate()
    }

    private func tick() {
        let combo = MenuHotkey.current.buttons
        // Only take Select away from iOS when the hotkey needs it.
        if combo.count >= 2, combo.contains(.select) {
            selectClaim.claim()
        } else {
            selectClaim.release()
        }
        guard combo.count >= 2 else {
            heldSince = nil
            return
        }
        let isHeld = GCController.controllers().contains { controller in
            combo.allSatisfy { $0.isPressed(on: controller) }
        }
        guard isHeld else {
            heldSince = nil
            waitingForRelease = false
            return
        }
        guard !waitingForRelease else { return }
        guard let heldSince else {
            heldSince = Date()
            return
        }
        if Date().timeIntervalSince(heldSince) >= MenuHotkey.holdDuration, shouldTrigger() {
            waitingForRelease = true
            self.heldSince = nil
            trigger()
        }
    }
}

/// Records a custom hotkey: the user holds 2 or 3 buttons together, then lets go.
final class MenuHotkeyRecorder {
    enum Result {
        case recorded(Set<HotkeyButton>)
        /// Fewer than 2 or more than 3 buttons were pressed together.
        case invalid
        case timedOut
    }

    private var timer: Timer?
    private var largestSet = Set<HotkeyButton>()
    /// Buttons already held when recording started (e.g. the A press that started it).
    /// They don't count until they have been let go.
    private var ignored = Set<HotkeyButton>()
    private var startDate = Date()
    /// Holding Select would otherwise take a screenshot or start a recording.
    private let selectClaim = SelectButtonClaim()
    private var completion: ((Result) -> Void)?
    private static let timeout: TimeInterval = 10

    static var hasController: Bool {
        !GCController.controllers().isEmpty
    }

    func start(completion: @escaping (Result) -> Void) {
        stop()
        self.completion = completion
        largestSet = []
        ignored = currentlyPressed()
        startDate = Date()
        selectClaim.claim()
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        completion = nil
        selectClaim.release()
    }

    deinit {
        timer?.invalidate()
    }

    private func currentlyPressed() -> Set<HotkeyButton> {
        var pressed = Set<HotkeyButton>()
        for controller in GCController.controllers() {
            let buttons = HotkeyButton.pressed(on: controller)
            if buttons.count > pressed.count { pressed = buttons }
        }
        return pressed
    }

    private func tick() {
        var pressed = currentlyPressed()
        ignored.formIntersection(pressed)
        pressed.subtract(ignored)
        if pressed.count > largestSet.count {
            largestSet = pressed
        }
        if pressed.isEmpty, !largestSet.isEmpty {
            // Let go: the most buttons held together is the combination.
            finish(largestSet.count >= 2 && largestSet.count <= 3 ? .recorded(largestSet) : .invalid)
        } else if largestSet.isEmpty, Date().timeIntervalSince(startDate) > Self.timeout {
            finish(.timedOut)
        }
    }

    private func finish(_ result: Result) {
        let completion = completion
        stop()
        completion?(result)
    }
}
