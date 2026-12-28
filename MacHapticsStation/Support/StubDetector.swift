import Foundation

/// Fake detector for previews and pre-integration testing: reports three controllers after ~1s.
final class StubDetector: ControllerDetecting {
    var onControllersChanged: (([DetectedController]) -> Void)?

    private var pending: DispatchWorkItem?

    static let sampleControllers: [DetectedController] = [
        DetectedController(
            id: "37D7:2401:STUB0001",
            name: "Flydigi APEX 6",
            vendorID: 0x37D7,
            productID: 0x2401,
            serialNumber: "STUB0001",
            transport: .usb
        ),
        DetectedController(
            id: "045E:0B13:STUB0002",
            name: "Xbox Wireless Controller",
            vendorID: 0x045E,
            productID: 0x0B13,
            serialNumber: "STUB0002",
            transport: .bluetooth
        ),
        DetectedController(
            id: "057E:2007:",
            name: "Joy-Con (R)",
            vendorID: 0x057E,
            productID: 0x2007
        ),
    ]

    func start() {
        stop()
        let work = DispatchWorkItem { [weak self] in
            self?.onControllersChanged?(Self.sampleControllers)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    func stop() {
        pending?.cancel()
        pending = nil
    }
}
