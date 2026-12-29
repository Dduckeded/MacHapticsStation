import Foundation
import IOKit.hid

/// Finds launchable bundles, not the audio assets handled by Core/Profile/GameScanner.swift.
enum LaunchableGameScanner {
    struct ManualGame: Codable, Equatable, Sendable {
        let path: String
        let name: String?
    }

    static func scan(manualGames: [ManualGame], configuredApps: [URL]) -> [GameEntry] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let profiles = enhancedProfileKeys(in: GameProfile.profilesDirectory())
        var found: [URL: GameEntry] = [:]

        func add(_ url: URL, name override: String? = nil, explicitlySelected: Bool = false) {
            guard let bundle = launchableBundle(at: url) else { return }
            let canonicalURL = bundle.bundleURL
            guard found[canonicalURL] == nil else { return }
            let stem = canonicalURL.deletingPathExtension().lastPathComponent
            let appID = bundle.bundleIdentifier
            // Apple's Games is a library, not a game. Manual selection can override this.
            guard explicitlySelected || appID != "com.apple.games" else { return }
            let names = [override, bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                         bundle.object(forInfoDictionaryKey: "CFBundleName") as? String]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let name = names.first ?? stem
            let keys = profileKeys(for: names + [appID, stem].compactMap { $0 })
            let enhanced = !profiles.isDisjoint(with: keys)
            found[canonicalURL] = GameEntry(
                id: canonicalURL.path, name: name, bundleURL: canonicalURL,
                enhancedSupportNote: enhanced
                    ? "✓ 已生成强化引擎适配"
                    : "✗ 尚未适配，点击左下角强化引擎生成"
            )
        }

        for game in manualGames where game.path.hasPrefix("/") {
            add(URL(fileURLWithPath: game.path), name: game.name, explicitlySelected: true)
        }
        for url in configuredApps {
            add(url, explicitlySelected: true)
        }
        // Check real bundle metadata in case Spotlight is disabled or has not indexed the app.
        for root in [URL(fileURLWithPath: "/Applications"), home.appending(path: "Applications")] {
            for url in bundles(under: root, depth: 3) {
                if let bundle = Bundle(url: url), isGame(bundle) { add(url) }
            }
        }
        let libraries = [
            home.appending(path: "Library/Application Support/Steam/steamapps/common"),
            home.appending(path: "Games"),
            URL(fileURLWithPath: "/Users/Shared/Epic Games"),
            URL(fileURLWithPath: "/Applications/GOG Galaxy/Games")
        ]
        for root in libraries {
            for url in bundles(under: root, depth: 4) {
                let name = url.deletingPathExtension().lastPathComponent.lowercased()
                if !["uninstall", "setup", "crashreporter", "crash reporter"].contains(where: name.contains) {
                    add(url)
                }
            }
        }
        for url in spotlightGames() { add(url) }
        return found.values.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    static func launchableBundle(at url: URL) -> Bundle? {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        guard canonical.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              let bundle = Bundle(url: canonical),
              let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return bundle
    }

    /// Resolves a user-picked URL to a launchable game bundle: the URL itself
    /// when it is one, otherwise the first launchable .app found inside it
    /// (e.g. when the user picked an install folder instead of the .app).
    static func resolveGameURL(_ url: URL) -> URL? {
        if launchableBundle(at: url) != nil { return url }
        let candidates = bundles(under: url, depth: 3).filter { launchableBundle(at: $0) != nil }
        return candidates.first {
            !["uninstall", "setup", "uninstaller"].contains(where: $0.lastPathComponent.lowercased().contains)
        } ?? candidates.first
    }

    /// OJD keys launch settings by application bundle ID, or resolved executable path without one.
    static func launchSettingKey(for bundle: Bundle) -> String {
        if let identifier = bundle.bundleIdentifier, !identifier.isEmpty { return identifier }
        return bundle.executableURL?.resolvingSymlinksInPath().path ?? bundle.bundleURL.path
    }

    private static func bundles(under root: URL, depth: Int) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        var result: [URL] = []
        for case let url as URL in entries {
            if url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                result.append(url)
                entries.skipDescendants()
            } else if entries.level >= depth || (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                entries.skipDescendants()
            }
        }
        return result
    }

    private static func isGame(_ bundle: Bundle) -> Bool {
        let category = (bundle.infoDictionary?["LSApplicationCategoryType"] as? String)?.lowercased()
        if category == "public.app-category.games"
            || category?.hasPrefix("public.app-category.games.") == true
            || category?.hasSuffix("-games") == true { return true }
        if bundle.infoDictionary?["SteamAppId"] != nil { return true }
        if bundle.url(forResource: "steam_appid", withExtension: "txt") != nil { return true }
        // Games that declare gamepad support but no store category
        // (common for open-source and ported titles).
        for key in ["GCSupportsControllerUserInteraction", "GCSupportsControllerGamepad"] {
            if (bundle.infoDictionary?[key] as? Bool) == true { return true }
        }
        // Well-known games whose metadata declares neither category nor gamepads.
        if let id = bundle.bundleIdentifier?.lowercased(), knownGameBundleIDs.contains(id) {
            return true
        }
        return false
    }

    /// Games known to lack game metadata in their bundles. Anything else the
    /// heuristics miss can still be added via the manual "添加游戏…" UI.
    private static let knownGameBundleIDs: Set<String> = [
        "net.sourceforge.supertuxkart",
        "org.supertuxkart.supertuxkart",
        "com.github.stenzek.duckstation",
        "org.ryujinx.ryujinx",
        "net.pcsx2.pcsx2",
        "org.rpcz3.rpcz3",
    ]

    private static func spotlightGames() -> [URL] {
        let query = """
        kMDItemContentType == "com.apple.application-bundle" && \
        (kMDItemAppStoreCategory == "*Game*"cd || kMDItemAppStoreCategoryType == "public.app-category.games*"cd || \
        kMDItemAppStoreCategoryType == "public.app-category.*-games"cd)
        """
        guard let result = try? LauncherCommand.run("/usr/bin/mdfind", ["-0", query]),
              result.status == 0 else { return [] }
        return result.output.split(separator: 0).compactMap { bytes in
            let url = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self))
            // Spotlight can return embedded launchers/helpers that aren't standalone games.
            guard !url.deletingLastPathComponent().pathComponents.contains(where: {
                $0.lowercased().hasSuffix(".app")
            }) else { return nil }
            return url
        }
    }

    private static func enhancedProfileKeys(in directory: URL) -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let iso = JSONDecoder()
        iso.dateDecodingStrategy = .iso8601
        let standard = JSONDecoder()
        var keys: Set<String> = []
        for file in files where file.pathExtension.caseInsensitiveCompare("json") == .orderedSame {
            guard let data = try? Data(contentsOf: file),
                  let profile = (try? standard.decode(GameProfile.self, from: data))
                    ?? (try? iso.decode(GameProfile.self, from: data)) else { continue }
            keys.formUnion(profileKeys(for: [profile.gameID, profile.gameName]))
        }
        return keys
    }

    /// Includes the normalized display name and the slug used by Tools/build-profile.swift.
    private static func profileKeys(for words: [String]) -> Set<String> {
        Set(words.flatMap { word -> [String] in
            let name = word.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().precomposedStringWithCanonicalMapping
            guard !name.isEmpty else { return [] }
            let slug = name.unicodeScalars.split { !CharacterSet.alphanumerics.contains($0) }
                .map { String(String.UnicodeScalarView($0)) }.joined(separator: "-")
            return slug.isEmpty ? [name] : [name, slug]
        })
    }
}
