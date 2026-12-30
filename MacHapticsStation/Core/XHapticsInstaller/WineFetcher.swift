import Foundation

struct WineFetcher {
    // Upstream Wine (11.18, 11.19 AND 11.20 — dlls/winebus.sys/bus_iohid.c)
    // drops HID interfaces whose usage page is not GENERIC (1) with a
    // joystick/gamepad usage, so controllers exposing vendor pages (>= 0xFF00)
    // — e.g. the APEX 6's 0xFFA0/0xFFEE force-feedback interfaces — never
    // reach the engine. Upstream has NOT fixed this in any release; the
    // installer binary-patches winebus.so at install time
    // (NativeBridge/winebus-patch) to accept vendor usage pages as hidraw.
    // The patch is validated against this exact pinned build, so do not
    // change the pinned version without re-deriving the patch offsets.
    private static let releases: [(version: String, bytes: Int64)] = [
        ("11.20", 227_975_304),
    ]
    /// Minimum Wine version whose winebus.so the installer's patch supports.
    /// Vendor-page hidraw support comes from our patch, not from upstream.
    private static let minimumHidrawMajor = 11
    private static let minimumHidrawMinor = 20

    func fetch(in directory: URL, onProgress: (String, EngineDownloadProgress) -> Void) async throws -> URL {
        var failures: [String] = []
        for release in Self.releases {
            let filename = "wine-staging-\(release.version)-macos-x64.tar.xz"
            let source = URL(string: "https://github.com/Gcenx/macOS_Wine_builds/releases/download/\(release.version)/\(filename)")!
            let archive = directory.appending(path: filename)
            let download = EngineDownload(source: source, size: release.bytes, magic: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])
            do {
                try await download.fetch(to: archive) { onProgress(release.version, $0) }
                return archive
            } catch {
                try Task.checkCancellation()
                failures.append("\(release.version): \(error.localizedDescription)")
            }
        }
        throw EngineError.message("无法下载 Wine（\(failures.joined(separator: "；"))）")
    }

    func unpack(_ archive: URL, in directory: URL, to wine: URL, pruneScript: URL, log: URL) throws {
        let files = FileManager.default
        let extraction = directory.appending(path: "wine-extraction")
        if files.fileExists(atPath: extraction.path) { try files.removeItem(at: extraction) }
        try files.createDirectory(at: extraction, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: extraction) }

        try EngineTool.checked("/usr/bin/tar", ["-xJf", archive.path, "-C", extraction.path],
                               label: "解压 Wine", log: log)
        let bundles = try files.contentsOfDirectory(at: extraction, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Wine") && $0.pathExtension == "app" }
            .map { $0.appending(path: "Contents/Resources/wine") }
        let candidates = [extraction.appending(path: "wine")] + bundles
        guard let source = candidates.first(where: { Self.canRunSetup($0) }),
              source.resolvingSymlinksInPath().path.hasPrefix(extraction.resolvingSymlinksInPath().path + "/") else {
            throw EngineError.message("Wine 压缩包缺少运行文件")
        }
        try EngineTool.checked("/bin/zsh", [pruneScript.path, "--keep-wow64", source.path], label: "精简 Wine", log: log)
        guard Self.canRunSetup(source) else { throw EngineError.message("精简后的 Wine 缺少运行文件") }

        // The extracted tree is complete before it replaces any unfinished install.
        if files.fileExists(atPath: wine.path) { try files.removeItem(at: wine) }
        try files.moveItem(at: source, to: wine)
        try? files.removeItem(at: archive)
    }

    static func isUsable(_ wine: URL) -> Bool {
        let files = FileManager.default
        return files.isExecutableFile(atPath: wine.appending(path: "bin/wine").path)
            && files.isExecutableFile(atPath: wine.appending(path: "bin/wineserver").path)
            && files.fileExists(atPath: wine.appending(path: "lib/wine/x86_64-unix/winecoreaudio.so").path)
            && files.fileExists(atPath: wine.appending(path: "share/wine/nls/l_intl.nls").path)
            && isHidrawCapable(wine)
    }

    /// Reads `share/wine/wine.inf` (`Version: Wine 11.20`) so install checks stay cheap.
    /// True only for Wine versions the installer's winebus patch covers; the
    /// vendor-HID hidraw support is our patch, not an upstream capability.
    static func isHidrawCapable(_ wine: URL) -> Bool {
        guard let version = releaseVersion(wine) else { return false }
        if version.major != minimumHidrawMajor { return version.major > minimumHidrawMajor }
        return version.minor >= minimumHidrawMinor
    }

    static func releaseVersion(_ wine: URL) -> (major: Int, minor: Int)? {
        let inf = wine.appending(path: "share/wine/wine.inf")
        guard let text = try? String(contentsOf: inf, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: "Version: Wine ") else { continue }
            let token = line[range.upperBound...].split(separator: " ").first.map(String.init) ?? ""
            let parts = token.split(separator: ".")
            guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return nil }
            return (major, minor)
        }
        return nil
    }

    static func canRunSetup(_ wine: URL) -> Bool {
        isUsable(wine) && FileManager.default.fileExists(
            atPath: wine.appending(path: "lib/wine/i386-windows/ntdll.dll").path)
    }
}
