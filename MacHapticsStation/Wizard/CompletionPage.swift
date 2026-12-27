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
}
