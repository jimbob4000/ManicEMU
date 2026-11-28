//
//  LibretroThumbnails.swift
//  ManicEmu
//
//  Copyright © 2025 Manic EMU. All rights reserved.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import CryptoKit
import SwiftSoup
import RealmSwift

/// Box-art file lists for libretro thumbnails.
///
/// thumbnails.libretro.com is tried first, as upstream always did. When it does not serve the
/// thumbnail folders (it currently returns 404 for all of them), the same files are read from
/// libretro's GitHub repositories, e.g. "Sega - Mega Drive - Genesis" →
/// github.com/libretro-thumbnails/Sega_-_Mega_Drive_-_Genesis.
///
/// Saved cover links that point at thumbnails.libretro.com are converted to GitHub links at launch
/// while the server is unavailable (`repairSavedLinks`).
enum LibretroThumbnails {
    static let libretroHost = "thumbnails.libretro.com"
    private static let githubAPI = "https://api.github.com/repos/libretro-thumbnails"
    private static let githubRaw = "https://raw.githubusercontent.com/libretro-thumbnails"
    private static let cacheLifetime: TimeInterval = 7 * 24 * 60 * 60
    /// Any folder that libretro always had; used to check whether the server serves thumbnails.
    private static let probePath = "Nintendo - Game Boy/Named_Boxarts/"

    /// One system's box-art file names and how to build the image URL for a name.
    struct Listing {
        /// Real image files, the names fuzzy matching runs against.
        let names: [String]
        /// GitHub symlinks (alias names pointing at another file). Excluded from `names`.
        let symlinks: Set<String>
        let imageURL: (String) -> URL

        var files: Set<String> { Set(names) }
    }

    // MARK: Listing

    /// File list for a libretro box-art folder such as
    /// https://thumbnails.libretro.com/Sega - Mega Drive - Genesis/Named_Boxarts.
    /// Completion is called on a background queue.
    static func listing(for boxArtURL: URL, completion: @escaping (Listing) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            completion(listingSync(for: boxArtURL))
        }
    }

    /// Blocking version; never call on the main thread.
    private static func listingSync(for boxArtURL: URL) -> Listing {
        if isLibretroAvailable() {
            let names = libretroNames(for: boxArtURL)
            if !names.isEmpty {
                return Listing(names: names, symlinks: [], imageURL: { boxArtURL.appendingPathComponent($0) })
            }
        }
        return githubListing(for: boxArtURL) ?? Listing(names: [], symlinks: [], imageURL: { boxArtURL.appendingPathComponent($0) })
    }

    // MARK: libretro server

    private static let stateLock = NSLock()
    private static var libretroAvailable: Bool?

    /// Whether thumbnails.libretro.com serves thumbnail folders. Checked once per launch.
    static func isLibretroAvailable() -> Bool {
        stateLock.lock()
        let known = libretroAvailable
        stateLock.unlock()
        if let known { return known }

        guard let url = URL(string: "https://\(libretroHost)/")?.appendingPathComponent(probePath) else { return false }
        let (data, status) = fetch(url)
        guard status != 0 else { return false } // offline: decide again next time
        let available = status == 200 && (data.flatMap { String(data: $0, encoding: .utf8) }?.contains(".png") ?? false)
        stateLock.lock()
        libretroAvailable = available
        stateLock.unlock()
        Log.debug("[LibretroThumbnails] thumbnails.libretro.com available: \(available)")
        return available
    }

    /// Names from the server's folder listing (upstream behaviour), cached for 7 days.
    /// Unlike before, an error page is never cached as an empty list.
    private static func libretroNames(for boxArtURL: URL) -> [String] {
        let cachePath = cacheFile(for: boxArtURL.absoluteString)
        let cached = readCache(cachePath)
        if let cached, !cached.lines.isEmpty, !cached.isStale {
            return cached.lines
        }
        let (data, status) = fetch(boxArtURL)
        if status == 200,
           let data, let html = String(data: data, encoding: .utf8),
           let document = try? SwiftSoup.parse(html),
           let links = try? document.select("a").compactMap({ element -> String? in
               guard let href = try? element.attr("href"), href.hasSuffix(".png") else { return nil }
               return href.removingPercentEncoding
           }), !links.isEmpty {
            writeCache(links, to: cachePath)
            return links
        }
        // Refresh failed: an old list is still better than nothing.
        return cached?.lines ?? []
    }

    // MARK: GitHub

    private struct GitHubFolder {
        let repo: String
        let folder: String
    }

    private static func githubFolder(for boxArtURL: URL) -> GitHubFolder? {
        // pathComponents: ["/", "Sega - Mega Drive - Genesis", "Named_Boxarts"]
        let parts = boxArtURL.pathComponents.filter { $0 != "/" }
        guard parts.count >= 2 else { return nil }
        return GitHubFolder(repo: parts[0].replacingOccurrences(of: " ", with: "_"), folder: parts[1])
    }

    private static func githubImageURL(_ folder: GitHubFolder, name: String) -> URL? {
        URL(string: githubRaw)?
            .appendingPathComponent(folder.repo)
            .appendingPathComponent("HEAD")
            .appendingPathComponent(folder.folder)
            .appendingPathComponent(name)
    }

    /// Lists a folder of a libretro-thumbnails repository with one GitHub API call
    /// (git trees: no 1,000-file limit; the largest folder, MAME, has about 6,000 files).
    private static func githubListing(for boxArtURL: URL) -> Listing? {
        guard let folder = githubFolder(for: boxArtURL),
              let apiURL = URL(string: "\(githubAPI)/\(folder.repo)/git/trees/HEAD:\(folder.folder)") else { return nil }
        let makeListing: ([String], Set<String>) -> Listing = { names, symlinks in
            Listing(names: names, symlinks: symlinks, imageURL: { name in
                githubImageURL(folder, name: name) ?? boxArtURL.appendingPathComponent(name)
            })
        }

        // Cache lines: "f<TAB>name" for files, "l<TAB>name" for symlinks.
        let cachePath = cacheFile(for: apiURL.absoluteString)
        let cached = readCache(cachePath)
        func parse(_ lines: [String]) -> ([String], Set<String>) {
            var names = [String]()
            var symlinks = Set<String>()
            for line in lines {
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                if parts[0] == "l" { symlinks.insert(parts[1]) } else { names.append(parts[1]) }
            }
            return (names, symlinks)
        }
        if let cached, !cached.lines.isEmpty, !cached.isStale {
            let (names, symlinks) = parse(cached.lines)
            return makeListing(names, symlinks)
        }

        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, status) = fetch(request)
        if status == 200, let data,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tree = json["tree"] as? [[String: Any]] {
            var lines = [String]()
            for entry in tree {
                guard let path = entry["path"] as? String, path.lowercased().hasSuffix(".png") else { continue }
                let isLink = (entry["mode"] as? String) == "120000"
                lines.append((isLink ? "l\t" : "f\t") + path)
            }
            if !lines.isEmpty {
                writeCache(lines, to: cachePath)
                let (names, symlinks) = parse(lines)
                return makeListing(names, symlinks)
            }
        } else {
            Log.debug("[LibretroThumbnails] GitHub listing failed (\(status)) for \(folder.repo)")
        }
        if let cached, !cached.lines.isEmpty {
            let (names, symlinks) = parse(cached.lines)
            return makeListing(names, symlinks)
        }
        return nil
    }

    /// A GitHub symlink is served as a tiny text file containing the target's name.
    private static func resolveSymlink(_ name: String, in folder: GitHubFolder) -> String? {
        guard let url = githubImageURL(folder, name: name) else { return nil }
        let (data, status) = fetch(url)
        guard status == 200, let data, data.count < 1024,
              let target = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              target.lowercased().hasSuffix(".png"), !target.contains("/") else { return nil }
        return target
    }

    // MARK: Repair saved links

    /// While thumbnails.libretro.com is unavailable, converts saved libretro cover links to the
    /// same files on GitHub. Links with no GitHub file are cleared and the game is matched again.
    /// Runs in the background; safe to call at every launch.
    static func repairSavedLinks() {
        DispatchQueue.global(qos: .utility).async {
            guard !isLibretroAvailable() else { return }
            let realm = Database.realm
            let games = realm.objects(Game.self).filter("isDeleted == false AND gameCover == nil AND onlineCoverUrl CONTAINS %@", libretroHost)
            guard !games.isEmpty else { return }

            // Group by box-art folder so each system is listed once.
            var byFolder = [URL: [(id: String, name: String)]]()
            for game in games {
                guard let link = game.onlineCoverUrl, let url = URL(string: link) else { continue }
                byFolder[url.deletingLastPathComponent(), default: []].append((game.id, url.lastPathComponent))
            }

            var repaired = 0
            var rematch = [String]()
            for (boxArtURL, entries) in byFolder {
                guard let folder = githubFolder(for: boxArtURL),
                      let listing = githubListing(for: boxArtURL) else { continue } // try again next launch
                let files = listing.files
                for entry in entries {
                    var target: String? = files.contains(entry.name) ? entry.name : nil
                    if target == nil, listing.symlinks.contains(entry.name),
                       let resolved = resolveSymlink(entry.name, in: folder), files.contains(resolved) {
                        target = resolved
                    }
                    guard let game = realm.object(ofType: Game.self, forPrimaryKey: entry.id) else { continue }
                    try? realm.write {
                        if let target {
                            game.onlineCoverUrl = listing.imageURL(target).absoluteString
                            repaired += 1
                        } else {
                            // Not on GitHub under that name: let fuzzy matching pick again.
                            game.onlineCoverUrl = nil
                            game.hasCoverMatch = false
                            rematch.append(game.id)
                        }
                    }
                }
            }
            Log.debug("[LibretroThumbnails] repaired \(repaired) cover links, re-matching \(rematch.count)")
            for id in rematch {
                if let game = realm.object(ofType: Game.self, forPrimaryKey: id) {
                    OnlineCoverManager.shared.addCoverMatch(OnlineCoverManager.CoverMatch(game: game))
                }
            }
            if repaired > 0 {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: R.NotificationName.GameCoverChange, object: nil)
                }
            }
        }
    }

    // MARK: Helpers

    private static func fetch(_ url: URL) -> (Data?, Int) {
        fetch(URLRequest(url: url))
    }

    /// Synchronous request with a timeout; status 0 means no response. Background threads only.
    private static func fetch(_ request: URLRequest) -> (Data?, Int) {
        var request = request
        request.timeoutInterval = 30
        let semaphore = DispatchSemaphore(value: 0)
        var result: (Data?, Int) = (nil, 0)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            result = (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
            semaphore.signal()
        }.resume()
        semaphore.wait()
        return result
    }

    private static func cacheFile(for key: String) -> String {
        let hash = Insecure.MD5.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return R.Path.BoxArtsCache.appendingPathComponent(hash)
    }

    private static func readCache(_ path: String) -> (lines: [String], isStale: Bool)? {
        guard let content = try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8) else { return nil }
        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        let isStale = modified.map { Date().timeIntervalSince($0) > cacheLifetime } ?? true
        return (lines, isStale)
    }

    private static func writeCache(_ lines: [String], to path: String) {
        try? FileManager.default.createDirectory(atPath: R.Path.BoxArtsCache, withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}
