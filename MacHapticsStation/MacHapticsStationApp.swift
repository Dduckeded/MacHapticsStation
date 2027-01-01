import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        XHapticsLauncher.cancelPrewarm()
    }
}

@main
struct MacHapticsStationApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var root: RootModel

    init() {
        _root = StateObject(wrappedValue: Self.makeRoot())
        // Warm Wine/Rosetta/prefix off the main thread when X-Haptics is installed.
        XHapticsLauncher.prewarmAtLaunch()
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
        // BACKEND WIRING POINT — the setup wizard's engine installer.
        let engineManager = EngineManager()
        let model = WizardModel()
        model.engineInstaller = engineManager.makeInstaller()
        // Post-install payload cleanup offer (unselected engines' staged packages).
        model.payloadCleaner = EnginePayloadCleaner()
        return model
    }

    @MainActor
    private static func makeMainWindow() -> AnyView {
        // BACKEND WIRING POINT — controllers: real implementations from Core/
        // (use `StubDetector()` to test the UI without hardware).
        let controllers = WizardModel(detector: ControllerDetector(), store: ControllerStore())
        let bluetooth = BluetoothPanelModel()
        bluetooth.bindSavedAddresses {
            controllers.savedControllers.compactMap(\.resolvedBluetoothAddress)
        }
        bluetooth.onDevicesChanged = {
            controllers.attachBluetoothAddresses(from: bluetooth.controllerLikeDevices)
        }
        bluetooth.start()

        // BACKEND WIRING POINT — 飞智 engine settings: real implementation
        // from Core/XHapticsSettings/.
        let xhaptics = XHapticsSettingsModelImpl()

        // BACKEND WIRING POINT — 强化引擎 preferences: persisted via
        // Core/EnhancedEngine/EnhancedEngineStore.
        let enhancedStore = EnhancedEngineStore()
        let enhanced = EnhancedSettingsModel(
            loadPreferences: { enhancedStore.load() },
            savePreferences: { enhancedStore.save($0) }
        )

        // BACKEND WIRING POINT — 强化引擎 offline analysis via
        // Core/EnhancedEngine/ProfileBuildService.
        let profileService = ProfileBuildService()

        let launcher = GameLauncherModel()

        return AnyView(MainWindowView(
            controllers: controllers,
            bluetooth: bluetooth,
            xhaptics: xhaptics,
            enhanced: enhanced,
            launcher: launcher,
            analyzer: profileService
        ))
    }
}
