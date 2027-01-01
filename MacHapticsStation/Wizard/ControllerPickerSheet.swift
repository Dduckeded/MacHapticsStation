import SwiftUI

private final class PickerSelection: ObservableObject {
    @Published var ids: Set<String> = []
}

/// Modal multi-select list of detected controllers, plus paired Bluetooth
/// devices the user can connect so they enumerate into the detected list.
struct ControllerPickerSheet: View {
    @ObservedObject var model: WizardModel
    @ObservedObject var bluetooth: BluetoothPanelModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var selection = PickerSelection()

    /// Selected controllers that are still connected, in detection order.
    private var chosen: [DetectedController] {
        model.detectedControllers.filter { selection.ids.contains($0.id) && !model.isAdded($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("选择手柄")
                .font(.title2.bold())
                .padding(.top, 16)
                // The list's own inset makes up the rest of the 16pt gap below the title.
                .padding(.bottom, 16 - RowMetrics.listInset)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    detectedGroup
                    bluetoothGroup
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
                    model.addControllers(chosen)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(width: 480, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { bluetooth.refresh() }
    }

    private var detectedGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已检测到的手柄")
                .font(.headline)
                .padding(.horizontal, 4)

            if model.detectedControllers.isEmpty {
                searching
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(model.detectedControllers) { controller in
                        row(controller)
                    }
                }
            }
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

    private func row(_ controller: DetectedController) -> some View {
        let added = model.isAdded(controller)
        let selected = !added && selection.ids.contains(controller.id)

        return Button {
            if selected {
                selection.ids.remove(controller.id)
            } else {
                selection.ids.insert(controller.id)
            }
        } label: {
            StationRow(leading: .symbol(controller.iconSystemName, highlighted: selected), title: controller.name) {
                if added {
                    Text("已添加")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(added)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var bluetoothGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("蓝牙设备")
                    .font(.headline)
                Spacer(minLength: 8)
                Toggle("隐藏耳机和键盘", isOn: $bluetooth.hideIrrelevantDevices)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help("仍会列出被系统标成触控板或鼠标的设备，以免漏掉被认错的手柄")
            }
            .padding(.horizontal, 4)

            if !bluetooth.bluetoothPoweredOn {
                bluetoothEmpty("蓝牙未开启")
            } else if bluetooth.devices.isEmpty {
                bluetoothEmpty("没有已配对的蓝牙设备")
            } else if bluetooth.visibleDevices.isEmpty {
                bluetoothEmpty("没有手柄相关的已配对设备")
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(bluetooth.visibleDevices) { device in
                        bluetoothRow(device)
                    }
                }
            }
        }
    }

    private func bluetoothEmpty(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }

    private func bluetoothRow(_ device: BluetoothPairedDevice) -> some View {
        let activity = bluetooth.activity(for: device.address)
        let error = bluetooth.error(for: device.address)
        let busy = activity != .idle
        let subtitle: String? = {
            if let error { return error }
            if activity == .connecting { return "正在连接…" }
            if activity == .disconnecting { return "正在断开…" }
            return nil
        }()

        return StationRow(
            leading: .symbol(device.classInfo.iconSystemName, highlighted: device.isConnected),
            title: device.name,
            subtitle: subtitle
        ) {
            Badge(
                text: device.isConnected ? "已连接" : "未连接",
                color: device.isConnected ? .green : .secondary
            )
            Badge(text: device.classInfo.label)
            if busy {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 52)
            } else if device.isConnected {
                Button("断开") {
                    bluetooth.disconnect(address: device.address)
                }
                .controlSize(.small)
            } else {
                Button("连接") {
                    bluetooth.connect(address: device.address)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        }
        .opacity(device.isClearlyIrrelevant ? 0.55 : 1)
        .disabled(busy)
    }
}
