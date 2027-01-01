import AppKit
import Foundation
import IOBluetooth
import IOKit

/// One paired Bluetooth device shown in the 添加手柄 sheet.
struct BluetoothPairedDevice: Identifiable, Equatable {
    var id: String { address }
    let address: String
    let name: String
    let isConnected: Bool
    let classOfDevice: UInt32
    let classInfo: BluetoothClassInfo

    var isClearlyIrrelevant: Bool { classInfo.isClearlyIrrelevant }
}

enum BluetoothRowActivity: Equatable {
    case idle
    case connecting
    case disconnecting
}

/// Lists paired IOBluetooth devices, connects/disconnects them, and reconnects
/// Station-opened addresses after wake. IOBluetooth callbacks arrive on
/// arbitrary run-loop threads and are marshalled onto the main actor.
@MainActor
final class BluetoothPanelModel: ObservableObject {
    @Published private(set) var devices: [BluetoothPairedDevice] = []
    @Published private(set) var bluetoothPoweredOn = true
    @Published private(set) var activity: [String: BluetoothRowActivity] = [:]
    @Published private(set) var errors: [String: String] = [:]
    /// When true, hide headsets, keyboards, and other clearly-irrelevant rows.
    /// The compact 添加手柄 sheet starts with this on so pads stay in view.
    @Published var hideIrrelevantDevices = true

    var visibleDevices: [BluetoothPairedDevice] {
        if hideIrrelevantDevices {
            return devices.filter { $0.classInfo.keepVisibleWhenFiltering }
        }
        return devices
    }

    private let store: BluetoothReconnectStore
    private let connectQueue = DispatchQueue(label: "local.machaptics.bluetooth.connect", qos: .userInitiated)
    private var started = false
    private var sink: BluetoothNotificationSink?
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var wakeTask: Task<Void, Never>?
    /// ~15 s page timeout, matching the feasibility study's observed connect window.
    /// HCI page timeout is in 0.625 ms slots (`BluetoothGetSlotsFromSeconds` is a C macro).
    private nonisolated static let pageTimeoutSlots = BluetoothHCIPageTimeout(24_000)
    private nonisolated static let connectTimeoutMessage = "连接超时，请确认手柄已开机并处于蓝牙模式"
    /// `kIOBluetoothConnectionAlreadyExists` is a C macro Swift does not import.
    private nonisolated static let connectionAlreadyExists = IOReturn(bitPattern: 0xE002_0002)

    init(store: BluetoothReconnectStore = BluetoothReconnectStore()) {
        self.store = store
    }

    func start() {
        guard !started else { return }
        started = true
        let sink = BluetoothNotificationSink(model: self)
        self.sink = sink
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: sink,
            selector: #selector(BluetoothNotificationSink.deviceConnected(_:device:))
        )
        observeWorkspace()
        startPoll()
        refresh()
    }

    func stop() {
        guard started else { return }
        started = false
        wakeTask?.cancel()
        wakeTask = nil
        pollTimer?.invalidate()
        pollTimer = nil
        connectNotification?.unregister()
        connectNotification = nil
        disconnectNotifications.values.forEach { $0.unregister() }
        disconnectNotifications.removeAll()
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        sink = nil
    }

    func refresh() {
        bluetoothPoweredOn = Self.hostPoweredOn()
        let snapshot = Self.snapshotPairedDevices()
        if snapshot != devices {
            devices = snapshot
        }
        reregisterDisconnectNotifications()
        // Drop errors for devices that are now connected.
        for device in snapshot where device.isConnected {
            errors[device.address] = nil
        }
    }

    func activity(for address: String) -> BluetoothRowActivity {
        activity[BluetoothReconnectStore.normalize(address)] ?? .idle
    }

    func error(for address: String) -> String? {
        errors[BluetoothReconnectStore.normalize(address)]
    }

    /// Manual connect is always allowed, including while the USB pad is in use.
    func connect(address: String) {
        performConnect(address: address, persistOnSuccess: true)
    }

    func disconnect(address: String) {
        let normalized = BluetoothReconnectStore.normalize(address)
        guard activity[normalized] == nil || activity[normalized] == .idle else { return }
        activity[normalized] = .disconnecting
        errors[normalized] = nil

        connectQueue.async { [weak self] in
            let result = Self.closeConnection(address: normalized)
            Task { @MainActor in
                guard let self else { return }
                self.activity[normalized] = .idle
                if result.success {
                    self.store.remove(normalized)
                } else if let message = result.message {
                    self.errors[normalized] = message
                }
                self.refresh()
            }
        }
    }

    fileprivate func handleRadioEvent() {
        refresh()
    }

    // MARK: - Connect

    private func performConnect(address: String, persistOnSuccess: Bool) {
        let normalized = BluetoothReconnectStore.normalize(address)
        guard activity[normalized] == nil || activity[normalized] == .idle else { return }
        if devices.first(where: { $0.address == normalized })?.isConnected == true {
            if persistOnSuccess { store.add(normalized) }
            return
        }

        activity[normalized] = .connecting
        errors[normalized] = nil

        connectQueue.async { [weak self] in
            let result = Self.openConnection(address: normalized)
            Task { @MainActor in
                guard let self else { return }
                self.activity[normalized] = .idle
                if result.success {
                    if persistOnSuccess { self.store.add(normalized) }
                    self.errors[normalized] = nil
                } else {
                    self.errors[normalized] = result.message ?? Self.connectTimeoutMessage
                }
                self.refresh()
            }
        }
    }

    /// Runs on `connectQueue`. `openConnection` is synchronous and may take ~15 s.
    private nonisolated static func openConnection(address: String) -> (success: Bool, message: String?) {
        guard let device = IOBluetoothDevice(addressString: address) else {
            return (false, "找不到该蓝牙设备")
        }
        if device.isConnected() {
            return (true, nil)
        }
        let status = device.openConnection(
            nil,
            withPageTimeout: pageTimeoutSlots,
            authenticationRequired: false
        )
        if status == kIOReturnSuccess || device.isConnected() {
            return (true, nil)
        }
        if status == connectionAlreadyExists {
            return (true, nil)
        }
        return (false, connectFailureMessage(status: status))
    }

    private nonisolated static func closeConnection(address: String) -> (success: Bool, message: String?) {
        guard let device = IOBluetoothDevice(addressString: address) else {
            return (false, "找不到该蓝牙设备")
        }
        if !device.isConnected() {
            return (true, nil)
        }
        let status = device.closeConnection()
        if status == kIOReturnSuccess || !device.isConnected() {
            return (true, nil)
        }
        return (false, "断开失败")
    }

    private nonisolated static func connectFailureMessage(status: IOReturn) -> String {
        if status == kIOReturnTimeout || status == kIOReturnNoDevice {
            return connectTimeoutMessage
        }
        // HCI page timeout is commonly surfaced as a generic I/O error after ~15 s.
        return "连接失败，请确认手柄已开机并处于蓝牙模式"
    }

    // MARK: - Wake reconnect

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        let wake = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleWakeReconnect()
            }
        }
        workspaceObservers = [wake]
    }

    private func scheduleWakeReconnect() {
        wakeTask?.cancel()
        wakeTask = Task { [weak self] in
            // Give the Bluetooth stack a moment to come back after sleep.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.reconnectPersistedDevices()
        }
    }

    /// Best-effort reopen of addresses Station previously connected.
    /// Skips controller-like devices while the USB Flydigi pad is attached.
    private func reconnectPersistedDevices() {
        refresh()
        let usbActive = BluetoothUSBGuard.isUSBControllerActive()
        let addresses = store.load()
        for address in addresses {
            guard let device = devices.first(where: { $0.address == address }) else { continue }
            if device.isConnected { continue }
            if usbActive && shouldSkipAutoReconnect(device) { continue }
            performConnect(address: address, persistOnSuccess: true)
        }
    }

    /// Auto-reconnect only: do not open a Bluetooth personality of the pad
    /// while 37D7:2502 is on USB. Headsets/keyboards in the persist set still reconnect.
    private func shouldSkipAutoReconnect(_ device: BluetoothPairedDevice) -> Bool {
        if device.classInfo.isControllerRelevant { return true }
        if BluetoothClassDecoder.nameLooksLikeController(device.name) { return true }
        return false
    }

    // MARK: - Snapshot / notifications

    private func startPoll() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func reregisterDisconnectNotifications() {
        guard let sink else { return }
        let live = Set(devices.map(\.address))
        for (address, token) in disconnectNotifications where !live.contains(address) {
            token.unregister()
            disconnectNotifications[address] = nil
        }
        for device in devices where disconnectNotifications[device.address] == nil {
            guard let btDevice = IOBluetoothDevice(addressString: device.address) else { continue }
            if let token = btDevice.register(
                forDisconnectNotification: sink,
                selector: #selector(BluetoothNotificationSink.deviceDisconnected(_:device:))
            ) {
                disconnectNotifications[device.address] = token
            }
        }
    }

    private static func hostPoweredOn() -> Bool {
        guard let controller = IOBluetoothHostController.default() else { return false }
        return controller.powerState == kBluetoothHCIPowerStateON
    }

    private static func snapshotPairedDevices() -> [BluetoothPairedDevice] {
        let raw = IOBluetoothDevice.pairedDevices() ?? []
        let devices = raw.compactMap { $0 as? IOBluetoothDevice }
        return devices.compactMap { device -> BluetoothPairedDevice? in
            let address = BluetoothReconnectStore.normalize(device.addressString ?? "")
            guard !address.isEmpty else { return nil }
            let name = (device.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? (device.nameOrAddress ?? address)
            let classOfDevice = UInt32(device.classOfDevice)
            return BluetoothPairedDevice(
                address: address,
                name: name,
                isConnected: device.isConnected(),
                classOfDevice: classOfDevice,
                classInfo: BluetoothClassDecoder.info(classOfDevice: classOfDevice, name: name)
            )
        }
        .sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected && !rhs.isConnected }
            if lhs.classInfo.isControllerRelevant != rhs.classInfo.isControllerRelevant {
                return lhs.classInfo.isControllerRelevant && !rhs.classInfo.isControllerRelevant
            }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.address < rhs.address
        }
    }
}

// MARK: - IOBluetooth notification sink
//
// Selectors are invoked on IOBluetooth's run-loop thread. Hop to the main actor
// before touching published state.

private final class BluetoothNotificationSink: NSObject {
    weak var model: BluetoothPanelModel?

    init(model: BluetoothPanelModel) {
        self.model = model
    }

    @objc func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        Task { @MainActor in
            self.model?.handleRadioEvent()
        }
    }

    @objc func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        Task { @MainActor in
            self.model?.handleRadioEvent()
        }
    }
}
