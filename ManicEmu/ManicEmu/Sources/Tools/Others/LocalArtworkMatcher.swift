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
/// Used in two places:
/// - At import, for images selected together with the games (`prepare`).
/// - From Cover Scraping, to scan a folder for artwork for games already in the library (`scanFolder`).
enum LocalArtworkMatcher {
    /// Lookup order when several images share a name.
    static let imageExtensions = ["png", "jpg", "jpeg", "webp"]

    /// Extra types the game import picker should accept.
    static var imageTypes: [UTType] {
        [.png, .jpeg, .webP]
    }

    /// Everything the main import picker accepts, plus cover images.
    static var importPickerTypes: [UTType] {
        UTType.allTypes + imageTypes
    }

    /// Files that describe a multi-file game and so are what the library stores.
    private static let playlistExtensions: Set<String> = ["cue", "gdi", "m3u", "ccd", "toc"]

    private static let maxPixelSize = 1024
    private static let jpegQuality: CGFloat = 0.7
    private static let settingKey = "useLocalArtworkOnImport"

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

    // MARK: Strings

    static var settingTitle: String {
        NSLocalizedString("UseLocalArtworkOnImport", value: "Use Local Artwork on Import", comment: "Cover scraping setting")
    }

    static var settingDesc: String {
        NSLocalizedString("UseLocalArtworkOnImportDesc",
                          value: "Use an image with the same name as the game as its cover, e.g. Game (USA).sfc and Game (USA).png. When importing, select the images along with the games. For games already in your library, choose the folder that holds them.",
                          comment: "Cover scraping setting description")
    }

    static var folderActionTitle: String {
        NSLocalizedString("MatchLocalArtworkFromFolder", value: "Match Local Artwork from Folder", comment: "Cover scraping action")
    }

    // MARK: Matching

    static func isArtwork(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Images and ROMs from one batch or folder, keyed so each ROM can look up its own image.
    struct Index {
        fileprivate var byFolder: [String: URL] = [:]       // "folder|name" -> image
        fileprivate var byName: [String: [URL]] = [:]       // "name" -> images, any folder
        fileprivate var romsByFolder: [String: [URL]] = [:] // "folder|basename" -> ROMs
        fileprivate var romsByName: [String: Int] = [:]     // "basename" -> ROM count, any folder
        /// Allow a match across folders when the name is unique in the whole set.
        /// On for an import batch (ROMs from a zip land in a temporary folder), off for folder scans.
        fileprivate var allowCrossFolder = true

        var isEmpty: Bool { byFolder.isEmpty }

        init(images: [URL], roms: [URL], allowCrossFolder: Bool) {
            self.allowCrossFolder = allowCrossFolder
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

            // 3. Anywhere in the batch, if the name is unique on both sides.
            guard allowCrossFolder else { return nil }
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
        return (others, Index(images: images, roms: others, allowCrossFolder: true))
    }

    // MARK: Folder scan

    /// What the scan needs to know about a library game, captured on the main thread.
    struct GameSnapshot {
        let id: String
        let name: String
        let gameType: GameType
        let hasCover: Bool
        /// Where the library keeps the ROM; its size gates the (slow) hash fallback.
        let romPath: String

        init(game: Game) {
            id = game.id
            name = game.name.lowercased()
            gameType = game.gameType
            hasCover = game.gameCover != nil
            romPath = game.romUrl.path
        }
    }

    struct FolderScanSummary {
        var updated = 0
        var skipped = 0
        var failed = 0
        /// Images with a ROM next to them that is not one of the games being matched.
        var unmatched = 0
        /// iCloud files that are not downloaded to this device yet.
        var notDownloaded = 0

        var detailText: String {
            var lines = [String(format: NSLocalizedString("LocalArtworkScanResult",
                                                          value: "Covers: %d updated, %d skipped, %d failed",
                                                          comment: "Folder scan result"),
                                updated, skipped, failed)]
            if unmatched > 0 {
                lines.append(String(format: NSLocalizedString("LocalArtworkScanUnmatched",
                                                              value: "Images with no matching game in the library: %d",
                                                              comment: "Folder scan result"),
                                    unmatched))
            }
            if notDownloaded > 0 {
                lines.append(String(format: NSLocalizedString("LocalArtworkScanNotDownloaded",
                                                              value: "Files in iCloud not yet on this device: %d. Download the folder in the Files app and try again.",
                                                              comment: "Folder scan result"),
                                    notDownloaded))
            }
            if updated == 0 && skipped == 0 && failed == 0 && unmatched == 0 && notDownloaded == 0 {
                lines.append(NSLocalizedString("LocalArtworkScanNothing",
                                               value: "No images named like a game were found in this folder.",
                                               comment: "Folder scan result"))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// Scans `folder` (and its subfolders) for ROMs with an image next to them and sets those
    /// images as covers of the matching games. Blocking: call off the main thread.
    ///
    /// A ROM is matched to a game by file name and system first. When that is not unique,
    /// or the game was renamed, the ROM's hash is compared with the game's id (the id is the hash).
    static func scanFolder(_ folder: URL, games: [GameSnapshot], skipExisting: Bool) -> FolderScanSummary {
        var summary = FolderScanSummary()
        let didAccess = folder.startAccessingSecurityScopedResource()
        defer { if didAccess { folder.stopAccessingSecurityScopedResource() } }

        // Collect images and ROMs.
        let romExtensions = Set(FileType.game.extensions + FileType.zip.extensions)
        var images = [URL]()
        var roms = [URL]()
        let enumerator = FileManager.default.enumerator(at: folder,
                                                        includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsPackageDescendants])
        while let url = enumerator?.nextObject() as? URL {
            let name = url.lastPathComponent
            if name.hasPrefix(".") {
                // iCloud placeholder: ".Game.png.icloud"
                if name.hasSuffix(".icloud") {
                    let realName = String(name.dropFirst().dropLast(".icloud".count))
                    let ext = (realName as NSString).pathExtension.lowercased()
                    if imageExtensions.contains(ext) || romExtensions.contains(ext) {
                        summary.notDownloaded += 1
                    }
                }
                continue
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            if isArtwork(url) {
                images.append(url)
            } else if romExtensions.contains(url.pathExtension.lowercased()) {
                roms.append(url)
            }
        }
        guard !images.isEmpty, !roms.isEmpty else { return summary }

        let index = Index(images: images, roms: roms, allowCrossFolder: false)
        let gamesByName = Dictionary(grouping: games, by: \.name)
        let gamesByID = Dictionary(games.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let librarySizes = Set(games.compactMap { fileSize(atPath: $0.romPath) })
        var handledGames = Set<String>()

        for rom in roms {
            guard let image = index.artwork(for: rom) else { continue }
            guard let game = matchGame(rom: rom, gamesByName: gamesByName, gamesByID: gamesByID, librarySizes: librarySizes) else {
                summary.unmatched += 1
                continue
            }
            // A game can appear twice (e.g. the same ROM in two folders); the first image wins.
            guard handledGames.insert(game.id).inserted else { continue }
            if skipExisting && game.hasCover {
                summary.skipped += 1
                continue
            }
            guard let coverData = coverData(from: image) else {
                summary.failed += 1
                continue
            }
            if setCover(coverData, gameID: game.id) {
                summary.updated += 1
            } else {
                summary.failed += 1
            }
        }
        return summary
    }

    private static func matchGame(rom: URL,
                                  gamesByName: [String: [GameSnapshot]],
                                  gamesByID: [String: GameSnapshot],
                                  librarySizes: Set<UInt64>) -> GameSnapshot? {
        let baseName = rom.deletingPathExtension().lastPathComponent.lowercased()
        var candidates = gamesByName[baseName] ?? []
        let romType = GameType(fileExtension: rom.pathExtension)
        if candidates.count > 1, romType != .unknown, romType != .notSupport {
            candidates = candidates.filter { $0.gameType == romType }
        }
        if candidates.count == 1 {
            let candidate = candidates[0]
            // Trust a unique name unless the extension clearly says another system.
            if romType == .unknown || romType == .notSupport || candidate.gameType == romType {
                return candidate
            }
        }
        // Ambiguous, renamed, or a different system: fall back to the file hash, which is the game id.
        // Hashing reads the whole file, so only do it when a library ROM has exactly this size;
        // otherwise a folder full of games that are not in the library takes minutes to scan.
        guard let size = fileSize(atPath: rom.path), librarySizes.contains(size) else { return nil }
        if let hash = FileHashUtil.truncatedHash(url: rom) {
            return gamesByID[hash]
        }
        return nil
    }

    private static func fileSize(atPath path: String) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64
    }

    private static func setCover(_ data: Data, gameID: String) -> Bool {
        let realm = Database.realm
        guard let game = realm.object(ofType: Game.self, forPrimaryKey: gameID), !game.isDeleted else { return false }
        do {
            try realm.write {
                game.gameCover?.deleteAndClean(realm: realm)
                game.gameCover = CreamAsset.create(objectID: game.id, propName: "gameCover", data: data)
                game.onlineCoverUrl = nil
            }
            return true
        } catch {
            Log.debug("[LocalArtwork] failed to save cover for \(gameID): \(error)")
            return false
        }
    }

    // MARK: Folder picker

    private static var folderPickerDelegate: FolderPickerDelegate?

    /// Asks the user for a folder. The URL passed to `completion` is security-scoped.
    static func pickFolder(in scene: UIWindowScene?, completion: @escaping (URL) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.overrideUserInterfaceStyle = UIDevice.isDarkMode ? .dark : .light
        let delegate = FolderPickerDelegate { url in
            folderPickerDelegate = nil
            if let url { completion(url) }
        }
        folderPickerDelegate = delegate
        picker.delegate = delegate
        topViewController(in: scene)?.present(picker, animated: true)
    }

    private final class FolderPickerDelegate: NSObject, UIDocumentPickerDelegate {
        let completion: (URL?) -> Void

        init(completion: @escaping (URL?) -> Void) {
            self.completion = completion
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            completion(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            completion(nil)
        }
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
