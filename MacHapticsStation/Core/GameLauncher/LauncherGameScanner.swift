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
        let flydigi = flydigiSupportNote()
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
                flydigiSupportNote: flydigi,
                enhancedSupportNote: enhanced
                    ? "✓ 已生成强化引擎适配"
                    : "✗ 尚未适配，点击左侧强化引擎设置生成"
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
        return category == "public.app-category.games"
            || category?.hasPrefix("public.app-category.games.") == true
            || category?.hasSuffix("-games") == true
            || bundle.infoDictionary?["SteamAppId"] != nil
            || bundle.url(forResource: "steam_appid", withExtension: "txt") != nil
    }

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

    private static func flydigiSupportNote() -> String {
        let installed = XHapticsInstallConfig.current.isComplete
        let hid = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches = DetectedController.flydigiVendorIDs.map { [kIOHIDVendorIDKey: $0] }
        IOHIDManagerSetDeviceMatchingMultiple(hid, matches as CFArray)
        // Enumeration alone doesn't open the HID device or request Input Monitoring.
        let connected = IOHIDManagerCopyDevices(hid).map { devices in
            (devices as NSSet).contains { value in
                let device = value as! IOHIDDevice // IOHIDManagerCopyDevices only returns HID devices.
                let vendor = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int
                if vendor == 0x37D7 { return true }
                // 0x3537 is shared with GameSir, so look for Flydigi identification.
                let names = [kIOHIDProductKey, kIOHIDManufacturerKey].compactMap {
                    IOHIDDeviceGetProperty(device, $0 as CFString) as? String
                }.joined(separator: " ").lowercased()
                let product = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int
                return vendor == 0x3537 && (product == 0x2502
                    || ["flydigi", "飞智", "apex", "vader", "direwolf", "dunefox"].contains(where: names.contains))
            }
        } ?? false
        switch (connected, installed) {
        case (true, true): return "✓ 已连接飞智手柄，X-Haptics 可用"
        case (true, false): return "✗ 已连接飞智手柄，X-Haptics 未安装完整"
        case (false, true): return "✗ 未检测到飞智手柄"
        case (false, false): return "✗ 未检测到飞智手柄，X-Haptics 未安装完整"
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
