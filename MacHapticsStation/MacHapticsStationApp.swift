import SwiftUI

@main
struct MacHapticsStationApp: App {
    @StateObject private var root: RootModel

    init() {
        _root = StateObject(wrappedValue: Self.makeRoot())
    }

    var body: some Scene {
        WindowGroup("Mac Haptics Station") {
            RootView(model: root)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: WizardView.size.width, height: WizardView.size.height)
        .defaultPosition(.center)
        .commands {
            // Both the setup wizard and the main interface are a single window.
            CommandGroup(replacing: .newItem) {}
        }
    }

    @MainActor
    private static func makeRoot() -> RootModel {
        let setupCompleted = AppSettingsStore().load().setupCompleted
        return RootModel(
            wizard: setupCompleted ? nil : makeWizardModel(),
            makeMainWindow: makeMainWindow
        )
    }

    @MainActor
    private static func makeWizardModel() -> WizardModel {
        // BACKEND WIRING POINT — the setup wizard only needs the engine installer.
        let engineManager = EngineManager()
        let model = WizardModel()
        model.engineInstaller = engineManager.makeInstaller()
        return model
    }

    @MainActor
    private static func makeMainWindow() -> AnyView {
        // BACKEND WIRING POINT — controllers: real implementations from Core/
        // (use `StubDetector()` to test the UI without hardware).
        let controllers = WizardModel(detector: ControllerDetector(), store: ControllerStore())

        // BACKEND WIRING POINT — 飞智 engine settings: replace with the
        // Core/XHapticsSettings/ implementation.
        let xhaptics = StubXHapticsSettingsModel()

        // BACKEND WIRING POINT — 强化引擎 preferences: pass `loadPreferences:` and
        // `savePreferences:` to persist them (in-memory until then).
        let enhanced = EnhancedSettingsModel()

        // BACKEND WIRING POINT — 强化引擎 offline analysis. Nil disables "开始分析".
        let onAnalyze: ((URL, EnhancedEnginePreferences) -> Void)? = nil

        // BACKEND WIRING POINT — game launcher: replace with the
        // Core/GameLauncher/ implementation.
        let launcher = StubGameLauncher()

        return AnyView(MainWindowView(
            controllers: controllers,
            xhaptics: xhaptics,
            enhanced: enhanced,
            launcher: launcher,
            onAnalyze: onAnalyze
        ))
    }
}
