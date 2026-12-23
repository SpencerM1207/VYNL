import SwiftUI

/// Which kind of pill a control is: a top-bar tab, an info chip, or an EQ preset button.
enum PillRole {
    case tab, chip, preset
}

extension DevDockTheme {
    /// Labels inside tabs, chips and preset buttons: `font()` everywhere except the decal
    /// style, which uses the display face.
    func controlFont(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        style.controls == .decal ? display(size, weight) : font(size, weight)
    }
}

/// Fills, borders and text color for tabs, chips and preset buttons. In the minimal style it
/// draws exactly what each control drew before; the tuner styles are neon, chrome, gloss and
/// decal (a skewed racing-number plate).
struct ThemedPill: ViewModifier {
    @Environment(\.theme) private var theme
    let role: PillRole
    /// Selected (tabs, presets) or highlighted (chips).
    let on: Bool

    func body(content: Content) -> some View {
        switch theme.style.controls {
        case .minimal:
            minimal(content)
        case .decal:
            styled(content.italic().textCase(.uppercase), shape: SkewedCapsule())
        default:
            switch role {
            case .tab, .chip:
                styled(content, shape: Capsule())
            case .preset:
                styled(content, shape: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }

    /// Today's code for each role, unchanged.
    @ViewBuilder
    private func minimal(_ content: Content) -> some View {
        switch role {
        case .tab:
            content
                .foregroundStyle(on ? theme.accent : theme.textSecondary)
                .background(Capsule().fill(on ? theme.accent.opacity(0.12) : Color.clear))
                .contentShape(Capsule())
        case .chip:
            content
                .foregroundStyle(on ? theme.accent : theme.textSecondary)
                .background(Capsule().fill(on ? theme.accent.opacity(0.12) : theme.surface(0.06)))
                .overlay(Capsule().strokeBorder(on ? theme.accent.opacity(0.3) : theme.surface(0.08)))
                .contentShape(Capsule())
        case .preset:
            content
                .foregroundStyle(on ? theme.onAccent : theme.textSecondary)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(on ? theme.accent : theme.surface(0.05))
                )
                .contentShape(Rectangle())
        }
    }

    /// A solid accent fill for a chosen preset, a tinted one for tabs and chips.
    private var solidWhenOn: Bool { role == .preset }

    @ViewBuilder
    private func styled<S: InsettableShape, V: View>(_ content: V, shape: S) -> some View {
        switch theme.style.controls {
        case .neon:
            content
                .foregroundStyle(on ? (solidWhenOn ? theme.onAccent : theme.accent) : theme.textSecondary)
                .background(shape.fill(on ? (solidWhenOn ? theme.accent : theme.accent.opacity(0.14)) : theme.surface(0.04)))
                .overlay(shape.strokeBorder(on ? theme.accent.opacity(0.9) : theme.glow.opacity(0.25), lineWidth: 1))
                .shadow(color: on ? theme.glow.opacity(0.6) : .clear, radius: 4)
                .contentShape(shape)
        case .chrome:
            content
                .foregroundStyle(on ? theme.onAccent : theme.textSecondary)
                .background {
                    if on {
                        shape.fill(LinearGradient(colors: theme.chrome, startPoint: .top, endPoint: .bottom))
                    } else {
                        shape.fill(theme.surface(0.05))
                    }
                }
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(colors: theme.chrome, startPoint: .top, endPoint: .bottom)
                            .opacity(on ? 0.9 : 0.45),
                        lineWidth: on ? 0.5 : 1
                    )
                )
                .contentShape(shape)
        case .gloss:
            content
                .foregroundStyle(on ? (solidWhenOn ? theme.onAccent : theme.accent) : theme.textSecondary)
                .background(shape.fill(on ? (solidWhenOn ? theme.accent : theme.accent.opacity(0.18)) : theme.surface(0.06)))
                .overlay(
                    // A clear-coat highlight across the top half.
                    shape.fill(
                        LinearGradient(
                            stops: [
                                .init(color: theme.surface(on ? 0.35 : 0.10), location: 0),
                                .init(color: theme.surface(0), location: 0.55),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .allowsHitTesting(false)
                )
                .overlay(shape.strokeBorder(on ? theme.accent2.opacity(0.6) : theme.surface(0.10), lineWidth: 0.75))
                .shadow(color: on ? theme.glow.opacity(0.45) : .clear, radius: 4)
                .contentShape(shape)
        default: // decal
            content
                .foregroundStyle(on ? theme.onAccent : theme.textSecondary)
                .background(shape.fill(on ? theme.accent : theme.surface(0.06)))
                .overlay(shape.strokeBorder(on ? theme.accent2.opacity(0.5) : theme.accent.opacity(0.35), lineWidth: 1))
                .contentShape(shape)
        }
    }
}

extension View {
    func themedPill(_ role: PillRole, on: Bool) -> some View {
        modifier(ThemedPill(role: role, on: on))
    }
}

/// A parallelogram leaning 12°, like a race number decal.
struct SkewedCapsule: InsettableShape {
    var angle: Double = 12
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: inset, dy: inset)
        guard r.width > 0, r.height > 0 else { return Path() }
        let lean = min(r.height * CGFloat(tan(angle * .pi / 180)), r.width / 3)
        var path = Path()
        path.move(to: CGPoint(x: r.minX + lean, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - lean, y: r.maxY))
        path.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> SkewedCapsule {
        var copy = self
        copy.inset += amount
        return copy
    }
}

/// The player's outline: today's hairline, a neon tube, or a chrome bead.
struct ThemedBorder: View {
    @Environment(\.theme) private var theme
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        switch theme.style.border {
        case .hairline:
            shape.strokeBorder(theme.accent.opacity(0.18))
        case .neon:
            shape
                .strokeBorder(theme.accent.opacity(0.55), lineWidth: 1)
                .shadow(color: theme.glow.opacity(0.8), radius: 5)
        case .chrome:
            shape.strokeBorder(
                LinearGradient(colors: theme.chrome, startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 1.2
            )
        }
    }
}

/// The seek bar's track, fill and knob for the current theme. `capsule` in the minimal style is
/// today's bar.
struct ThemedSeekTrack: View {
    @Environment(\.theme) private var theme
    let width: CGFloat
    let fraction: Double

    static let segmentCount = 48

    var body: some View {
        switch theme.style.seekBar {
        case .capsule:
            if theme.style.controls == .chrome {
                chromeCapsule
            } else {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(theme.surface(0.1))
                        .frame(height: 4)
                    Capsule()
                        .fill(theme.accent)
                        .frame(width: max(4, width * fraction), height: 4)
                        .shadow(color: theme.accent.opacity(0.6), radius: 4)
                    Circle()
                        .fill(theme.accent)
                        .frame(width: 10, height: 10)
                        .shadow(color: theme.accent.opacity(0.8), radius: 5)
                        .offset(x: width * fraction - 5)
                }
            }
        case .gradient:
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.surface(0.1))
                    .frame(height: 4)
                Capsule()
                    .fill(LinearGradient(colors: theme.meter, startPoint: .leading, endPoint: .trailing))
                    .frame(width: width, height: 4)
                    .mask(alignment: .leading) {
                        Capsule().frame(width: max(4, width * fraction), height: 4)
                    }
                    .shadow(color: theme.glow.opacity(0.6), radius: 4)
                Circle()
                    .fill(theme.textPrimary)
                    .frame(width: 10, height: 10)
                    .shadow(color: theme.glow.opacity(0.9), radius: 5)
                    .offset(x: width * fraction - 5)
            }
        case .segmented:
            segmented
        }
    }

    /// A 3 px capsule with a polished knob.
    private var chromeCapsule: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(theme.surface(0.1))
                .frame(height: 3)
            Capsule()
                .fill(theme.accent)
                .frame(width: max(3, width * fraction), height: 3)
                .shadow(color: theme.glow.opacity(0.6), radius: 3)
            Circle()
                .fill(LinearGradient(colors: theme.chrome, startPoint: .top, endPoint: .bottom))
                .overlay(Circle().strokeBorder(theme.onAccent.opacity(0.45), lineWidth: 0.5))
                .frame(width: 11, height: 11)
                .shadow(color: theme.glow.opacity(0.5), radius: 3)
                .offset(x: width * fraction - 5.5)
        }
    }

    /// 48 dashes drawn as two paths (lit and unlit), redrawn on the seek bar's 2 Hz timeline.
    private var segmented: some View {
        let lit = theme.tint(theme.style.seekTint)
        let unlit = theme.surface(0.12)
        let glow = theme.glow
        let fraction = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        return Canvas { context, size in
            let count = Self.segmentCount
            let gap: CGFloat = 2
            let dash = max((size.width - gap * CGFloat(count - 1)) / CGFloat(count), 1)
            let height: CGFloat = 6
            let y = (size.height - height) / 2
            let litCount = Int((fraction * Double(count)).rounded(.down))
            var on = Path()
            var off = Path()
            for i in 0..<count {
                let rect = CGRect(x: CGFloat(i) * (dash + gap), y: y, width: dash, height: height)
                if i < litCount {
                    on.addRoundedRect(in: rect, cornerSize: CGSize(width: 1, height: 1))
                } else {
                    off.addRoundedRect(in: rect, cornerSize: CGSize(width: 1, height: 1))
                }
            }
            context.fill(off, with: .color(unlit))
            var glowing = context
            glowing.addFilter(.shadow(color: glow.opacity(0.7), radius: 3))
            glowing.fill(on, with: .color(lit))
        }
        .frame(width: width)
    }
}
