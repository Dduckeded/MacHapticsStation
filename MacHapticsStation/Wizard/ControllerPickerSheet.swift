import SwiftUI

private final class PickerSelection: ObservableObject {
    @Published var ids: Set<String> = []
}

/// Modal multi-select list of controllers. Live HID/GameController detections
/// and paired Bluetooth pads that are not yet enumerated share one checkbox list.
struct ControllerPickerSheet: View {
    @ObservedObject var model: WizardModel
    @ObservedObject var bluetooth: BluetoothPanelModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var selection = PickerSelection()

    /// Selected live detections that are not already saved, in detection order.
    private var chosenDetected: [DetectedController] {
        model.detectedControllers.filter {
            selection.ids.contains($0.id)
                && !model.isAdded($0, bluetoothAddress: bluetooth.addressMatching($0))
        }
    }

    /// Selected Bluetooth-only rows (not yet represented by a live detection).
    private var chosenBluetooth: [BluetoothPairedDevice] {
        unpairedBluetoothControllers.filter {
            selection.ids.contains(bluetoothRowID($0)) && !model.isAdded(bluetoothAddress: $0.address)
        }
    }

    private var unpairedBluetoothControllers: [BluetoothPairedDevice] {
        bluetooth.controllerLikeDevices.filter { !bluetooth.isRepresented($0, by: model.detectedControllers) }
    }

    private var canSave: Bool {
        !chosenDetected.isEmpty || !chosenBluetooth.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("选择手柄")
                .font(.title2.bold())
                .padding(.top, 16)
                // The list's own inset makes up the rest of the 16pt gap below the title.
                .padding(.bottom, 16 - RowMetrics.listInset)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if model.detectedControllers.isEmpty && unpairedBluetoothControllers.isEmpty {
                        searching
                    } else {
                        LazyVStack(spacing: 6) {
                            ForEach(model.detectedControllers) { controller in
                                detectedRow(controller)
                            }
                            ForEach(unpairedBluetoothControllers) { device in
                                bluetoothRow(device)
                            }
                        }
                    }
                    if !bluetooth.bluetoothPoweredOn {
                        Text("蓝牙未开启")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, RowMetrics.listInset)
            }

            Divider()

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("确定") {
                    saveSelection()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(width: 480, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            bluetooth.refresh()
            model.attachBluetoothAddresses(from: bluetooth.controllerLikeDevices)
        }
        .onChange(of: model.detectedControllers) { _, _ in
            promoteBluetoothSelections()
        }
        .onChange(of: bluetooth.devices) { _, _ in
            promoteBluetoothSelections()
            model.attachBluetoothAddresses(from: bluetooth.controllerLikeDevices)
        }
    }

    private var searching: some View {
        VStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("正在搜索手柄…")
                .font(.subheadline.weight(.semibold))
            Text("请通过蓝牙或 USB 连接手柄")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    private func detectedRow(_ controller: DetectedController) -> some View {
        let added = model.isAdded(controller, bluetoothAddress: bluetooth.addressMatching(controller))
        let selected = !added && selection.ids.contains(controller.id)

        return Button {
            toggle(controller.id)
        } label: {
            StationRow(leading: .symbol(controller.iconSystemName, highlighted: selected), title: controller.name) {
                if added {
                    Text("已添加")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    checkbox(selected)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(added)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Checking a disconnected pad starts a background connect. The existing
    /// tap-to-toggle checkbox stays the only gesture; 确定 still saves.
    private func bluetoothRow(_ device: BluetoothPairedDevice) -> some View {
        let added = model.isAdded(bluetoothAddress: device.address)
        let rowID = bluetoothRowID(device)
        let selected = !added && selection.ids.contains(rowID)
        let activity = bluetooth.activity(for: device.address)
        let error = bluetooth.error(for: device.address)
        let connecting = activity == .connecting
        let subtitle: String? = {
            if let error { return error }
            if connecting { return "正在连接…" }
            if device.isConnected { return "已连接" }
            return "未连接"
        }()

        return Button {
            let willSelect = !selected
            toggle(rowID)
            if willSelect && !device.isConnected {
                bluetooth.connect(address: device.address)
            }
        } label: {
            StationRow(
                leading: .symbol(iconName(for: device), highlighted: selected),
                title: device.name,
                subtitle: subtitle
            ) {
                if added {
                    Text("已添加")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    if connecting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    checkbox(selected)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(added)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func checkbox(_ selected: Bool) -> some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 18))
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .accessibilityHidden(true)
    }

    private func toggle(_ id: String) {
        if selection.ids.contains(id) {
            selection.ids.remove(id)
        } else {
            selection.ids.insert(id)
        }
    }

    private func bluetoothRowID(_ device: BluetoothPairedDevice) -> String {
        "bt:\(device.address)"
    }

    private func iconName(for device: BluetoothPairedDevice) -> String {
        device.name.lowercased().contains("flydigi") ? "gamecontroller.fill" : "gamecontroller"
    }

    /// When a checked Bluetooth pad enumerates as HID, keep it selected under
    /// the live-detected id so 确定 still saves it.
    private func promoteBluetoothSelections() {
        for device in bluetooth.controllerLikeDevices {
            let rowID = bluetoothRowID(device)
            guard selection.ids.contains(rowID) else { continue }
            guard let detected = model.detectedControllers.first(where: {
                bluetooth.addressMatching($0) == device.address
            }) else { continue }
            selection.ids.remove(rowID)
            if !model.isAdded(detected) {
                selection.ids.insert(detected.id)
            }
        }
    }

    private func saveSelection() {
        var addresses: [String: String] = [:]
        for controller in chosenDetected {
            if let address = bluetooth.addressMatching(controller) {
                addresses[controller.id] = address
            } else if controller.transport == .bluetooth,
                      let serialAddress = BluetoothReconnectStore.address(fromSerial: controller.serialNumber) {
                addresses[controller.id] = serialAddress
            }
        }
        model.addControllers(chosenDetected, bluetoothAddresses: addresses)
        model.addBluetoothControllers(chosenBluetooth)
    }
}
