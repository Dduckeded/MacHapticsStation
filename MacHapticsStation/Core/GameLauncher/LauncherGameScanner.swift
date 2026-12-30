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
        // The engine's per-game list is fetched concurrently with filesystem
        // discovery and joined after it (2 s budget), so a slow or offline
        // engine never blocks the scan.
        let engineCatalog = FlydigiGameCatalog.start()
        var found: [URL: GameEntry] = [:]
        var flydigiKeys: [URL: Set<String>] = [:]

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
                enhancedAdapted: enhanced
            )
            flydigiKeys[canonicalURL] = FlydigiGameMatcher.keys(names: names, bundleID: appID, stem: stem)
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
        // Discovery is done; join the engine catalog fetch (bounded) and set
        // the per-game Flydigi support level. Engine availability is checked
        // once per scan (install completeness + process presence).
        let engineGames = engineCatalog.resolve()
        let engineAvailable = Self.flydigiEngineAvailable()
        for (url, keys) in flydigiKeys {
            found[url]?.flydigiSupport = Self.flydigiSupport(
                official: FlydigiGameMatcher.isOptimized(gameKeys: keys, catalog: engineGames),
                engineAvailable: engineAvailable
            )
        }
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

    /// True when the Flydigi engine can serve generic audio haptics: the local
    /// install is complete, or the engine process is currently running.
    static func flydigiEngineAvailable() -> Bool {
        XHapticsInstallConfig.current.isComplete || XHapticsLauncher.engineRunning()
    }

    /// Maps catalog match + engine availability onto the launch-page badge.
    /// Unavailable engine wins: every game is `.incompatible` in that case.
    static func flydigiSupport(official: Bool, engineAvailable: Bool) -> FlydigiSupport {
        guard engineAvailable else { return .incompatible }
        return official ? .official : .compatible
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

// MARK: - Flydigi per-game optimization catalog
//
// The official Space Station ships specialized per-game vibration schemes.
// The engine exposes the list of covered games both through its HTTP API
// (`GET /api/v1/xhaptics/games` while running) and through a local config
// file inside our own install root, with the same shape.

/// A game from the engine's per-game configuration list.
struct FlydigiEngineGame: Hashable, Sendable {
    let id: String
    let displayName: String
    let englishName: String
}

/// Loads the engine's per-game list once per scan. The running engine's HTTP
/// API is preferred; the local config file of our own install is the fallback.
/// The fetch runs concurrently with filesystem discovery, and `resolve()`
/// joins it with a 2 s total budget so a slow or offline engine never blocks
/// the scan (it then falls back to the local file, and finally to an empty
/// list, i.e. no game is marked optimized).
final class FlydigiGameCatalog: @unchecked Sendable {
    private static let budget: TimeInterval = 2
    private let startedAt = Date()
    private let done = DispatchSemaphore(value: 0)
    // Written by the background fetch before `done.signal()`, read by
    // `resolve()` only after a successful `done.wait()`; the semaphore
    // provides the required ordering and memory barrier.
    private var games: [FlydigiEngineGame]?

    /// Begins the background fetch; the result is joined by `resolve()`.
    static func start() -> FlydigiGameCatalog {
        let catalog = FlydigiGameCatalog()
        Task.detached(priority: .utility) {
            let games = await catalog.loadFromEngine() ?? Self.loadLocalFile()
            catalog.games = games
            catalog.done.signal()
        }
        return catalog
    }

    /// Waits for the background fetch for at most the remaining budget, then
    /// falls back to reading the local file directly.
    func resolve() -> [FlydigiEngineGame] {
        let remaining = max(0, Self.budget - Date().timeIntervalSince(startedAt))
        if done.wait(timeout: .now() + remaining) == .success {
            return games ?? []
        }
        return Self.loadLocalFile()
    }

    private func loadFromEngine() async -> [FlydigiEngineGame]? {
        let client = XHapticsClient()
        do {
            try await client.connect(timeout: 1.5)
            let obj = try await client.get("/api/v1/xhaptics/games")
            guard let items = obj["games"] as? [[String: Any]] else { return nil }
            let games = Self.parse(items)
            // An empty answer is treated like a failure so a half-started
            // engine still yields the (possibly stale) local list.
            return games.isEmpty ? nil : games
        } catch {
            return nil
        }
    }

    private static func loadLocalFile() -> [FlydigiEngineGame] {
        guard let root = engineDataRoot(),
              let data = try? Data(contentsOf: root.appending(path: "config/xhaptics_game_status.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["games"] as? [[String: Any]] else { return [] }
        return parse(items)
    }

    /// A game counts as optimized when the engine lists it with the
    /// realtime-audio backend (the same filter the official Space Station
    /// uses to decide which games get a specialized vibration scheme).
    private static func parse(_ items: [[String: Any]]) -> [FlydigiEngineGame] {
        items.compactMap { item in
            guard (item["supportedBackends"] as? [String] ?? []).contains("realtime-audio"),
                  let id = item["gameId"] as? String, !id.isEmpty else { return nil }
            return FlydigiEngineGame(
                id: id,
                displayName: item["displayName"] as? String ?? id,
                englishName: (item["enDisplayName"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /// The engine's data root inside our own Wine prefix
    /// (`~/Library/Application Support/MacHapticsStation/Engine/prefix`),
    /// ported from FlydigiLoopback's `InstallConfig.engineDataRoot`.
    private static func engineDataRoot() -> URL? {
        let users = XHapticsInstallConfig.current.prefix.appending(path: "drive_c/users")
        let names = (try? FileManager.default.contentsOfDirectory(at: users, includingPropertiesForKeys: nil)) ?? []
        let candidates = names
            .map { $0.appending(path: "AppData/Roaming/Flydigi/xHaptics Engine") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return candidates.max { lhs, rhs in
            configDate(lhs) < configDate(rhs)
        }
    }

    private static func configDate(_ root: URL) -> Date {
        let file = root.appending(path: "realtime-audio/configurations/global.json")
        return (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

// MARK: - Flydigi game matching

/// Matches scanned games against the engine's per-game list.
///
/// Strategy: both sides are reduced to comparison keys — lowercased, diacritic
/// and full-width folded, with everything except letters/digits removed
/// (spaces and punctuation stripped, CJK characters preserved) — so
/// "Hollow Knight: Silksong" ≡ "hollow knight silksong". A scanned game
/// (display name, bundle id, bundle file stem) matches an engine entry
/// (display name, English name, game id) when their expanded key sets
/// intersect. Because the engine catalog is Chinese-first, a small alias
/// table maps the obvious Chinese/English title pairs (e.g. 空洞骑士：丝之歌 ↔
/// Hollow Knight: Silksong) for entries whose English name is missing.
enum FlydigiGameMatcher {
    /// Comparison key: case-, diacritic- and width-insensitive, alphanumerics only.
    static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map { String($0) }.joined()
    }

    /// Keys for a scanned game: its display names, bundle id and bundle stem.
    static func keys(names: [String], bundleID: String?, stem: String) -> Set<String> {
        Set((names + [bundleID, stem].compactMap { $0 }).map(normalize).filter { !$0.isEmpty })
    }

    static func isOptimized(gameKeys: Set<String>, catalog: [FlydigiEngineGame]) -> Bool {
        guard !gameKeys.isEmpty, !catalog.isEmpty else { return false }
        let scanned = expand(gameKeys)
        return catalog.contains { game in
            let engineKeys = expand(Set(
                [game.displayName, game.englishName, game.id].map(normalize).filter { !$0.isEmpty }
            ))
            return !engineKeys.isDisjoint(with: scanned)
        }
    }

    /// Adds every member of any alias group the keys already belong to.
    private static func expand(_ keys: Set<String>) -> Set<String> {
        var expanded = keys
        for group in aliasGroups where group.contains(where: keys.contains) {
            expanded.formUnion(group)
        }
        return expanded
    }

    /// Normalized Chinese/English title pairs (already key-form) for engine
    /// entries whose English name is absent or divergent, covering the games
    /// found on this machine plus the most common catalog titles. Not meant to
    /// be exhaustive: the engine's own `enDisplayName` handles most
    /// cross-language matches directly.
    private static let aliasGroups: [[String]] = [
        ["空洞骑士丝之歌", "hollowknightsilksong", "silksong"],
        ["空洞骑士", "hollowknight"],
        ["黑神话悟空", "blackmythwukong"],
        ["幻兽帕鲁", "palworld"],
        ["只狼", "sekiro"],
        ["艾尔登法环", "eldenring"],
        ["原神", "genshinimpact", "yuanshen"],
        ["崩坏星穹铁道", "honkaistarrail"],
        ["鸣潮", "wutheringwaves"],
        ["燕云十六声", "wherewindsmeet"],
        ["街头霸王6", "streetfighter6"],
        ["剑星", "stellarblade"],
        ["真三国无双起源", "dynastywarriorsorigins"],
        ["最终幻想16", "finalfantasy16"],
    ]
}
