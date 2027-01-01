import Foundation

/// Persists Bluetooth addresses that Station connected through the 选择手柄 panel,
/// so they can be reopened after the Mac wakes from sleep.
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
}
