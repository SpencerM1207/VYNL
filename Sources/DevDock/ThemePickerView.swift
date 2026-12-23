import SwiftUI

/// Settings > Theme: the minimal palettes (today's chip grid) and the tuner themes as preview
/// cards. A click applies a theme live; nothing here opens a popover.
struct ThemePickerView: View {
    @ObservedObject var appearance: AppearanceSettings
    @Environment(\.theme) private var theme

    private static let cardColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 2)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            minimalGroup
            tunerGroup
        }
    }

    private var minimalGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Minimal")
                .font(theme.font(10, .medium))
                .foregroundStyle(theme.textSecondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(ThemePreset.all) { preset in
                    let selected = appearance.themeID == .minimal
                        && HexColor.normalize(appearance.accentHex) == preset.accent
                        && HexColor.normalize(appearance.backgroundHex) == preset.background
                    Button {
                        appearance.apply(preset)
                    } label: {
                        HStack(spacing: 6) {
                            HStack(spacing: 0) {
                                swatch(preset.background)
                                swatch(preset.accent)
                                swatch(preset.text)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                            Text(preset.name)
                                .font(theme.font(10, .medium))
                                .lineLimit(1)
                                .foregroundStyle(selected ? theme.accent : theme.textPrimary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? theme.accent.opacity(0.12) : theme.surface(0.05))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var tunerGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tuner")
                .font(theme.font(10, .medium))
                .foregroundStyle(theme.textSecondary)
            LazyVGrid(columns: Self.cardColumns, spacing: 8) {
                ForEach(ThemeCatalog.all) { definition in
                    ThemeCard(definition: definition, selected: appearance.themeID == definition.id) {
                        appearance.apply(definition)
                    }
                }
            }
        }
    }

    private func swatch(_ hex: String) -> some View {
        Rectangle()
            .fill(HexColor.color(hex) ?? .clear)
            .frame(width: 8, height: 14)
    }
}

/// One tuner theme, drawn in its own colors: its background, record, name and a frozen
/// spectrum. Static: nothing here animates.
private struct ThemeCard: View {
    let definition: ThemeDefinition
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ThemeCardFace(definition: definition, selected: selected, hovering: hovering)
                .environment(\.theme, definition.previewTheme())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.15)) { hovering = inside }
        }
        .help(definition.blurb)
        .accessibilityLabel("Theme: \(definition.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ThemeCardFace: View {
    @Environment(\.theme) private var theme
    let definition: ThemeDefinition
    let selected: Bool
    let hovering: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 10) {
            RecordView(artwork: nil, artworkKey: -1, isSpinning: false, look: theme.recordLook)
                .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 6) {
                Text(definition.name)
                    .font(theme.display(12, .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                Canvas { context, size in
                    SpectrumRenderer.draw(&context, size: size, frame: SpectrumRenderer.preview, theme: theme, motion: false)
                }
                .frame(width: 70, height: 22)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 78)
        .background(
            ThemedBackground(clear: false, opacity: 0.9, decorationScale: 0.6, blur: false)
        )
        .overlay(shape.fill(theme.surface(hovering ? 0.04 : 0)).allowsHitTesting(false))
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(selected ? theme.accent : theme.surface(0.08), lineWidth: selected ? 1.5 : 1)
        )
        .overlay(alignment: .topTrailing) {
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .font(theme.font(12, .semibold))
                    .foregroundStyle(theme.accent)
                    .padding(6)
            }
        }
        .contentShape(shape)
    }
}
