import SwiftUI

/// Sliding container for the four setup pages.
struct WizardView: View {
    static let size = CGSize(width: 720, height: 560)

    @ObservedObject var model: WizardModel

    var body: some View {
        ZStack {
            currentPage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(model.page)
                .transition(slide)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipped()
        .onAppear { model.startDetection() }
        .sheet(isPresented: $model.showPicker) {
            ControllerPickerSheet(model: model)
        }
    }

    @ViewBuilder
    private var currentPage: some View {
        switch model.page {
        case .welcome: WelcomePage(model: model)
        case .engine: EngineSelectionPage(model: model)
        case .install: InstallProgressPage(model: model)
        case .completion: CompletionPage(model: model)
        }
    }

    private var slide: AnyTransition {
        .asymmetric(
            insertion: .move(edge: model.isMovingForward ? .trailing : .leading),
            removal: .move(edge: model.isMovingForward ? .leading : .trailing)
        )
    }
}

/// Top-left chevron used to return to the previous page.
struct WizardBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("[", modifiers: .command)
        .help("返回")
        .accessibilityLabel("返回")
        .padding(16)
    }
}
