import SwiftUI

/// Decides what the window shows: the first-run wizard, or the main interface once setup is done.
@MainActor
final class RootModel: ObservableObject {
    @Published private(set) var showsMain: Bool

    /// Nil when setup was already completed at launch.
    let wizard: WizardModel?

    private let makeMainWindow: () -> AnyView
    /// Built once, on first use, so the models behind it live as long as the app.
    private(set) lazy var mainWindow: AnyView = makeMainWindow()

    init(wizard: WizardModel?, makeMainWindow: @escaping () -> AnyView) {
        self.wizard = wizard
        self.makeMainWindow = makeMainWindow
        showsMain = wizard == nil
        wizard?.onFinish = { [weak self] in self?.showMain() }
    }

    private func showMain() {
        guard !showsMain else { return }
        withAnimation(WizardModel.slideAnimation) { showsMain = true }
    }
}

struct RootView: View {
    @ObservedObject var model: RootModel

    var body: some View {
        ZStack {
            if let wizard = model.wizard, !model.showsMain {
                WizardView(model: wizard)
                    .transition(.move(edge: .leading))
            } else {
                model.mainWindow
                    .transition(.move(edge: .trailing))
            }
        }
        .frame(width: WizardView.size.width, height: WizardView.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipped()
    }
}
