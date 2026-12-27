import SwiftUI

struct EngineSelectionPage: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 6) {
                Text("安装振动引擎")
                    .font(.largeTitle.bold())
                if let controller = model.selectedController {
                    Text("为“\(controller.name)”选择引擎，可多选")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: RowMetrics.spacing) {
                ForEach(EngineChoice.allCases) { choice in
                    card(choice)
                }
            }
            .frame(width: RowMetrics.listWidth)

            Spacer()

            Button {
                model.beginInstall()
            } label: {
                Text("安装")
                    .frame(width: 120)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(model.selectedEngines.isEmpty)
        }
        .padding(.top, 56)
        .padding(.bottom, 32)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .topLeading) {
            WizardBackButton { model.back() }
        }
    }

    private func card(_ choice: EngineChoice) -> some View {
        let selected = model.selectedEngines.contains(choice)

        return Button {
            model.toggleEngine(choice)
        } label: {
            StationRow(leading: .checkbox(isOn: selected), title: choice.title, subtitle: choice.subtitle)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
