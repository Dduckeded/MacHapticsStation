import SwiftUI

private final class MainNavigation: ObservableObject {
    /// Nil shows the 2x2 grid.
    @Published var section: MainSection?
}

/// The post-setup window: a 2x2 grid whose tiles slide to their detail pages.
struct MainWindowView<
    XHaptics: XHapticsSettingsModel, Launcher: GameLaunching, Analyzer: ProfileAnalyzing
>: View {
    /// Saved and detected controllers (the model `ControllerPickerSheet` works with).
    let controllers: WizardModel
    /// Paired Bluetooth devices for the 添加手柄 sheet, including wake reconnect.
    let bluetooth: BluetoothPanelModel
    let xhaptics: XHaptics
    let enhanced: EnhancedSettingsModel
    let launcher: Launcher
    /// Runs the enhanced engine's offline analysis; nil leaves the button disabled.
    var analyzer: Analyzer?

    @StateObject private var navigation = MainNavigation()

    var body: some View {
        ZStack {
            // The grid always lives on the left and detail pages on the right,
            // so each needs only one edge for both directions.
            if let section = navigation.section {
                DetailPage(section: section, onBack: close) {
                    page(for: section)
                }
                .id(section)
                .transition(.move(edge: .trailing))
            } else {
                grid
                    .transition(.move(edge: .leading))
            }
        }
        .frame(width: WizardView.size.width, height: WizardView.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipped()
        .onAppear { bluetooth.start() }
        .onDisappear { controllers.stopDetection() }
    }

    private var grid: some View {
        VStack(spacing: 24) {
            Text("Mac Haptics Station")
                .font(.largeTitle.bold())

            Grid(horizontalSpacing: 16, verticalSpacing: 16) {
                GridRow {
                    tile(.addController)
                    tile(.flydigiSettings)
                }
                GridRow {
                    tile(.enhancedSettings)
                    tile(.launchGame)
                }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func tile(_ section: MainSection) -> some View {
        SectionTile(section: section) { open(section) }
    }

    @ViewBuilder
    private func page(for section: MainSection) -> some View {
        switch section {
        case .addController: AddControllerPage(model: controllers, bluetooth: bluetooth)
        case .flydigiSettings: FlydigiSettingsPage(model: xhaptics)
        case .enhancedSettings: EnhancedSettingsPage(model: enhanced, analyzer: analyzer)
        case .launchGame: LaunchGamePage(launcher: launcher)
        }
    }

    // Detection follows navigation rather than the page's appear/disappear, which can
    // arrive out of order when the user goes back and forth during a slide.

    private func open(_ section: MainSection) {
        guard navigation.section == nil else { return }
        if section == .addController { controllers.startDetection() }
        withAnimation(WizardModel.slideAnimation) { navigation.section = section }
    }

    private func close() {
        guard navigation.section != nil else { return }
        controllers.stopDetection()
        withAnimation(WizardModel.slideAnimation) { navigation.section = nil }
    }
}
