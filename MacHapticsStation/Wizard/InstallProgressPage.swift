import SwiftUI

struct InstallProgressPage: View {
    @ObservedObject var model: WizardModel

    private var failureMessage: String? {
        if case let .failed(message) = model.installPhase { return message }
        return nil
    }

    private var statusText: String {
        switch model.installPhase {
        case .idle: return "等待安装…"
        case let .running(_, statusText): return statusText
        case .done: return "安装完成"
        case let .failed(message): return message
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(failureMessage == nil ? "正在安装" : "安装失败")
                .font(.title.bold())

            ProgressView(value: model.installProgress)
                .progressViewStyle(.linear)
                .tint(failureMessage == nil ? Color.accentColor : Color.red)

            Text("\(Int((model.installProgress * 100).rounded()))%")
                .font(.title3.monospacedDigit())

            Text(statusText)
                .foregroundStyle(failureMessage == nil ? Color.secondary : Color.red)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .textSelection(.enabled)

            if failureMessage != nil {
                Button {
                    model.beginInstall()
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                        .padding(.horizontal, 12)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: RowMetrics.listWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            if failureMessage != nil {
                WizardBackButton { model.back() }
            }
        }
    }
}
