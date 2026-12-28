import Foundation

struct EngineDownloadProgress {
    let received: Int64
    let total: Int64

    var fraction: Double { min(1, Double(received) / Double(total)) }
    var byteStatus: String { "\(received.formatted()) / \(total.formatted()) 字节" }
}

/// A finished download is retained across install retries. Failed transfers start
/// over; URLSession streams straight to disk without buffering the archive in RAM.
struct EngineDownload {
    let source: URL
    let size: Int64
    let magic: [UInt8]

    func fetch(to destination: URL, onProgress: (EngineDownloadProgress) -> Void) async throws {
        if (try? verify(destination)) != nil {
            onProgress(.init(received: size, total: size))
            return
        }
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }

        for attempt in 1...3 {
            try Task.checkCancellation()
            onProgress(.init(received: 0, total: size))
            do {
                let delegate = DownloadDelegate(download: self, destination: destination)
                for try await received in delegate.start() {
                    onProgress(.init(received: received, total: size))
                }
                try Task.checkCancellation()
                return
            } catch {
                try Task.checkCancellation()
                if attempt == 3 { throw error }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }

    fileprivate func verify(_ file: URL) throws {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize.map(Int64.init) == size else {
            throw EngineError.message("下载文件大小不符：\(source.lastPathComponent)（应为 \(size) 字节）")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.read(upToCount: magic.count) == Data(magic) else {
            throw EngineError.message("下载文件格式不符：\(source.lastPathComponent)")
        }
    }
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let download: EngineDownload
    private let destination: URL
    // URLSession delivers these callbacks on its serial delegate queue.
    private var continuation: AsyncThrowingStream<Int64, Error>.Continuation?
    private var result: Result<Void, Error>?
    private var lastUpdate = ContinuousClock.now

    init(download: EngineDownload, destination: URL) {
        self.download = download
        self.destination = destination
    }

    func start() -> AsyncThrowingStream<Int64, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 60 * 60
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            let task = session.downloadTask(with: download.source)
            self.continuation = continuation
            continuation.onTermination = { @Sendable state in
                if case .cancelled = state { session.invalidateAndCancel() }
            }
            task.resume()
            session.finishTasksAndInvalidate()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = ContinuousClock.now
        if lastUpdate.duration(to: now) >= .milliseconds(200) {
            continuation?.yield(min(download.size, totalBytesWritten))
            lastUpdate = now
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        result = Result {
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
                throw EngineError.message("下载失败（HTTP \(status)）：\(download.source.lastPathComponent)")
            }
            try download.verify(location)
            try FileManager.default.moveItem(at: location, to: destination)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let error {
            continuation?.finish(throwing: error)
        } else if case .failure(let error) = result {
            continuation?.finish(throwing: error)
        } else if case .success = result {
            continuation?.yield(download.size)
            continuation?.finish()
        } else {
            continuation?.finish(throwing: EngineError.message("下载未完成：\(download.source.lastPathComponent)"))
        }
    }
}
