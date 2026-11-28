//
//  TidyGameNames.swift
//  ManicEmu
//
//  "Tidy Game Names": hide bracketed tags such as (USA) or [!] from the names shown in the
//  game lists and on the game page. Display only: the stored name is never changed, and
//  searching, cover and metadata lookups keep using `Game.displayName`.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation

enum TidyGameNames {
    private static let settingKey = "tidyGameNames"
    /// Set on a game when the user renames it, so their own name is shown exactly as typed.
    static let userRenameKey = "aliasIsUserRename"

    static var settingTitle: String {
        NSLocalizedString("TidyGameNames", value: "Tidy Game Names", comment: "Setting")
    }

    static var settingDetail: String {
        NSLocalizedString("TidyGameNamesDetail",
                          value: "Hide text in brackets from game names, like (USA) or [!].",
                          comment: "Setting description")
    }

    // Cached: game cells read this for every name they show.
    private static var cachedIsEnabled: Bool?

    static var isEnabled: Bool {
        if let cachedIsEnabled { return cachedIsEnabled }
        let value = Settings.defalut.getExtraBool(key: settingKey) ?? false
        cachedIsEnabled = value
        return value
    }

    static func setEnabled(_ isOn: Bool) {
        cachedIsEnabled = isOn
        Settings.defalut.updateExtra(key: settingKey, value: isOn)
        // Both game lists reload their cells on this notification.
        NotificationCenter.default.post(name: R.NotificationName.GameListStyleChange, object: nil)
    }

    /// Removes every (…) and […] group and the spaces before it:
    /// "Game name (USA) [!]", "Game name (USA)[!]", "Game name [SGSJD]" and "Game name[DKDF]"
    /// all become "Game name". Nested groups are removed whole. An unclosed bracket is kept,
    /// and a name that is nothing but brackets is returned unchanged.
    static func tidy(_ name: String) -> String {
        let characters = Array(name)
        var result = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "(" || character == "[", let end = closingIndex(in: characters, from: index) {
                while result.last?.isWhitespace == true {
                    result.removeLast()
                }
                index = end + 1
                continue
            }
            result.append(character)
            index += 1
        }
        let tidied = result
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return tidied.isEmpty ? name : tidied
    }

    /// Index of the bracket that closes the group opened at `start`, allowing nested groups.
    private static func closingIndex(in characters: [Character], from start: Int) -> Int? {
        var stack = [Character]()
        for index in start..<characters.count {
            switch characters[index] {
            case "(": stack.append(")")
            case "[": stack.append("]")
            case ")", "]":
                guard stack.last == characters[index] else { return nil }
                stack.removeLast()
                if stack.isEmpty { return index }
            default: break
            }
        }
        return nil
    }
}

extension Game {
    /// The name shown in the game lists, the game page and play history. Tidied when
    /// "Tidy Game Names" is on, except for names the user typed when renaming the game.
    /// Use `displayName` for anything else (search, cover and metadata lookups).
    var listName: String {
        let name = displayName
        guard TidyGameNames.isEnabled else { return name }
        if aliasName != nil, getExtraBool(key: TidyGameNames.userRenameKey) == true {
            return name
        }
        return TidyGameNames.tidy(name)
    }

    /// Marks `aliasName` as typed by the user. Call inside the write that sets the alias.
    func markAliasAsUserRename() {
        let key = TidyGameNames.userRenameKey
        if let extras, let data = Self.updateExtra(extras: extras, key: key, value: true) {
            self.extras = data
        } else if let data = [key: true].jsonData() {
            self.extras = data
        }
    }
}
