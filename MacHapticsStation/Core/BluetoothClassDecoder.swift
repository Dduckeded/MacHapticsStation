import Foundation

/// Human-readable Bluetooth Class of Device, used by the 选择手柄 Bluetooth panel.
///
/// CoD layout (Bluetooth Assigned Numbers):
/// - bits 12–8: major device class
/// - bits 7–2: minor device class
/// Peripheral minor class is split: bits 7–6 are keyboard/pointing/combo,
/// bits 5–2 are joystick/gamepad/digitizer/etc.
struct BluetoothClassInfo: Equatable, Hashable {
    /// Simplified-Chinese type label shown on the row badge.
    let label: String
    /// SF Symbol for the row icon.
    let iconSystemName: String
    /// Gamepad / joystick (and toy controllers).
    let isGamepadLike: Bool
    /// Pointing, digitizer, or combo — Flydigi Dinput advertises pointing+digitizer
    /// and macOS labels it as a Magic Trackpad, so these stay visually prominent.
    let isPossibleMislabeledPad: Bool
    /// Headsets, keyboards, phones, and other devices the panel de-emphasizes.
    let isClearlyIrrelevant: Bool
    /// Mice stay visible when the irrelevant-device filter is on, because a pad
    /// can be mislabeled as a mouse.
    let keepVisibleWhenFiltering: Bool

    /// Pads and devices that might actually be pads stay at full opacity.
    var isControllerRelevant: Bool { isGamepadLike || isPossibleMislabeledPad }

    init(
        label: String,
        iconSystemName: String,
        isGamepadLike: Bool,
        isPossibleMislabeledPad: Bool,
        isClearlyIrrelevant: Bool,
        keepVisibleWhenFiltering: Bool? = nil
    ) {
        self.label = label
        self.iconSystemName = iconSystemName
        self.isGamepadLike = isGamepadLike
        self.isPossibleMislabeledPad = isPossibleMislabeledPad
        self.isClearlyIrrelevant = isClearlyIrrelevant
        self.keepVisibleWhenFiltering = keepVisibleWhenFiltering
            ?? (!isClearlyIrrelevant || isPossibleMislabeledPad)
    }
}

enum BluetoothClassDecoder {
    // Major device class (bits 12–8).
    private static let majorMiscellaneous: UInt32 = 0x00
    private static let majorComputer: UInt32 = 0x01
    private static let majorPhone: UInt32 = 0x02
    private static let majorLAN: UInt32 = 0x03
    private static let majorAudio: UInt32 = 0x04
    private static let majorPeripheral: UInt32 = 0x05
    private static let majorImaging: UInt32 = 0x06
    private static let majorWearable: UInt32 = 0x07
    private static let majorToy: UInt32 = 0x08
    private static let majorHealth: UInt32 = 0x09
    private static let majorUnclassified: UInt32 = 0x1F

    // Peripheral minor: bits 7–6 of CoD = bits 5–4 of the 6-bit minor field.
    private static let peripheralKeyboard: UInt32 = 0x10
    private static let peripheralPointing: UInt32 = 0x20
    private static let peripheralCombo: UInt32 = 0x30

    // Peripheral minor: bits 5–2 of CoD = bits 3–0 of the 6-bit minor field.
    private static let peripheralJoystick: UInt32 = 0x01
    private static let peripheralGamepad: UInt32 = 0x02
    private static let peripheralRemote: UInt32 = 0x03
    private static let peripheralSensing: UInt32 = 0x04
    private static let peripheralDigitizer: UInt32 = 0x05
    private static let peripheralCardReader: UInt32 = 0x06
    private static let peripheralDigitalPen: UInt32 = 0x07
    private static let peripheralScanner: UInt32 = 0x08
    private static let peripheralGestural: UInt32 = 0x09

    static func majorDeviceClass(_ classOfDevice: UInt32) -> UInt32 {
        (classOfDevice >> 8) & 0x1F
    }

    static func minorDeviceClass(_ classOfDevice: UInt32) -> UInt32 {
        (classOfDevice >> 2) & 0x3F
    }

    /// Decode a 24-bit Class of Device value into a UI badge.
    static func decode(_ classOfDevice: UInt32) -> BluetoothClassInfo {
        let major = majorDeviceClass(classOfDevice)
        let minor = minorDeviceClass(classOfDevice)

        switch major {
        case majorPeripheral:
            return decodePeripheral(minor: minor)
        case majorAudio:
            return decodeAudio(minor: minor)
        case majorComputer:
            return BluetoothClassInfo(
                label: computerLabel(minor),
                iconSystemName: "laptopcomputer",
                isGamepadLike: false,
                isPossibleMislabeledPad: false,
                isClearlyIrrelevant: true
            )
        case majorPhone:
            return BluetoothClassInfo(
                label: phoneLabel(minor),
                iconSystemName: "iphone",
                isGamepadLike: false,
                isPossibleMislabeledPad: false,
                isClearlyIrrelevant: true
            )
        case majorLAN:
            return irrelevant(label: "网络接入点", icon: "wifi")
        case majorImaging:
            return irrelevant(label: imagingLabel(minor), icon: "printer")
        case majorWearable:
            return irrelevant(label: wearableLabel(minor), icon: "applewatch")
        case majorToy:
            return decodeToy(minor: minor)
        case majorHealth:
            return irrelevant(label: "健康设备", icon: "heart")
        case majorMiscellaneous:
            return BluetoothClassInfo(
                label: "其他",
                iconSystemName: "dot.radiowaves.left.and.right",
                isGamepadLike: false,
                isPossibleMislabeledPad: false,
                isClearlyIrrelevant: false
            )
        case majorUnclassified:
            return BluetoothClassInfo(
                label: "未分类",
                iconSystemName: "dot.radiowaves.left.and.right",
                isGamepadLike: false,
                isPossibleMislabeledPad: false,
                isClearlyIrrelevant: false
            )
        default:
            return BluetoothClassInfo(
                label: "其他",
                iconSystemName: "dot.radiowaves.left.and.right",
                isGamepadLike: false,
                isPossibleMislabeledPad: false,
                isClearlyIrrelevant: false
            )
        }
    }

    /// Name tokens that keep a row prominent even when CoD looks unrelated.
    static func nameLooksLikeController(_ name: String) -> Bool {
        let haystack = name.lowercased()
        let keywords = [
            "controller", "gamepad", "game pad", "joystick", "手柄",
            "xbox", "dualshock", "dualsense", "joy-con", "joycon", "joy con",
            "flydigi", "8bitdo", "gamesir"
        ]
        return keywords.contains { haystack.contains($0) }
    }

    static func info(classOfDevice: UInt32, name: String) -> BluetoothClassInfo {
        var decoded = decode(classOfDevice)
        if nameLooksLikeController(name), !decoded.isGamepadLike {
            decoded = BluetoothClassInfo(
                label: decoded.label,
                iconSystemName: "gamecontroller",
                isGamepadLike: true,
                isPossibleMislabeledPad: decoded.isPossibleMislabeledPad,
                isClearlyIrrelevant: false,
                keepVisibleWhenFiltering: true
            )
        }
        return decoded
    }

    // MARK: - Peripheral

    /// Peripheral minor class: prefer joystick/gamepad when those bits are set,
    /// otherwise keyboard / digitizer / pointing. Flydigi Dinput is
    /// pointing (0x20) + digitizer (0x05) = minor 0x25, which maps to 触控板.
    private static func decodePeripheral(minor: UInt32) -> BluetoothClassInfo {
        let peripheral1 = minor & 0x30
        let peripheral2 = minor & 0x0F

        if peripheral2 == peripheralGamepad {
            return gamepad(label: "手柄")
        }
        if peripheral2 == peripheralJoystick {
            return gamepad(label: "摇杆")
        }
        if peripheral1 == peripheralKeyboard {
            return irrelevant(label: "键盘", icon: "keyboard")
        }
        if peripheral1 == peripheralCombo {
            return BluetoothClassInfo(
                label: "键盘/指针",
                iconSystemName: "keyboard",
                isGamepadLike: false,
                isPossibleMislabeledPad: true,
                isClearlyIrrelevant: false
            )
        }
        if peripheral2 == peripheralDigitizer {
            return BluetoothClassInfo(
                label: "触控板",
                iconSystemName: "trackpad",
                isGamepadLike: false,
                isPossibleMislabeledPad: true,
                isClearlyIrrelevant: false
            )
        }
        if peripheral1 == peripheralPointing {
            return BluetoothClassInfo(
                label: "鼠标",
                iconSystemName: "magicmouse",
                isGamepadLike: false,
                isPossibleMislabeledPad: false,
                isClearlyIrrelevant: true,
                keepVisibleWhenFiltering: true
            )
        }
        if peripheral2 == peripheralRemote {
            return BluetoothClassInfo(
                label: "遥控器",
                iconSystemName: "av.remote",
                isGamepadLike: false,
                isPossibleMislabeledPad: false,
                isClearlyIrrelevant: true
            )
        }
        if peripheral2 == peripheralSensing {
            return irrelevant(label: "传感器", icon: "sensor")
        }
        if peripheral2 == peripheralCardReader {
            return irrelevant(label: "读卡器", icon: "creditcard")
        }
        if peripheral2 == peripheralDigitalPen {
            return BluetoothClassInfo(
                label: "触控笔",
                iconSystemName: "pencil.tip",
                isGamepadLike: false,
                isPossibleMislabeledPad: true,
                isClearlyIrrelevant: false
            )
        }
        if peripheral2 == peripheralScanner {
            return irrelevant(label: "扫描器", icon: "barcode.viewfinder")
        }
        if peripheral2 == peripheralGestural {
            return BluetoothClassInfo(
                label: "手势设备",
                iconSystemName: "hand.raised",
                isGamepadLike: false,
                isPossibleMislabeledPad: true,
                isClearlyIrrelevant: false
            )
        }
        return BluetoothClassInfo(
            label: "外设",
            iconSystemName: "gamecontroller",
            isGamepadLike: false,
            isPossibleMislabeledPad: true,
            isClearlyIrrelevant: false
        )
    }

    private static func decodeAudio(minor: UInt32) -> BluetoothClassInfo {
        switch minor {
        case 0x01:
            return irrelevant(label: "耳机", icon: "headphones")
        case 0x02:
            return irrelevant(label: "免提", icon: "headphones")
        case 0x04:
            return irrelevant(label: "麦克风", icon: "mic")
        case 0x05:
            return irrelevant(label: "音箱", icon: "hifispeaker")
        case 0x06:
            return irrelevant(label: "头戴式耳机", icon: "headphones")
        case 0x07:
            return irrelevant(label: "便携音频", icon: "hifispeaker")
        case 0x08:
            return irrelevant(label: "车载音频", icon: "car")
        case 0x12:
            return gamepad(label: "游戏音频")
        default:
            return irrelevant(label: "音频设备", icon: "headphones")
        }
    }

    private static func decodeToy(minor: UInt32) -> BluetoothClassInfo {
        switch minor {
        case 0x04:
            return gamepad(label: "玩具手柄")
        case 0x05:
            return gamepad(label: "玩具")
        case 0x01:
            return irrelevant(label: "机器人", icon: "cpu")
        case 0x02:
            return irrelevant(label: "玩具车", icon: "car")
        default:
            return BluetoothClassInfo(
                label: "玩具",
                iconSystemName: "gamecontroller",
                isGamepadLike: false,
                isPossibleMislabeledPad: true,
                isClearlyIrrelevant: false
            )
        }
    }

    private static func computerLabel(_ minor: UInt32) -> String {
        switch minor {
        case 0x01: return "台式机"
        case 0x02: return "服务器"
        case 0x03: return "笔记本电脑"
        case 0x04, 0x05: return "掌上电脑"
        case 0x06: return "可穿戴电脑"
        default: return "电脑"
        }
    }

    private static func phoneLabel(_ minor: UInt32) -> String {
        switch minor {
        case 0x01: return "手机"
        case 0x02: return "无绳电话"
        case 0x03: return "智能手机"
        case 0x04: return "调制解调器"
        default: return "电话"
        }
    }

    private static func imagingLabel(_ minor: UInt32) -> String {
        if minor & 0x20 != 0 { return "打印机" }
        if minor & 0x10 != 0 { return "扫描仪" }
        if minor & 0x08 != 0 { return "相机" }
        if minor & 0x04 != 0 { return "显示器" }
        return "成像设备"
    }

    private static func wearableLabel(_ minor: UInt32) -> String {
        switch minor {
        case 0x01: return "手表"
        case 0x02: return "寻呼机"
        case 0x05: return "眼镜"
        default: return "可穿戴设备"
        }
    }

    private static func gamepad(label: String) -> BluetoothClassInfo {
        BluetoothClassInfo(
            label: label,
            iconSystemName: "gamecontroller",
            isGamepadLike: true,
            isPossibleMislabeledPad: false,
            isClearlyIrrelevant: false
        )
    }

    private static func irrelevant(label: String, icon: String) -> BluetoothClassInfo {
        BluetoothClassInfo(
            label: label,
            iconSystemName: icon,
            isGamepadLike: false,
            isPossibleMislabeledPad: false,
            isClearlyIrrelevant: true
        )
    }
}
