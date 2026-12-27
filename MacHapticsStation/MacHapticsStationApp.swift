import SwiftUI

@main
struct MacHapticsStationApp: App {
    @StateObject private var model: WizardModel

    init() {
        _model = StateObject(wrappedValue: Self.makeModel())
    }

    var body: some Scene {
        WindowGroup("Mac Haptics Station") {
            WizardView(model: model)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: WizardView.size.width, height: WizardView.size.height)
        .defaultPosition(.center)
        .commands {
            // The setup wizard is a single window.
            CommandGroup(replacing: .newItem) {}
        }
    }

    @MainActor
    private static func makeModel() -> WizardModel {
        // BACKEND WIRING POINT — real implementations from Core/.
        // Launch with `--stub-controllers` to use fake controllers when no
        // hardware is connected (used for UI testing).
        let stubOnly = CommandLine.arguments.contains("--stub-controllers")
        let detector: ControllerDetecting = stubOnly ? StubDetector() : ControllerDetector()
        let store: ControllerStoring? = ControllerStore()

        let engineManager = EngineManager()
        let model = WizardModel(detector: detector, store: store)
        model.engineInstaller = engineManager.makeInstaller()
        model.onFinish = {
            // Phase 1: the main control UI arrives in a later milestone.
            // For now, finishing setup closes the wizard window.
            model.stopDetection()
            NSApp.windows.first { $0.isKeyWindow }?.close()
                ?? NSApp.windows.first?.close()
        }
        return model
    }
}
