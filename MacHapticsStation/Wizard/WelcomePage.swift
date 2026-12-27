import SwiftUI

struct WelcomePage: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 6) {
                Text("欢迎使用")
                    .font(.largeTitle.bold())
                Text("配置你的 Mac Haptics Station")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            Button {
                model.showPicker = true
            } label: {
                Label("添加手柄", systemImage: "plus")
                    .padding(.horizontal, 12)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if model.savedControllers.isEmpty {
                emptyState
            } else {
                controllerList
            }
        }
        .padding(.top, 40)
        .padding(.bottom, 20)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "gamecontroller")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text("还没有添加手柄")
                .font(.headline)
            Text("连接手柄后，点击上方的“添加手柄”开始配置")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controllerList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("已添加的手柄")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12 + RowMetrics.listInset)

            ScrollView {
                LazyVStack(spacing: RowMetrics.spacing) {
                    ForEach(model.savedControllers) { controller in
                        Button {
                            model.selectController(controller.id)
                        } label: {
                            StationRow(leading: .symbol(controller.iconSystemName), title: controller.name) {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("展开")
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(RowMetrics.listInset)
            }
        }
        // Widened by the inset so the rows themselves stay `listWidth` wide.
        .frame(width: RowMetrics.listWidth + 2 * RowMetrics.listInset)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
