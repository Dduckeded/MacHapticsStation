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
        // The setup wizard only needs the engine installer. Controllers are added
        // after setup, so the future main UI should wire `ControllerDetector()`
        // (or `StubDetector()` for UI testing without hardware) and
        // `ControllerStore()` here.
        let engineManager = EngineManager()
        let model = WizardModel()
        model.engineInstaller = engineManager.makeInstaller()
        model.onFinish = {
            // Phase 1: the main control UI arrives in a later milestone.
            // For now, finishing setup closes the wizard window.
            NSApp.windows.first { $0.isKeyWindow }?.close()
                ?? NSApp.windows.first?.close()
        }
        return model
    }
}
