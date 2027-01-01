import SwiftUI

private final class AddControllerPageState: ObservableObject {
    @Published var isPickerPresented = false
}

/// The user's saved controllers, with the picker sheet for adding more.
/// Detection is started and stopped by `MainWindowView`.
struct AddControllerPage: View {
    @ObservedObject var model: WizardModel
    @ObservedObject var bluetooth: BluetoothPanelModel
    @StateObject private var state = AddControllerPageState()

    var body: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 16) {
                    if model.savedControllers.isEmpty {
                        empty
                    } else {
                        savedList
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, RowMetrics.listInset)
            }

            Button {
                state.isPickerPresented = true
            } label: {
                Text("添加手柄")
                    .frame(width: 120)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.bottom, 24)
        }
        .sheet(isPresented: $state.isPickerPresented) {
            ControllerPickerSheet(model: model, bluetooth: bluetooth)
        }
        .onAppear {
            bluetooth.noteControllerPageAppeared()
            model.attachBluetoothAddresses(from: bluetooth.controllerLikeDevices)
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "gamecontroller")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("还没有选择手柄")
                .font(.headline)
            Text("请通过蓝牙或 USB 连接手柄，然后点击“添加手柄”")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private var savedList: some View {
        LazyVStack(spacing: RowMetrics.spacing) {
            ForEach(model.savedControllers) { controller in
                row(controller)
            }
        }
        .frame(width: RowMetrics.listWidth)
        .frame(maxWidth: .infinity)
    }

    private func row(_ controller: SavedController) -> some View {
        let connected = model.detectedController(matching: controller) {
            bluetooth.addressMatching($0)
        }

        return StationRow(
            leading: .symbol(controller.iconSystemName, highlighted: connected != nil),
            title: controller.name,
            subtitle: connected == nil ? "未连接" : "已连接"
        ) {
            if let label = connected.flatMap({ transportLabel($0.transport) }) {
                Badge(text: label)
            }
            Button {
                model.removeController(id: controller.id)
            } label: {
                Image(systemName: "trash")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("移除手柄")
            .accessibilityLabel("移除 \(controller.name)")
        }
        .contextMenu {
            Button("移除手柄", role: .destructive) {
                model.removeController(id: controller.id)
            }
        }
    }

    private func transportLabel(_ transport: ControllerTransport) -> String? {
        switch transport {
        case .usb: return "USB / 2.4G"
        case .bluetooth: return "蓝牙"
        case .unknown: return nil
        }
    }
}
