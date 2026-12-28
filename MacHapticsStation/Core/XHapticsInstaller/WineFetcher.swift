import Foundation

struct WineFetcher {
    // Same primary and fallback releases as FlydigiLoopback/Installer/install.zsh.
    private static let releases: [(version: String, bytes: Int64)] = [
        ("11.20", 227_975_304),
        ("11.18", 193_105_336),
    ]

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
    }

    static func canRunSetup(_ wine: URL) -> Bool {
        isUsable(wine) && FileManager.default.fileExists(
            atPath: wine.appending(path: "lib/wine/i386-windows/ntdll.dll").path)
    }
}
