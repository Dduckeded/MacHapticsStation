import SwiftUI

/// Shared layout metrics so every list in the wizard looks the same.
enum RowMetrics {
    static let minHeight: CGFloat = 48
    static let cornerRadius: CGFloat = 10
    static let spacing: CGFloat = 8
    static let iconDiameter: CGFloat = 32
    static let listWidth: CGFloat = 460
    /// Padding inside a row list's `ScrollView`. The scroll view clips its content, and a
    /// row's focus ring is drawn outside the row, so rows must not touch the edges.
    static let listInset: CGFloat = 12
}

/// Content of the circular container on the left of a row.
enum RowLeading {
    /// An SF Symbol; `highlighted` fills the circle with the accent color.
    case symbol(String, highlighted: Bool = false)
    /// A circular checkbox used by the option cards.
    case checkbox(isOn: Bool)
}

// `@State` is a macro in the macOS 27 SDK and its plugin ships only with Xcode,
// so view-local state uses `@StateObject` to stay buildable with Command Line Tools.
private final class HoverState: ObservableObject {
    @Published var isHovering = false
}

/// The one row component: circular icon, title (+ optional secondary text), optional trailing accessory.
struct StationRow<Accessory: View>: View {
    let leading: RowLeading
    let title: String
    var subtitle: String?
    @ViewBuilder var accessory: () -> Accessory

    @StateObject private var hover = HoverState()
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 12) {
            leadingCircle

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            accessory()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: RowMetrics.minHeight)
        .background {
            // `controlBackgroundColor` matches the window in dark mode, so tint with `primary` instead.
            RoundedRectangle(cornerRadius: RowMetrics.cornerRadius, style: .continuous)
                .fill(Color.primary.opacity(hover.isHovering && isEnabled ? 0.1 : 0.05))
        }
        .contentShape(RoundedRectangle(cornerRadius: RowMetrics.cornerRadius, style: .continuous))
        .opacity(isEnabled ? 1 : 0.5)
        .onHover { hover.isHovering = $0 }
    }

    @ViewBuilder
    private var leadingCircle: some View {
        switch leading {
        case let .symbol(name, highlighted):
            circle(filled: highlighted) {
                Image(systemName: name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(highlighted ? Color.white : Color.primary)
            }
        case let .checkbox(isOn):
            circle(filled: isOn) {
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color.white)
                } else {
                    Circle()
                        .strokeBorder(Color.secondary, lineWidth: 1.5)
                        .frame(width: 16, height: 16)
                }
            }
        }
    }

    private func circle<Content: View>(filled: Bool, @ViewBuilder content: () -> Content) -> some View {
        ZStack {
            Circle().fill(filled ? Color.accentColor : Color.primary.opacity(0.1))
            content()
        }
        .frame(width: RowMetrics.iconDiameter, height: RowMetrics.iconDiameter)
        .accessibilityHidden(true)
    }
}

extension StationRow where Accessory == EmptyView {
    init(leading: RowLeading, title: String, subtitle: String? = nil) {
        self.init(leading: leading, title: title, subtitle: subtitle) { EmptyView() }
    }
}

extension SavedController {
    var isFlydigi: Bool {
        vendorID.map { DetectedController.flydigiVendorIDs.contains($0) } ?? false
    }

    /// Mirrors `DetectedController.iconSystemName` for persisted controllers.
    var iconSystemName: String { isFlydigi ? "gamecontroller.fill" : "gamecontroller" }
}
