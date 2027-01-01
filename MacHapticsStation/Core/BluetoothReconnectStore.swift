import Foundation

/// Normalizes Bluetooth MAC addresses and still reads the legacy
/// `bluetooth-reconnect.json` file written when the 选择手柄 sheet connected
/// devices from a separate Bluetooth list. Auto-connect now keys off saved
/// controllers; leftover addresses are only used as a migration fallback.
final class BluetoothReconnectStore {
    private let fileURL: URL
    private let fileManager: FileManager

    init(
        fileURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = support
                .appendingPathComponent("MacHapticsStation", isDirectory: true)
                .appendingPathComponent("bluetooth-reconnect.json", isDirectory: false)
        }
    }

    func load() -> [String] {
        guard fileManager.fileExists(atPath: fileURL.path) else { return [] }
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        do {
            let decoded = try JSONDecoder().decode([String].self, from: data)
            return decoded.map(Self.normalize).filter { !$0.isEmpty }
        } catch {
            return []
        }
    }

    func save(_ addresses: [String]) {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }

        let unique = Array(Set(addresses.map(Self.normalize).filter { !$0.isEmpty })).sorted()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(unique) else { return }

        let tempURL = directory.appendingPathComponent("bluetooth-reconnect.\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: [])
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: fileURL)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
        }
    }

    func add(_ address: String) {
        var current = load()
        let normalized = Self.normalize(address)
        guard !normalized.isEmpty, !current.contains(normalized) else { return }
        current.append(normalized)
        save(current)
    }

    func remove(_ address: String) {
        let normalized = Self.normalize(address)
        let current = load()
        let filtered = current.filter { $0 != normalized }
        if filtered.count != current.count {
            save(filtered)
        }
    }

    static func normalize(_ address: String) -> String {
        address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
            .uppercased()
    }

    /// HID serials for Bluetooth pads are often the MAC, with `:`, `-`, or no separators.
    static func address(fromSerial serial: String?) -> String? {
        guard let serial else { return nil }
        let normalized = normalize(serial)
        let parts = normalized.split(separator: ":")
        if parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) {
            return normalized
        }
        let hex = normalized.replacingOccurrences(of: ":", with: "")
        guard hex.count == 12, hex.allSatisfy(\.isHexDigit) else { return nil }
        let chars = Array(hex)
        return stride(from: 0, to: 12, by: 2)
            .map { String(chars[$0..<$0 + 2]) }
            .joined(separator: ":")
    }
}
