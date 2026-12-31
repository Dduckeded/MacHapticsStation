import Darwin
import Foundation

/// Read process metadata only; never opens files inside another Wine installation.
struct EngineProcessInspector {
    enum PortState: Equatable { case available, own, foreign }

    let config: XHapticsInstallConfig
    private let name = "xHaptics Engine.exe"
    private static let port: UInt16 = 18757

    func enginePIDs() -> Set<Int32> {
        let rows = processes()
        return Set(rows.compactMap { pid, command in
            // Wine normally exposes the Windows path, sometimes followed by arguments.
            guard command == name || command.hasPrefix(name + " ")
                    || command.contains("\\\(name)") || command.hasSuffix("/\(name)") else { return nil }
            return belongsToPrefix(pid) ? pid : nil
        })
    }

    func bridgePIDs() -> Set<Int32> {
        let binary = config.bridge.resolvingSymlinksInPath().path
        return Set(processes().compactMap { pid, command in
            guard command.hasPrefix(config.bridge.path + " ") || command == config.bridge.path else { return nil }
            return openPaths(pid, select: ["-d", "txt"]).contains(binary) ? pid : nil
        })
    }

    /// True when this install's wineserver is already serving the prefix.
    func serverRunning() -> Bool {
        let server = config.wineServer.path
        return processes().contains { _, command in
            command == server || command.hasPrefix(server + " ")
        }
    }

    func portState() -> PortState {
        guard !canBindPort() else { return .available }
        let output = EngineTool.output("/usr/sbin/lsof",
                                      ["-nP", "-iTCP:\(Self.port)", "-sTCP:LISTEN", "-Fpn"]) ?? ""
        var candidates: Set<Int32> = []
        var pid: Int32?
        for field in output.split(separator: "\n") {
            if field.first == "p" { pid = Int32(field.dropFirst()) }
            if let pid, field == "n127.0.0.1:\(Self.port)" || field == "n*:\(Self.port)" {
                candidates.insert(pid)
            }
        }
        // If bind reports a conflict but lsof cannot identify a listener (e.g.
        // another user owns it), fail closed. Never accept its HTTP response.
        guard !candidates.isEmpty, candidates.allSatisfy(belongsToPrefix),
              !enginePIDs().isEmpty else { return .foreign }
        return .own
    }

    private func belongsToPrefix(_ pid: Int32) -> Bool {
        let prefix = config.prefix.resolvingSymlinksInPath().path
        // Mapped PE files, cwd or opened registry files tie Wine to its actual
        // prefix even when its argv or environment no longer looks like the loader.
        if openPaths(pid).contains(where: { $0 == prefix || $0.hasPrefix(prefix + "/") }) { return true }
        // A helper can hold a listener without keeping files in its prefix open.
        // Read NUL-delimited env entries: `ps eww` can't unambiguously distinguish
        // paths containing spaces from arguments or other environment variables.
        return hasPrefixEnvironment(pid, path: config.prefix.path)
    }

    private func hasPrefixEnvironment(_ pid: Int32, path: String) -> Bool {
        var query: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, u_int(query.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return false }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&query, u_int(query.count), &buffer, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return false }
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0 else { return false }
        let start = MemoryLayout<Int32>.size
        guard let pathEnd = buffer[start..<size].firstIndex(of: 0),
              let argvStart = buffer[pathEnd..<size].firstIndex(where: { $0 != 0 }) else { return false }
        let binding = Array("WINEPREFIX=\(path)".utf8)
        // Skip argv, preserving empty arguments; then compare entire env entries.
        return buffer[argvStart..<size].split(separator: 0, omittingEmptySubsequences: false)
            .dropFirst(argc).contains { $0.elementsEqual(binding) }
    }

    private func openPaths(_ pid: Int32, select: [String] = []) -> [String] {
        let output = EngineTool.output("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-Fn"] + select) ?? ""
        return output.split(separator: "\n").filter { $0.hasPrefix("n/") }.map { String($0.dropFirst()) }
    }

    private func processes() -> [(Int32, String)] {
        let output = EngineTool.output("/bin/ps", ["-axww", "-o", "pid=,command="]) ?? ""
        return output.split(separator: "\n").compactMap { row in
            let fields = row.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]) else { return nil }
            return (pid, String(fields[1]))
        }
    }

    private func canBindPort() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // Allow reuse across TIME_WAIT, but not while another socket listens.
        var allowReuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &allowReuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = Self.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}
