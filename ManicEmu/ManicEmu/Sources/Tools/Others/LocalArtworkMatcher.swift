//
//  LocalArtworkMatcher.swift
//  ManicEmu
//
//  Copyright © 2025 Manic EMU. All rights reserved.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import UIKit
import ImageIO
import UniformTypeIdentifiers
import RealmSwift
import IceCream

/// Pairs ROMs with cover images that sit next to them.
///
/// "Super Nintendo/Game (USA).sfc" picks up "Super Nintendo/Game (USA).png" (or .jpg/.jpeg/.webp).
/// "Game (USA).sfc.png" is also accepted, which disambiguates ROMs that share a base name
/// (e.g. "Game.gb" and "Game.gbc" in one folder). When a disc image is split into
/// "Game.cue" + "Game.bin", the playlist file (.cue/.gdi/.m3u/...) gets the image.
///
/// Used at import, for images selected together with the games (`prepare`). Re-importing games that
/// are already in the library together with their images replaces their covers.
enum LocalArtworkMatcher {
    /// Lookup order when several images share a name.
    static let imageExtensions = ["png", "jpg", "jpeg", "webp"]

    /// Extra types the game import pickers accept, only while "Use Local Artwork on Import" is on,
    /// so images cannot be selected when they would be ignored.
    static var imageTypes: [UTType] {
        isEnabled ? [.png, .jpeg, .webP] : []
    }

    /// Everything the main import picker accepts, plus cover images when the setting is on.
    static var importPickerTypes: [UTType] {
        UTType.allTypes + imageTypes
    }

    /// Files that describe a multi-file game and so are what the library stores.
    private static let playlistExtensions: Set<String> = ["cue", "gdi", "m3u", "ccd", "toc"]

    private static let maxPixelSize = 1024
    private static let jpegQuality: CGFloat = 0.7
    private static let settingKey = "useLocalArtworkOnImport"
    private static let replaceSettingKey = "replaceExistingCoversOnImport"

    // MARK: Setting

    /// "Use Local Artwork on Import". On by default.
    static var isEnabled: Bool {
        // A fresh Realm per call keeps this safe on the importer's background threads.
        let settings = Database.realm.object(ofType: Settings.self, forPrimaryKey: Settings.defaultName)
        return settings?.getExtraBool(key: settingKey) ?? true
    }

    /// Call on the main thread, like other settings writes.
    static func setEnabled(_ isOn: Bool) {
        Settings.defalut.updateExtra(key: settingKey, value: isOn)
    }

    /// "Replace Existing Covers": whether a re-imported game's image replaces a cover stored for it
    /// (set by hand, scraped from SteamGridDB, or a previous local image). Off by default.
    static var replacesExistingCovers: Bool {
        let settings = Database.realm.object(ofType: Settings.self, forPrimaryKey: Settings.defaultName)
        return settings?.getExtraBool(key: replaceSettingKey) ?? false
    }

    static func setReplacesExistingCovers(_ isOn: Bool) {
        Settings.defalut.updateExtra(key: replaceSettingKey, value: isOn)
    }

    /// True when the game has a cover stored in the app. Online (libretro) cover links do not count:
    /// they are automatic guesses that often 404 and show a placeholder, and local artwork should win.
    static func hasCover(_ game: Game) -> Bool {
        game.gameCover != nil
    }

    // MARK: Strings

    static var settingTitle: String {
        NSLocalizedString("UseLocalArtworkOnImport", value: "Use Local Artwork on Import", comment: "Cover scraping setting")
    }

    static var replaceSettingTitle: String {
        NSLocalizedString("ReplaceExistingCoversOnImport", value: "Replace Existing Covers", comment: "Cover scraping setting")
    }

    static var settingDesc: String {
        NSLocalizedString("UseLocalArtworkOnImportDesc",
                          value: "Use an image with the same name as the game as its cover, e.g. Game (USA).sfc and Game (USA).png. When importing, select the images along with the games. To add artwork to games already in your library, import them again with their images. Turn on Replace Existing Covers to replace covers those games already have.",
                          comment: "Cover scraping setting description")
    }

    // MARK: Matching

    static func isArtwork(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Images and ROMs from one import batch, keyed so each ROM can look up its own image.
    struct Index {
        fileprivate var byFolder: [String: URL] = [:]       // "folder|name" -> image
        fileprivate var byName: [String: [URL]] = [:]       // "name" -> images, any folder
        fileprivate var romsByFolder: [String: [URL]] = [:] // "folder|basename" -> ROMs
        fileprivate var romsByName: [String: Int] = [:]     // "basename" -> ROM count, any folder

        var isEmpty: Bool { byFolder.isEmpty }

        init(images: [URL], roms: [URL]) {
            // Walk images in extension priority order so .png wins over .jpg for the same name.
            let ordered = images.sorted {
                (imageExtensions.firstIndex(of: $0.pathExtension.lowercased()) ?? .max) <
                (imageExtensions.firstIndex(of: $1.pathExtension.lowercased()) ?? .max)
            }
            var seenKeys = Set<String>()
            for image in ordered {
                let name = image.deletingPathExtension().lastPathComponent.lowercased()
                let key = Self.folderKey(image) + "|" + name
                if byFolder[key] == nil {
                    byFolder[key] = image
                }
                // One image per folder+name, so a .png and .jpg pair is not "ambiguous".
                if seenKeys.insert(key).inserted {
                    byName[name, default: []].append(image)
                }
            }
            for rom in roms {
                let baseName = rom.deletingPathExtension().lastPathComponent.lowercased()
                romsByFolder[Self.folderKey(rom) + "|" + baseName, default: []].append(rom)
                romsByName[baseName, default: 0] += 1
            }
        }

        /// The image to use as the cover for `romURL`, if any.
        func artwork(for romURL: URL) -> URL? {
            let folder = Self.folderKey(romURL)
            let fullName = romURL.lastPathComponent.lowercased()
            let baseName = romURL.deletingPathExtension().lastPathComponent.lowercased()

            // 1. "Game.sfc.png" next to the ROM: always unambiguous.
            if let url = byFolder[folder + "|" + fullName] { return url }

            // 2. "Game.png" next to the ROM, if this ROM is the one that name belongs to.
            if ownsBaseName(romURL, siblings: romsByFolder[folder + "|" + baseName] ?? []),
               let url = byFolder[folder + "|" + baseName] {
                return url
            }

            // 3. Anywhere in the batch, if the name is unique on both sides
            //    (ROMs extracted from a zip land in a temporary folder).
            if let candidates = byName[fullName], candidates.count == 1 { return candidates[0] }
            if romsByName[baseName, default: 0] <= 1,
               let candidates = byName[baseName], candidates.count == 1 {
                return candidates[0]
            }
            return nil
        }

        /// True when `rom` is the only ROM with its base name in its folder, or the single
        /// playlist (.cue/.m3u/...) among several, as in "Game.cue" + "Game.bin".
        private func ownsBaseName(_ rom: URL, siblings: [URL]) -> Bool {
            if siblings.count <= 1 { return true }
            let playlists = siblings.filter { playlistExtensions.contains($0.pathExtension.lowercased()) }
            return playlists.count == 1 && playlists[0] == rom
        }

        fileprivate static func folderKey(_ url: URL) -> String {
            url.standardizedFileURL.deletingLastPathComponent().path.lowercased()
        }
    }

    /// Removes images from an import batch. Returns the remaining files and, when the setting is on,
    /// an index of the images keyed against the ROM names in the batch.
    static func prepare(_ urls: [URL]) -> (urls: [URL], index: Index?) {
        let images = urls.filter(isArtwork)
        guard !images.isEmpty else { return (urls, nil) }
        let others = urls.filter { !isArtwork($0) }
        guard isEnabled else { return (others, nil) }
        return (others, Index(images: images, roms: others))
    }

    // MARK: Existing games

    private static let countLock = NSLock()
    private static var updatedExistingCount = 0

    /// Replaces the cover of a game that is already in the library (re-imported with its image).
    /// Call inside the importer's thread with that thread's Realm.
    @discardableResult
    static func replaceCover(_ data: Data, of game: Game, realm: Realm) -> Bool {
        do {
            try realm.write {
                game.gameCover?.deleteAndClean(realm: realm)
                game.gameCover = CreamAsset.create(objectID: game.id, propName: "gameCover", data: data)
                game.onlineCoverUrl = nil
            }
            countLock.lock()
            updatedExistingCount += 1
            countLock.unlock()
            return true
        } catch {
            Log.debug("[LocalArtwork] failed to save cover for \(game.id): \(error)")
            return false
        }
    }

    /// How many existing games got a new cover since the last call, and resets the count.
    static func takeUpdatedExistingCount() -> Int {
        countLock.lock()
        defer { countLock.unlock() }
        let count = updatedExistingCount
        updatedExistingCount = 0
        return count
    }

    static func updatedCoversMessage(count: Int) -> String {
        String(format: NSLocalizedString("LocalArtworkUpdatedCovers",
                                         value: "Covers updated from local artwork: %d",
                                         comment: "Toast after re-importing games with images"),
               count)
    }

    // MARK: Image

    /// Reads, downsizes and re-encodes an image for storage as a game cover.
    /// Keeps PNG when the image has transparency, otherwise JPEG.
    static func coverData(from url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cgImage)
        switch cgImage.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            return image.pngData()
        default:
            return image.jpegData(compressionQuality: jpegQuality) ?? image.pngData()
        }
    }
}
