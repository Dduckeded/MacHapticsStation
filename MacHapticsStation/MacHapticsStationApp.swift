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
        // BACKEND WIRING POINT
        // Replace the stub detector and the nil store with the real
        // `ControllerDetecting` / `ControllerStoring` implementations from Core/.
        let detector: ControllerDetecting = StubDetector()
        let store: ControllerStoring? = nil

        let model = WizardModel(detector: detector, store: store)
        // Also wire here when available:
        //   model.engineInstaller = { engines, report in ... }   // nil = simulated install
        //   model.onFinish = { ... }                             // "开始使用"
        return model
    }
}
