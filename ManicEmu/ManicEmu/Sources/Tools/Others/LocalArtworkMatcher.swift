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

/// Pairs ROMs with cover images that were imported in the same batch.
///
/// "Super Nintendo/Game (USA).sfc" picks up "Super Nintendo/Game (USA).png" (or .jpg/.jpeg/.webp).
/// "Game (USA).sfc.png" is also accepted, which disambiguates ROMs that share a base name
/// (e.g. "Game.gb" and "Game.gbc" in one folder).
///
/// Matching happens inside one folder first, so the same title on several systems
/// (kept in separate folders) never shares artwork. Images in other folders are only used
/// when exactly one image and one ROM in the whole batch carry that name.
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

    private static let maxPixelSize = 1024
    private static let jpegQuality: CGFloat = 0.7
    private static let settingKey = "useLocalArtworkOnImport"

    // MARK: Setting

    /// "Use Local Artwork on Import". On by default.
    static var isEnabled: Bool {
        get {
            // A fresh Realm per call keeps this safe on the importer's background threads.
            let settings = Database.realm.object(ofType: Settings.self, forPrimaryKey: Settings.defaultName)
            return settings?.getExtraBool(key: settingKey) ?? true
        }
    }

    /// Call on the main thread, like other settings writes.
    static func setEnabled(_ isOn: Bool) {
        Settings.defalut.updateExtra(key: settingKey, value: isOn)
    }

    static var settingTitle: String {
        NSLocalizedString("UseLocalArtworkOnImport", value: "Use Local Artwork on Import", comment: "Cover scraping setting")
    }

    static var settingDesc: String {
        NSLocalizedString("UseLocalArtworkOnImportDesc",
                          value: "When importing, use an image with the same name as the game as its cover, e.g. Game (USA).sfc and Game (USA).png. Select the images along with the games.",
                          comment: "Cover scraping setting description")
    }

    // MARK: Batch

    static func isArtwork(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Images found in one import batch, keyed so each ROM can look up its own.
    struct Index {
        fileprivate var byFolder: [String: URL] = [:]   // "folder|name" -> image
        fileprivate var byName: [String: [URL]] = [:]   // "name" -> images, any folder
        fileprivate var romNamesByFolder: [String: Int] = [:] // "folder|basename" -> ROM count
        fileprivate var romNames: [String: Int] = [:]   // "basename" -> ROM count

        var isEmpty: Bool { byFolder.isEmpty }

        /// The image to use as the cover for `romURL`, if any.
        func artwork(for romURL: URL) -> URL? {
            let folder = Self.folderKey(romURL)
            let fullName = romURL.lastPathComponent.lowercased()
            let baseName = romURL.deletingPathExtension().lastPathComponent.lowercased()

            // 1. "Game.sfc.png" next to the ROM: always unambiguous.
            if let url = byFolder[folder + "|" + fullName] { return url }

            // 2. "Game.png" next to the ROM, unless another ROM in that folder has the same base name.
            if romNamesByFolder[folder + "|" + baseName, default: 0] <= 1,
               let url = byFolder[folder + "|" + baseName] {
                return url
            }

            // 3. Anywhere in the batch, if the name is unique on both sides
            //    (covers ROMs extracted from a zip into a temporary folder).
            if let candidates = byName[fullName], candidates.count == 1 { return candidates[0] }
            if romNames[baseName, default: 0] <= 1,
               let candidates = byName[baseName], candidates.count == 1 {
                return candidates[0]
            }
            return nil
        }

        fileprivate static func folderKey(_ url: URL) -> String {
            url.standardizedFileURL.deletingLastPathComponent().path.lowercased()
        }
    }

    /// Removes images from `urls`. Returns the remaining files and, when the setting is on,
    /// an index of the images keyed against the ROM names in the batch.
    static func prepare(_ urls: [URL]) -> (urls: [URL], index: Index?) {
        let images = urls.filter(isArtwork)
        guard !images.isEmpty else { return (urls, nil) }
        let others = urls.filter { !isArtwork($0) }
        guard isEnabled else { return (others, nil) }

        var index = Index()
        // Walk images in extension priority order so .png wins over .jpg for the same name.
        let ordered = images.sorted {
            (imageExtensions.firstIndex(of: $0.pathExtension.lowercased()) ?? .max) <
            (imageExtensions.firstIndex(of: $1.pathExtension.lowercased()) ?? .max)
        }
        var seenNames = Set<String>()
        for image in ordered {
            let name = image.deletingPathExtension().lastPathComponent.lowercased()
            let folder = Index.folderKey(image)
            let key = folder + "|" + name
            if index.byFolder[key] == nil {
                index.byFolder[key] = image
            }
            // Count one image per folder+name, so a .png and .jpg pair is not "ambiguous".
            if seenNames.insert(key).inserted {
                index.byName[name, default: []].append(image)
            }
        }
        for rom in others {
            let baseName = rom.deletingPathExtension().lastPathComponent.lowercased()
            index.romNamesByFolder[Index.folderKey(rom) + "|" + baseName, default: 0] += 1
            index.romNames[baseName, default: 0] += 1
        }
        return (others, index)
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
