import Foundation

/// Persists the user's saved controllers as JSON under Application Support.
final class ControllerStore: ControllerStoring {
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
                .appendingPathComponent("controllers.json", isDirectory: false)
        }
    }

    func load() -> [SavedController] {
        guard fileManager.fileExists(atPath: fileURL.path) else { return [] }
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        do {
            return try JSONDecoder().decode([SavedController].self, from: data)
        } catch {
            return []
        }
    }

    func save(_ controllers: [SavedController]) {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(controllers) else { return }

        let tempURL = directory.appendingPathComponent("controllers.\(UUID().uuidString).tmp")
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

    /// Adds a detected controller if its id is not already stored.
    /// Existing entries keep their engineChoice.
    func add(_ controller: DetectedController) {
        var current = load()
        if current.contains(where: { $0.id == controller.id }) {
            return
        }
        current.append(
            SavedController(
                id: controller.id,
                name: controller.name,
                vendorID: controller.vendorID,
                productID: controller.productID,
                serialNumber: controller.serialNumber,
                engineChoice: nil,
                bluetoothAddress: BluetoothReconnectStore.address(fromSerial: controller.serialNumber)
            )
        )
        save(current)
    }

    func remove(id: String) {
        let current = load()
        let filtered = current.filter { $0.id != id }
        if filtered.count != current.count {
            save(filtered)
        }
    }
}
