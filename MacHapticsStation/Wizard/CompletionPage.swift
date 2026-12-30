import SwiftUI

struct CompletionPage: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(Color.green)
                .accessibilityHidden(true)

            Text("所有准备已完成")
                .font(.largeTitle.bold())

            if !model.cleanupOffer.isEmpty {
                cleanupSection
            } else if let freed = model.cleanupFreedBytes {
                Text("已删除安装包，释放 \(megabytes(freed))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Button {
                model.finishSetup()
            } label: {
                Text("开始使用")
                    .frame(width: 120)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cleanupSection: some View {
        let engines = Set(model.cleanupOffer.map(\.engine))
        let names = EngineChoice.allCases.filter(engines.contains).map(engineName).joined(separator: " / ")
        let size = megabytes(model.cleanupOffer.reduce(0) { $0 + $1.sizeBytes })

        return VStack(spacing: 10) {
            Text("以下引擎未安装：\(names)（安装包共 \(size)）。是否删除安装包以释放空间？")
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let error = model.cleanupError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button("删除", role: .destructive) { model.performCleanup() }
                    .foregroundStyle(.red)
                Button("保留") { model.keepPayloads() }
            }
        }
        .padding(14)
        .frame(width: RowMetrics.listWidth)
        .background {
            RoundedRectangle(cornerRadius: RowMetrics.cornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        }
    }

    private func engineName(_ choice: EngineChoice) -> String {
        switch choice {
        case .adaptive: return "强化引擎"
        case .xhaptics: return "飞智 X-Haptics 引擎"
        }
    }

    /// Decimal megabytes, as Finder counts them.
    private func megabytes(_ bytes: Int64) -> String {
        let value = Double(bytes) / 1_000_000
        if value < 0.1 { return "不足 0.1 MB" }
        return String(format: value < 10 ? "%.1f MB" : "%.0f MB", value)
    }
}
