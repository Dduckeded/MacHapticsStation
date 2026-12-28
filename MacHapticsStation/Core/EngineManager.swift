import Foundation

// MARK: - App settings persistence

final class AppSettingsStore {
    private static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation/settings.json")
    }

    func load() -> AppSettings {
        guard let data = try? Data(contentsOf: Self.file),
              var settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        // Earlier versions marked setup complete against a different Wine install.
        // Reoffer the installer without importing that prefix or altering saved data.
        if settings.setupCompleted, settings.installedEngines.contains(.xhaptics),
           !XHapticsInstallConfig.current.isComplete {
            settings.setupCompleted = false
        }
        return settings
    }

    func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        let url = Self.file
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Engine manager
//
// Owns the engine registry and drives the wizard's install flow.
// The frontend wires `WizardModel.engineInstaller` to `makeInstaller()`.

@MainActor
final class EngineManager: ObservableObject {
    private let settingsStore: AppSettingsStore
    private(set) var settings: AppSettings

    init(settingsStore: AppSettingsStore = AppSettingsStore()) {
        self.settingsStore = settingsStore
        self.settings = settingsStore.load()
    }

    /// Engine instances by choice, created lazily.
    private lazy var engines: [EngineChoice: HapticEngine] = [
        .xhaptics: XHapticsEngine(),
        .adaptive: AdaptiveEngine(),
    ]

    func engine(for choice: EngineChoice) -> HapticEngine {
        engines[choice] ?? AdaptiveEngine()
    }

    var installedChoices: [EngineChoice] {
        EngineChoice.allCases.filter { engines[$0]?.isInstalled == true }
    }

    /// Returns the installer closure consumed by WizardModel.engineInstaller.
    /// Installs each selected engine sequentially, reporting aggregate
    /// progress across all engines, then marks setup complete.
    /// NOTE: captures self strongly on purpose — the EngineManager must stay
    /// alive for the whole install (the closure is retained by the wizard).
    func makeInstaller() -> (Set<EngineChoice>, @escaping (InstallPhase) -> Void) -> Void {
        { choices, onPhase in
            guard !choices.isEmpty else {
                onPhase(.failed("未选择任何引擎"))
                return
            }
            Task { @MainActor in
                let ordered = EngineChoice.allCases.filter { choices.contains($0) }
                let total = Double(ordered.count)
                var failed: String?
                for (index, choice) in ordered.enumerated() {
                    let base = Double(index) / total
                    let span = 1.0 / total
                    let engine = self.engine(for: choice)
                    if engine.isInstalled {
                        onPhase(.running(progress: base + span, statusText: "\(choice.title) 已安装"))
                        continue
                    }
                    do {
                        try await engine.install { progress, text in
                            Task { @MainActor in
                                onPhase(.running(
                                    progress: base + span * max(0, min(1, progress)),
                                    statusText: text
                                ))
                            }
                        }
                    } catch {
                        failed = error.localizedDescription
                        break
                    }
                }
                if let failed {
                    onPhase(.failed(failed))
                    return
                }
                self.settings.installedEngines = Array(ordered)
                self.settings.setupCompleted = true
                self.settingsStore.save(self.settings)
                onPhase(.done)
            }
        }
    }
}
