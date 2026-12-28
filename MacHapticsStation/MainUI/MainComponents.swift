import SwiftUI

enum MainMetrics {
    static let contentWidth: CGFloat = 600
}

private final class TileHoverState: ObservableObject {
    @Published var isHovering = false
}

/// One large square-ish button of the main grid.
struct SectionTile: View {
    let section: MainSection
    let action: () -> Void

    @StateObject private var hover = TileHoverState()

    var body: some View {
        Button(action: action) {
            VStack(spacing: 14) {
                Image(systemName: section.iconSystemName)
                    .font(.system(size: 34, weight: .medium))
                    .frame(width: 72, height: 72)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .accessibilityHidden(true)

                Text(section.title)
                    .font(.title3.weight(.semibold))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.primary.opacity(hover.isHovering ? 0.1 : 0.05))
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovering = $0 }
    }
}

/// Title bar with a back chevron above a section's content.
struct DetailPage<Content: View>: View {
    let section: MainSection
    let onBack: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Text(section.title)
                .font(.title2.bold())
                .frame(maxWidth: .infinity)
                .frame(height: 62)

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .topLeading) {
            WizardBackButton(action: onBack)
        }
    }
}

/// Vertically scrolling column of cards, shared by the settings and launch pages.
struct PageScroll<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content()
            }
            .frame(maxWidth: MainMetrics.contentWidth)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
    }
}

/// A titled group of settings.
struct SettingsCard<Content: View>: View {
    var title: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.headline)
                    .padding(.horizontal, 4)
            }

            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: RowMetrics.cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            }
        }
    }
}

/// Label on the left, control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 8)
            control()
        }
        .frame(minHeight: 24)
        .contentShape(Rectangle())
    }
}

/// A `SettingRow` holding a switch.
struct SwitchRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(title: title) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

/// Small rounded status label.
struct Badge: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
            .fixedSize()
    }
}
