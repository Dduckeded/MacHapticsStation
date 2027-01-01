import SwiftUI

private final class PickerSelection: ObservableObject {
    @Published var ids: Set<String> = []
}

/// Modal multi-select list of detected controllers.
struct ControllerPickerSheet: View {
    @ObservedObject var model: WizardModel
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

            if model.detectedControllers.isEmpty {
                searching
            } else {
                list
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
        .frame(width: 420, height: 400)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var searching: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("正在搜索手柄…")
                .font(.headline)
            Text("请通过蓝牙或 USB 连接手柄")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: RowMetrics.spacing) {
                ForEach(model.detectedControllers) { controller in
                    row(controller)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, RowMetrics.listInset)
        }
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
}
