import Foundation

// MARK: - Controllers

/// How the controller is physically connected to the Mac.
enum ControllerTransport: String, Codable, Hashable {
    case usb          // wired or 2.4G receiver dongle
    case bluetooth
    case unknown
}

/// A game controller currently detected on this Mac.
struct DetectedController: Identifiable, Hashable {
    /// Stable identity, format "VID:PID:SERIAL" (serial may be empty).
    let id: String
    let name: String
    let vendorID: Int?
    let productID: Int?
    let serialNumber: String?
    let isFlydigi: Bool
    let transport: ControllerTransport

    init(
        id: String,
        name: String,
        vendorID: Int? = nil,
        productID: Int? = nil,
        serialNumber: String? = nil,
        transport: ControllerTransport = .unknown
    ) {
        self.id = id
        self.name = name
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
        self.transport = transport
        self.isFlydigi = (vendorID.map { Self.flydigiVendorIDs.contains($0) } ?? false)
    }

    /// Flydigi vendor IDs: 0x37D7 over USB, 0x3537 over Bluetooth.
    static let flydigiVendorIDs: Set<Int> = [0x37D7, 0x3537]

    /// SF Symbol name for the row icon shown in all controller lists.
    var iconSystemName: String { isFlydigi ? "gamecontroller.fill" : "gamecontroller" }
}

/// A controller the user has added to Mac Haptics Station (persisted).
struct SavedController: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var vendorID: Int?
    var productID: Int?
    var serialNumber: String?
    /// Preferred engine for this controller (nil until the engine page).
    var engineChoice: EngineChoice?
    /// Bluetooth MAC when this pad was saved from a paired BT row, or later
    /// matched to one. Nil for USB-only saves and for files written before
    /// this field existed.
    var bluetoothAddress: String?

    init(
        id: String,
        name: String,
        vendorID: Int? = nil,
        productID: Int? = nil,
        serialNumber: String? = nil,
        engineChoice: EngineChoice? = nil,
        bluetoothAddress: String? = nil
    ) {
        self.id = id
        self.name = name
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
        self.engineChoice = engineChoice
        self.bluetoothAddress = bluetoothAddress
    }

    /// Stable id for a pad saved from a Bluetooth row that never enumerated as HID.
    static func bluetoothOnlyID(address: String) -> String {
        "BT:\(BluetoothReconnectStore.normalize(address))"
    }

    var isBluetoothOnly: Bool { id.hasPrefix("BT:") }

    /// True when this save refers to the live-detected controller.
    func matches(_ detected: DetectedController) -> Bool {
        if id == detected.id { return true }
        if let savedAddress = resolvedBluetoothAddress,
           let detectedAddress = BluetoothReconnectStore.address(fromSerial: detected.serialNumber),
           savedAddress == detectedAddress {
            return true
        }
        if let savedSerial = serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let detectedSerial = detected.serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !savedSerial.isEmpty, savedSerial == detectedSerial {
            return true
        }
        return false
    }

    /// Address stored on the save, or a MAC recovered from the HID serial.
    var resolvedBluetoothAddress: String? {
        if let bluetoothAddress {
            let normalized = BluetoothReconnectStore.normalize(bluetoothAddress)
            if !normalized.isEmpty { return normalized }
        }
        return BluetoothReconnectStore.address(fromSerial: serialNumber)
    }
}

// MARK: - Engines

enum EngineChoice: String, Codable, CaseIterable, Identifiable {
    case xhaptics
    case adaptive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .xhaptics: return "使用飞智 X-Haptics 引擎"
        case .adaptive: return "使用强化引擎"
        }
    }

    var subtitle: String {
        switch self {
        case .xhaptics: return "飞智官方音频振动方案，推荐使用飞智手柄时选择"
        case .adaptive: return "通过解包游戏获得更准确的震动反馈，支持的游戏少"
        }
    }
}

/// High-level state of an engine installation, published to the wizard UI.
enum InstallPhase: Equatable {
    case idle
    case running(progress: Double, statusText: String)  // progress 0...1
    case done
    case failed(String)
}

/// A vibration engine backend. Implemented in Core/ (backend team).
protocol HapticEngine: AnyObject {
    var choice: EngineChoice { get }
    var isInstalled: Bool { get }
    /// Install the engine. Reports progress (0...1) and short status text.
    func install(onProgress: @escaping (Double, String) -> Void) async throws
    func start() async throws
    func stop()
    var isRunning: Bool { get }
}

// MARK: - Detection & persistence (backend team)

protocol ControllerDetecting: AnyObject {
    /// Called on the main thread whenever the set of detected controllers changes.
    var onControllersChanged: (([DetectedController]) -> Void)? { get set }
    func start()
    func stop()
}

protocol ControllerStoring: AnyObject {
    func load() -> [SavedController]
    func save(_ controllers: [SavedController])
}

// MARK: - App-level settings

struct AppSettings: Codable {
    var installedEngines: [EngineChoice] = []
    var setupCompleted: Bool = false
}

// MARK: - Engine install payload cleanup
//
// Engines not chosen during setup may still have staged/downloaded install
// payloads on disk; the completion page offers to delete them.

struct EnginePayload: Identifiable, Hashable {
    var id: String
    var engine: EngineChoice
    var sizeBytes: Int64
}

/// Inspects and deletes install payloads for engines the user did NOT install.
protocol EnginePayloadCleaning: AnyObject {
    /// Which payloads currently exist on disk for the given engines.
    func deletablePayloads(for unselected: Set<EngineChoice>) -> [EnginePayload]
    /// Deletes the given payloads; returns the number of bytes freed.
    @discardableResult
    func deletePayloads(_ payloads: [EnginePayload]) throws -> Int64
}
