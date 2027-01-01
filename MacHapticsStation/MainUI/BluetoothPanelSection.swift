import SwiftUI

/// Paired-device list on the 选择手柄 page: name, connection badge, CoD type
/// badge, and a Connect / Disconnect button.
struct BluetoothPanelSection: View {
    @ObservedObject var model: BluetoothPanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if !model.bluetoothPoweredOn {
                Text("蓝牙未开启")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            } else if model.devices.isEmpty {
                Text("没有已配对的蓝牙设备")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            } else if model.visibleDevices.isEmpty {
                Text("没有手柄相关的已配对设备")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            } else {
                deviceList
            }
        }
        .frame(width: RowMetrics.listWidth)
        .frame(maxWidth: .infinity)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("蓝牙设备")
                .font(.headline)
            Spacer(minLength: 8)
            Toggle("隐藏耳机和键盘", isOn: $model.hideIrrelevantDevices)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("仍会列出被系统标成触控板或鼠标的设备，以免漏掉被认错的手柄")
        }
        .padding(.horizontal, 4)
    }

    private var deviceList: some View {
        LazyVStack(spacing: RowMetrics.spacing) {
            ForEach(model.visibleDevices) { device in
                row(device)
            }
        }
    }

    private func row(_ device: BluetoothPairedDevice) -> some View {
        let activity = model.activity(for: device.address)
        let error = model.error(for: device.address)
        let busy = activity != .idle
        let subtitle: String = {
            if let error { return error }
            if activity == .connecting { return "正在连接…" }
            if activity == .disconnecting { return "正在断开…" }
            return device.isConnected ? "已连接" : "未连接"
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
                    model.disconnect(address: device.address)
                }
                .controlSize(.small)
            } else {
                Button("连接") {
                    model.connect(address: device.address)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        }
        .opacity(device.isClearlyIrrelevant ? 0.55 : 1)
        .disabled(busy)
    }
}
