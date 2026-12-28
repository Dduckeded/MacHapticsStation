import Darwin
import Foundation

enum EngineTool {
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil,
                    cwd: URL? = nil, log: URL? = nil) throws -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.environment = environment
        task.currentDirectoryURL = cwd
        let output: FileHandle
        if let log {
            if !FileManager.default.fileExists(atPath: log.path) {
                _ = FileManager.default.createFile(atPath: log.path, contents: nil)
            }
            output = try FileHandle(forWritingTo: log)
            try output.seekToEnd()
        } else {
            output = .nullDevice
        }
        defer { if log != nil { try? output.close() } }
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        try task.run()
        task.waitUntilExit()
        return task.terminationStatus
    }

    static func checked(_ executable: String, _ arguments: [String], label: String,
                        environment: [String: String]? = nil, cwd: URL? = nil, log: URL) throws {
        let status = try run(executable, arguments, environment: environment, cwd: cwd, log: log)
        if status != 0 { throw EngineError.message("\(label)失败（退出码 \(status)），请查看 \(log.lastPathComponent)") }
    }

    static func output(_ path: String, _ arguments: [String]) -> String? {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            // lsof returns 1 for an empty selection (e.g. no listener).
            guard task.terminationStatus == 0 || (path == "/usr/sbin/lsof" && task.terminationStatus == 1) else {
                return nil
            }
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }
}

/// Serializes install/launch across app processes, and releases on process exit.
final class EngineFileLock {
    private let fd: Int32

    init(_ url: URL) throws {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw EngineError.message("无法打开引擎锁（\(errno)）") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw EngineError.message("飞智引擎正在安装或启动，请稍后重试")
        }
        fd = descriptor
    }

    func unlock() { _ = flock(fd, LOCK_UN) }
    deinit { close(fd) }
}
