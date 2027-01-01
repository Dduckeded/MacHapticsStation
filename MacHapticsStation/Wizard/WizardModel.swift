import SwiftUI

enum WizardPage: Int {
    case welcome
    case engine
    case install
    case completion
}

@MainActor
final class WizardModel: ObservableObject {
    static let slideAnimation = Animation.easeInOut(duration: 0.45)

    @Published private(set) var page: WizardPage = .welcome
    /// Direction of the current page slide: `true` moves content to the left.
    @Published private(set) var isMovingForward = true
    @Published private(set) var savedControllers: [SavedController] = []
    @Published private(set) var detectedControllers: [DetectedController] = []
    @Published private(set) var selectedEngines: Set<EngineChoice> = []
    @Published private(set) var installPhase: InstallPhase = .idle
    /// Last reported progress, kept so the bar does not reset when an install fails.
    @Published private(set) var installProgress: Double = 0
    /// Always nil during first-run setup: controllers are added after it.
    @Published private(set) var selectedControllerID: String?
    /// Install payloads of unselected engines, offered for deletion on the completion page.
    @Published private(set) var cleanupOffer: [EnginePayload] = []
    /// Bytes freed by the last cleanup; cleared again after a few seconds.
    @Published private(set) var cleanupFreedBytes: Int64?
    @Published private(set) var cleanupError: String?

    /// Backend hook that installs the chosen engines and reports phases.
    /// When nil, a ~3s install is simulated.
    var engineInstaller: ((Set<EngineChoice>, @escaping (InstallPhase) -> Void) -> Void)?

    /// Backend hook for leftover install payloads. When nil, nothing is offered.
    var payloadCleaner: (any EnginePayloadCleaning)?

    /// Called when the user taps "开始使用".
    var onFinish: () -> Void = {}

    private let detector: ControllerDetecting?
    private let store: ControllerStoring?
    private var isDetecting = false
    private var installAttempt = 0
    private var simulationTask: Task<Void, Never>?

    init(detector: ControllerDetecting? = nil, store: ControllerStoring? = nil) {
        self.detector = detector
        self.store = store
        savedControllers = store?.load() ?? []
    }

    // MARK: - Detection
    // Not used by the setup wizard; drives the main UI's 添加手柄 page.

    func startDetection() {
        guard !isDetecting, let detector else { return }
        isDetecting = true
        detector.onControllersChanged = { [weak self] controllers in
            Self.onMain {
                self?.detectedControllers = controllers
                self?.reconcileSavedControllers(with: controllers)
            }
        }
        detector.start()
    }

    func stopDetection() {
        detector?.stop()
        isDetecting = false
    }

    // MARK: - Navigation

    /// The welcome page's "安装引擎" button. Only acts on the welcome page, so a second
    /// click during the slide cannot skip past engine selection.
    func showEngineSelection() {
        guard page == .welcome else { return }
        go(to: .engine)
    }

    func advance() {
        guard let next = WizardPage(rawValue: page.rawValue + 1) else { return }
        go(to: next)
    }

    func back() {
        switch page {
        case .engine:
            go(to: .welcome)
        case .install:
            // Only a failed install may be abandoned.
            guard case .failed = installPhase else { return }
            go(to: .engine)
        case .welcome, .completion:
            break
        }
    }

    private func go(to target: WizardPage) {
        guard target != page else { return }
        let forward = target.rawValue > page.rawValue
        if forward == isMovingForward {
            slide(to: target)
        } else {
            // The outgoing page must re-render with the new transition before it is removed.
            isMovingForward = forward
            DispatchQueue.main.async { [weak self] in self?.slide(to: target) }
        }
    }

    private func slide(to target: WizardPage) {
        withAnimation(Self.slideAnimation) { page = target }
    }

    // MARK: - Controllers
    // Used by the main UI's 添加手柄 page and its `ControllerPickerSheet`.

    func isAdded(_ controller: DetectedController) -> Bool {
        if savedControllers.contains(where: { $0.matches(controller) }) { return true }
        return false
    }

    func isAdded(_ controller: DetectedController, bluetoothAddress: String?) -> Bool {
        if isAdded(controller) { return true }
        if let bluetoothAddress, isAdded(bluetoothAddress: bluetoothAddress) { return true }
        return false
    }

    func isAdded(bluetoothAddress: String) -> Bool {
        let normalized = BluetoothReconnectStore.normalize(bluetoothAddress)
        guard !normalized.isEmpty else { return false }
        return savedControllers.contains { $0.resolvedBluetoothAddress == normalized }
    }

    func detectedController(
        matching saved: SavedController,
        bluetoothAddressForDetected: ((DetectedController) -> String?)? = nil
    ) -> DetectedController? {
        if let live = detectedControllers.first(where: { saved.matches($0) }) {
            return live
        }
        if let address = saved.resolvedBluetoothAddress, let bluetoothAddressForDetected {
            if let live = detectedControllers.first(where: { bluetoothAddressForDetected($0) == address }) {
                return live
            }
        }
        if saved.isBluetoothOnly || saved.resolvedBluetoothAddress != nil {
            return uniqueNameMatch(saved, in: detectedControllers)
        }
        return nil
    }

    func addControllers(
        _ controllers: [DetectedController],
        bluetoothAddresses: [String: String] = [:]
    ) {
        let new = controllers.filter { controller in
            let address = bluetoothAddresses[controller.id]
                ?? BluetoothReconnectStore.address(fromSerial: controller.serialNumber)
            return !isAdded(controller, bluetoothAddress: address)
        }
        guard !new.isEmpty else { return }
        savedControllers += new.map { controller in
            let address = bluetoothAddresses[controller.id]
                ?? BluetoothReconnectStore.address(fromSerial: controller.serialNumber)
            return SavedController(
                id: controller.id,
                name: controller.name,
                vendorID: controller.vendorID,
                productID: controller.productID,
                serialNumber: controller.serialNumber,
                bluetoothAddress: address
            )
        }
        store?.save(savedControllers)
    }

    /// Saves pads that never enumerated as HID (misidentified Bluetooth rows).
    func addBluetoothControllers(_ devices: [BluetoothPairedDevice]) {
        let new = devices.filter { !isAdded(bluetoothAddress: $0.address) }
        guard !new.isEmpty else { return }
        savedControllers += new.map { device in
            SavedController(
                id: SavedController.bluetoothOnlyID(address: device.address),
                name: device.name,
                serialNumber: device.address,
                bluetoothAddress: BluetoothReconnectStore.normalize(device.address)
            )
        }
        store?.save(savedControllers)
    }

    /// Fills missing Bluetooth addresses on existing saves using paired-pad names.
    func attachBluetoothAddresses(from devices: [BluetoothPairedDevice]) {
        var changed = false
        for index in savedControllers.indices {
            if savedControllers[index].resolvedBluetoothAddress != nil { continue }
            let name = savedControllers[index].name
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !name.isEmpty else { continue }
            let matches = devices.filter {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name
            }
            guard matches.count == 1 else { continue }
            savedControllers[index].bluetoothAddress = matches[0].address
            changed = true
        }
        if changed {
            store?.save(savedControllers)
        }
    }

    func removeController(id: String) {
        savedControllers.removeAll { $0.id == id }
        store?.save(savedControllers)
    }

    /// When a Bluetooth-only save later enumerates as HID, adopt the live id
    /// so engine choice and connection status keep working.
    private func reconcileSavedControllers(with detected: [DetectedController]) {
        var changed = false
        for index in savedControllers.indices {
            guard savedControllers[index].isBluetoothOnly else { continue }
            guard let live = detected.first(where: { savedControllers[index].matches($0) })
                    ?? uniqueNameMatch(savedControllers[index], in: detected) else { continue }
            if savedControllers.contains(where: { $0.id == live.id && $0.id != savedControllers[index].id }) {
                continue
            }
            savedControllers[index].id = live.id
            savedControllers[index].name = live.name
            savedControllers[index].vendorID = live.vendorID
            savedControllers[index].productID = live.productID
            savedControllers[index].serialNumber = live.serialNumber
            if savedControllers[index].bluetoothAddress == nil {
                savedControllers[index].bluetoothAddress =
                    BluetoothReconnectStore.address(fromSerial: live.serialNumber)
            }
            changed = true
        }
        if changed {
            store?.save(savedControllers)
        }
    }

    private func uniqueNameMatch(
        _ saved: SavedController,
        in detected: [DetectedController]
    ) -> DetectedController? {
        let name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return nil }
        let matches = detected.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name
        }
        return matches.count == 1 ? matches[0] : nil
    }

    // MARK: - Engines

    func toggleEngine(_ choice: EngineChoice) {
        if selectedEngines.contains(choice) {
            selectedEngines.remove(choice)
        } else {
            selectedEngines.insert(choice)
        }
    }

    // MARK: - Install

    /// Starts (or retries) installing the selected engines.
    func beginInstall() {
        guard !selectedEngines.isEmpty else { return }
        if case .running = installPhase { return }

        simulationTask?.cancel()
        installAttempt += 1
        let attempt = installAttempt
        let engines = selectedEngines

        installProgress = 0
        cleanupOffer = []
        cleanupFreedBytes = nil
        cleanupError = nil
        installPhase = .running(progress: 0, statusText: "正在准备安装…")
        if page == .engine { advance() }

        if let engineInstaller {
            engineInstaller(engines) { [weak self] phase in
                Self.onMain { self?.apply(phase, attempt: attempt) }
            }
        } else {
            simulateInstall(attempt: attempt)
        }
    }

    func finishSetup() {
        onFinish()
    }

    private func apply(_ phase: InstallPhase, attempt: Int) {
        // Drop late callbacks from an earlier attempt or after a final state.
        guard attempt == installAttempt, case .running = installPhase else { return }
        switch phase {
        case .idle:
            return
        case let .running(progress, statusText):
            installProgress = min(max(progress, 0), 1)
            installPhase = .running(progress: installProgress, statusText: statusText)
        case .failed:
            installPhase = phase
        case .done:
            installProgress = 1
            installPhase = .done
            saveEngineChoice()
            cleanupOffer = unselectedPayloads()
            // Let the full bar be seen before moving on.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let self, self.page == .install, self.installAttempt == attempt else { return }
                self.advance()
            }
        }
    }

    // MARK: - Payload cleanup

    /// Deletes the offered payloads. If that fails, whatever is still on disk stays on offer.
    func performCleanup() {
        guard let payloadCleaner, !cleanupOffer.isEmpty else { return }
        cleanupError = nil
        do {
            let freed = try payloadCleaner.deletePayloads(cleanupOffer)
            cleanupOffer = []
            cleanupFreedBytes = freed
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.cleanupFreedBytes = nil
            }
        } catch {
            cleanupOffer = unselectedPayloads()
            cleanupError = "删除失败：\(error.localizedDescription)"
        }
    }

    func keepPayloads() {
        cleanupOffer = []
        cleanupError = nil
    }

    private func unselectedPayloads() -> [EnginePayload] {
        let unselected = Set(EngineChoice.allCases).subtracting(selectedEngines)
        return payloadCleaner?.deletablePayloads(for: unselected) ?? []
    }

    /// `SavedController` holds a single engine; when both are installed,
    /// Flydigi controllers prefer X-Haptics and others the adaptive engine.
    private func saveEngineChoice() {
        guard let index = savedControllers.firstIndex(where: { $0.id == selectedControllerID }) else { return }
        let preferred: EngineChoice = savedControllers[index].isFlydigi ? .xhaptics : .adaptive
        savedControllers[index].engineChoice =
            selectedEngines.contains(preferred) ? preferred : selectedEngines.first
        store?.save(savedControllers)
    }

    private func simulateInstall(attempt: Int) {
        let statuses = ["正在检查系统环境…", "正在下载引擎组件…", "正在安装振动引擎…", "正在配置手柄…", "正在完成安装…"]
        simulationTask = Task { [weak self] in
            let ticks = 30
            for tick in 1...ticks {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if Task.isCancelled { return }
                let progress = Double(tick) / Double(ticks)
                let status = statuses[min((tick - 1) * statuses.count / ticks, statuses.count - 1)]
                self?.apply(.running(progress: progress, statusText: status), attempt: attempt)
            }
            self?.apply(.done, attempt: attempt)
        }
    }

    private nonisolated static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    }
}
