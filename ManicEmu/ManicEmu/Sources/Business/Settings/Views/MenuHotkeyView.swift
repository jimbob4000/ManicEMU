//
//  MenuHotkeyView.swift
//  ManicEmu
//
//  Settings sheet for the "Menu Hotkey" controller option.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import UIKit

class MenuHotkeyView: BaseView {
    private let showClose: Bool
    /// Called after the setting changes, so the settings row can update its summary.
    var didChange: (() -> Void)?

    private let recorder = MenuHotkeyRecorder()
    private var isRecording = false
    private var focusWasEnabled = true

    private lazy var listPageView: ASListPageView = {
        let view = ASListPageView(getListPage())
        view.didActionOccurred = { [weak self] action in
            self?.handleAction(action)
        }
        return view
    }()

    required init?(parameters: Any...) {
        showClose = parameters.compactMap({ $0 as? Bool }).first ?? true
        super.init(frame: .zero)
        addSubview(listPageView)
        listPageView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
    }

    convenience init(showClose: Bool) {
        self.init(parameters: showClose)!
    }

    @MainActor required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        recorder.stop()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopRecording()
        }
    }

    // MARK: - Page

    private static var icon: ASIcon {
        .symbol(.gamecontroller, weight: .semibold, colors: [R.Color.Green])
    }

    private func getListPage() -> ASListPage {
        var navigation = ASListPage.Navigation.defaultNavigation(title: MenuHotkey.settingTitle,
                                                                 titleIcon: Self.icon)
        navigation.enableClose = showClose
        return ASListPage(
            navigation: navigation,
            sections: getSections(),
            backgroundColor: .clear,
            listInsets: .insets(bottom: R.Size.ContentInsetBottomForSettingPage(showAsDetail: (UIDevice.isPad && !showClose) || UIDevice.isPhoneDuoInnerFullScreen)),
            pageInsets: .insets(top: showClose ? R.Size.SheetGrabberTopInset : R.Size.ContentInsetTop(window: hostingWindow))
        )
    }

    private func infoHeader(title: String, info: String) -> ASListPage.Supplementary {
        .texts([
            .init(attributes: .init(text: title,
                                    color: R.Color.LabelSecondary,
                                    font: R.Font.Subheadline(emphasis: true))),
            .init(attributes: .init(text: info,
                                    color: R.Color.LabelSecondary,
                                    font: R.Font.Footnote(),
                                    numberOfLines: 0),
                  textIcons: [.init(icon: .symbolImage(R.image.infoFill_iconSymbols()),
                                    iconSize: 14)])
        ], pin: false)
    }

    private func getSections() -> [ASListPage.Section] {
        let current = MenuHotkey.current
        let options = MenuHotkey.allCases.map { option -> ASListPage.Cell in
            var detail: String?
            if option == .custom {
                let buttons = MenuHotkey.customButtons
                detail = buttons.count >= 2
                    ? HotkeyButton.title(for: buttons)
                    : NSLocalizedString("MenuHotkeyCustomDetail", value: "Choose your own 2 or 3 buttons", comment: "")
            } else if option == .startSelect {
                detail = NSLocalizedString("MenuHotkeyStartSelectDetail", value: "During games, Select no longer takes screenshots or recordings.", comment: "")
            } else if option == .l3r3 {
                detail = NSLocalizedString("MenuHotkeyL3R3Detail", value: "Press both sticks in. Least likely to clash with games.", comment: "")
            }
            return .iconTitleDetailRadioCell(title: option.title, detail: detail, isSelected: option == current)
        }
        var sections = [ASListPage.Section(
            cells: options,
            header: infoHeader(
                title: NSLocalizedString("MenuHotkeyCombination", value: "Combination", comment: ""),
                info: NSLocalizedString("MenuHotkeyInfo",
                                        value: "In a game, hold the buttons together for half a second to open the menu. Works with every controller, alongside its Home button. The game also sees the buttons while you hold them.",
                                        comment: "")
            )
        )]
        if current == .custom {
            let recordTitle = isRecording
                ? NSLocalizedString("MenuHotkeyWaiting", value: "Hold 2 or 3 buttons, then let go…", comment: "")
                : NSLocalizedString("MenuHotkeyRecord", value: "Record Buttons", comment: "")
            let buttons = MenuHotkey.customButtons
            sections.append(ASListPage.Section(
                cells: [.iconTitleChevronCell(icon: .symbol(.recordCircle, colors: [isRecording ? R.Color.Green : R.Color.Red]),
                                              title: recordTitle,
                                              titleColor: isRecording ? R.Color.Green : R.Color.LabelPrimary,
                                              chevronTitle: isRecording || buttons.count < 2 ? nil : HotkeyButton.title(for: buttons))],
                header: infoHeader(
                    title: NSLocalizedString("MenuHotkeyCustomTitle", value: "Custom Buttons", comment: ""),
                    info: NSLocalizedString("MenuHotkeyRecordInfo",
                                            value: "Tap Record, then on your controller hold the buttons you want together and let go.",
                                            comment: "")
                )
            ))
        }
        return sections
    }

    private func reload() {
        listPageView.sections = getSections()
    }

    // MARK: - Actions

    private func handleAction(_ action: ASListPage.Action) {
        if let navigationValue = action.navigationValue {
            if navigationValue.isTapClose {
                hide()
            }
        } else if let (indexPath, _, _) = action.normalItemValue {
            if indexPath.section == 0 {
                let option = MenuHotkey.allCases[indexPath.row]
                guard option != MenuHotkey.current || option == .custom else { return }
                MenuHotkey.setCurrent(option)
                didChange?()
                reload()
                if option == .custom, MenuHotkey.customButtons.count < 2 {
                    startRecording()
                }
            } else if indexPath.section == 1 {
                isRecording ? stopRecording() : startRecording()
            }
        }
    }

    private func startRecording() {
        guard MenuHotkeyRecorder.hasController else {
            UIView.makeToast(message: NSLocalizedString("MenuHotkeyNoController", value: "Connect a controller first.", comment: ""))
            return
        }
        isRecording = true
        // Button presses must not move the selection or close the sheet while recording.
        focusWasEnabled = FocusSystem.shared.isEnabled
        FocusSystem.shared.isEnabled = false
        reload()
        recorder.start { [weak self] result in
            guard let self else { return }
            self.finishRecording()
            switch result {
            case .recorded(let buttons):
                MenuHotkey.setCustomButtons(buttons)
                MenuHotkey.setCurrent(.custom)
                self.didChange?()
                self.reload()
            case .invalid:
                UIView.makeToast(message: NSLocalizedString("MenuHotkeyInvalid", value: "Hold 2 or 3 buttons together, then let go.", comment: ""))
            case .timedOut:
                break
            }
        }
    }

    private func stopRecording() {
        guard isRecording else { return }
        recorder.stop()
        finishRecording()
    }

    private func finishRecording() {
        isRecording = false
        FocusSystem.shared.isEnabled = focusWasEnabled
        reload()
    }
}

extension MenuHotkeyView: ShowableView {
    static func show(didChange: (() -> Void)? = nil) {
        Self.show(parameters: true)?.didChange = didChange
    }
}
