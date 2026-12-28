import Foundation

struct EngineFetcher {
    // Official Flydigi CDN. Update the version and published file size together.
    // The setup executable is downloaded on demand; never include it in the app.
    static let version = "5.0.2.12"
    static let setupURL = URL(string: "https://tencent-api.cdn.flydigi.com/app/Flydigi-Engine-\(version)-x64-setup.exe")!
    private static let setupBytes: Int64 = 61_250_144

    func fetch(in directory: URL, onProgress: (EngineDownloadProgress) -> Void) async throws -> URL {
        let destination = directory.appending(path: Self.setupURL.lastPathComponent)
        try await EngineDownload(source: Self.setupURL, size: Self.setupBytes, magic: [0x4D, 0x5A])
            .fetch(to: destination, onProgress: onProgress)
        return destination
    }
}
