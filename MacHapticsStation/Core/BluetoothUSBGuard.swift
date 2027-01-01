import Foundation
import IOKit
import IOKit.hid

/// Detects whether the Flydigi USB controller (37D7:2502) is currently attached.
/// Used only to skip automatic Bluetooth reconnect of saved pads; a user
/// checking a disconnected pad in the picker is never blocked.
enum BluetoothUSBGuard {
    static let usbVendorID = 0x37D7
    static let usbProductID = 0x2502

    static func isUSBControllerActive() -> Bool {
        hidDevicePresent() || usbRegistryPresent()
    }

    private static func hidDevicePresent() -> Bool {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey: usbVendorID,
            kIOHIDProductIDKey: usbProductID
        ]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(
            manager,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )
        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        defer {
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.defaultMode.rawValue
            )
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        guard openResult == kIOReturnSuccess else { return usbRegistryPresent() }
        guard let copied = IOHIDManagerCopyDevices(manager) else { return false }
        let devices = copied as NSSet
        return devices.count > 0
    }

    /// Fallback when Input Monitoring blocks HID enumeration: walk IOUSB host devices.
    private static func usbRegistryPresent() -> Bool {
        var iterator: io_iterator_t = 0
        let matching = IOServiceMatching("IOUSBHostDevice")
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }

        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            let vendor = intProperty(service, key: "idVendor")
            let product = intProperty(service, key: "idProduct")
            if vendor == usbVendorID && product == usbProductID {
                return true
            }
        }
        return false
    }

    private static func intProperty(_ service: io_service_t, key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(
            service,
            key as CFString,
            kCFAllocatorDefault,
            0
        ) else { return nil }
        let raw = value.takeRetainedValue()
        if let number = raw as? NSNumber {
            return number.intValue
        }
        return nil
    }
}
