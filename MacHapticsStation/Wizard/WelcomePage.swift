import SwiftUI

struct WelcomePage: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(spacing: 32) {
            VStack(spacing: 6) {
                Text("欢迎使用")
                    .font(.largeTitle.bold())
                Text("配置你的 Mac Haptics Station")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            Button {
                model.showEngineSelection()
            } label: {
                Text("安装引擎")
                    .frame(width: 120)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
