import AppKit
import SwiftUI

/// Motion for the EQ. Presets and resets spring (knobs overshoot a little, then settle);
/// grabbing a knob swells it with a halo. Dragging itself is never animated, so a knob always
/// stays under the pointer.
enum EQMotion {
    static let settle = Animation.spring(response: 0.5, dampingFraction: 0.58)
    static let grab = Animation.spring(response: 0.28, dampingFraction: 0.5)
}

/// Shared measurements for the knobs, the curve and the spectrum. A plain enum (not a View) so
/// the shapes' path(in:), which isn't main-actor isolated, can use it.
enum EQGeometry {
    static let knobSize: CGFloat = 12
    /// The lowest slider's centre frequency. The axis runs half a band past each end.
    static let firstCentre: Double = 31.25
    static let octaves: Double = 10

    /// Distance from the 0 dB line to a knob's center at full boost.
    static func usableHalfHeight(for height: CGFloat) -> CGFloat {
        max(height / 2 - knobSize / 2 - 2, 1)
    }

    /// The shared log axis: slider k (at 31.25 Hz * 2^k) sits at (k + 0.5) / 10 of the width.
    static func x(_ frequency: Double, width: CGFloat) -> CGFloat {
        CGFloat((log2(frequency / firstCentre) + 0.5) / octaves) * width
    }

    static func y(_ decibels: Double, maxGain: Double, height: CGFloat) -> CGFloat {
        height / 2 - CGFloat(decibels / maxGain) * usableHalfHeight(for: height)
    }

    /// A line through every (frequency, dB) point.
    static func curvePath(values: [Double], frequencies: [Double], maxGain: Double, size: CGSize) -> Path {
        let count = min(values.count, frequencies.count)
        guard count > 1, maxGain > 0 else { return Path() }
        var path = Path()
        for i in 0..<count {
            let point = CGPoint(
                x: x(frequencies[i], width: size.width),
                y: y(values[i], maxGain: maxGain, height: size.height)
            )
            if i == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }

    /// "+3.4", "−2.0", "0.0" (a real minus sign).
    static func formatDecibels(_ value: Float) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == 0 { return "0.0" }
        return String(format: "%+.1f", rounded).replacingOccurrences(of: "-", with: "\u{2212}")
    }
}

/// The few colors the EQ needs beyond the accent and text, from the theme's tokens (for the
/// minimal palettes they're the same black, white and orange as before).
private extension DevDockTheme {
    /// Text and marks drawn on an accent fill.
    var eqOnAccent: Color { onAccent }
    /// A faint wash for tracks, grid lines and idle buttons.
    func eqSurface(_ opacity: Double) -> Color { surface(opacity) }
    var eqWarning: Color { warning }
}

/// The EQ block: header with the on/off switch, the band graph, preset buttons, status line.
struct EQSection: View {
    @Environment(\.theme) private var theme
    @ObservedObject var eq: EQController
    let spectrum: SpectrumAnalyzer

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Equalizer")
                    .font(theme.display(12, .semibold))
                    .foregroundStyle(theme.textPrimary)
                Text(eq.preset.title)
                    .font(theme.font(10, .medium))
                    .foregroundStyle(theme.accent)
                    .contentTransition(.opacity)
                Spacer()
                if eq.preampDB < -0.05 && !eq.preset.isBypass {
                    Text("Preamp \(EQGeometry.formatDecibels(eq.preampDB)) dB")
                        .font(theme.mono(9))
                        .foregroundStyle(theme.textSecondary)
                        .help("VYNL lowers the level by the curve's peak so boosts don't clip")
                }
                Toggle("Equalizer", isOn: Binding(get: { eq.isEnabled }, set: { eq.setEnabled($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .tint(theme.accent)
                    .help(eq.isEnabled ? "On: all system audio runs through the EQ" : "Off: your Mac's own sound")
            }

            EQGraph(eq: eq, spectrum: spectrum)
                .frame(height: 128)
                .opacity(eq.isEnabled ? 1 : 0.55)
                .overlay {
                    if eq.preset.isBypass {
                        Text("Default: your Mac's own sound. Pick a preset to use the EQ.")
                            .font(theme.font(10))
                            .foregroundStyle(theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .offset(y: -30)
                            .allowsHitTesting(false)
                    }
                }

            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(EQPreset.buttons) { preset in
                    let selected = eq.preset == preset
                    Button {
                        // The knobs and the curve spring to the new preset together.
                        withAnimation(reduceMotion ? nil : EQMotion.settle) {
                            eq.select(preset)
                        }
                    } label: {
                        Text(preset.title)
                            .font(theme.controlFont(10, .semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 22)
                            .themedPill(.preset, on: selected)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let message = eq.statusMessage {
                Text(message)
                    .font(theme.font(10))
                    .foregroundStyle(theme.eqWarning.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Draggable bands over a live spectrum, with the EQ's real response drawn through them.
struct EQGraph: View {
    @Environment(\.theme) private var theme
    @ObservedObject var eq: EQController
    let spectrum: SpectrumAnalyzer

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let size = geometry.size
                ZStack {
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                    }
                    .stroke(theme.eqSurface(0.08), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))

                    SpectrumView(spectrum: spectrum)

                    EQCurve(
                        values: eq.response,
                        frequencies: EQController.responseFrequencies,
                        maxGain: EQController.maxGain
                    )

                    HStack(spacing: 0) {
                        ForEach(0..<eq.gains.count, id: \.self) { band in
                            let available = eq.availableBands.indices.contains(band) ? eq.availableBands[band] : true
                            EQBandSlider(
                                value: eq.gains[band],
                                maxGain: EQController.maxGain,
                                label: EQController.labels.indices.contains(band) ? EQController.labels[band] : "",
                                onChange: { eq.setGain($0, at: band) },
                                onCommit: { eq.commitGains() },
                                onReset: { eq.resetBand(band) }
                            )
                            .frame(maxWidth: .infinity)
                            .opacity(available ? 1 : 0.35)
                            .disabled(!available)
                            .help(available ? "" : "Not available at this device's sample rate")
                        }
                    }
                    // Default has nothing to adjust.
                    .allowsHitTesting(!eq.preset.isBypass)
                }
            }
            HStack(spacing: 0) {
                ForEach(Array(EQController.labels.enumerated()), id: \.offset) { item in
                    let available = eq.availableBands.indices.contains(item.offset) ? eq.availableBands[item.offset] : true
                    Text(item.element)
                        .frame(maxWidth: .infinity)
                        .opacity(available ? 1 : 0.35)
                }
            }
            .font(theme.mono(9, .medium))
            .foregroundStyle(theme.textSecondary)
        }
    }
}

/// A vector SwiftUI can interpolate, so the curve springs between presets in step with the knobs.
struct AnimatableVector: VectorArithmetic {
    var values: [Double]

    static var zero: AnimatableVector { AnimatableVector(values: []) }

    static func + (lhs: AnimatableVector, rhs: AnimatableVector) -> AnimatableVector {
        combine(lhs, rhs, +)
    }

    static func - (lhs: AnimatableVector, rhs: AnimatableVector) -> AnimatableVector {
        combine(lhs, rhs, -)
    }

    mutating func scale(by rhs: Double) {
        for i in values.indices {
            values[i] *= rhs
        }
    }

    var magnitudeSquared: Double {
        values.reduce(0) { $0 + $1 * $1 }
    }

    /// Element-wise, treating a missing element as 0 (`zero` is empty).
    private static func combine(
        _ lhs: AnimatableVector,
        _ rhs: AnimatableVector,
        _ operation: (Double, Double) -> Double
    ) -> AnimatableVector {
        let count = max(lhs.values.count, rhs.values.count)
        var result = [Double](repeating: 0, count: count)
        for index in 0..<count {
            result[index] = operation(
                index < lhs.values.count ? lhs.values[index] : 0,
                index < rhs.values.count ? rhs.values[index] : 0
            )
        }
        return AnimatableVector(values: result)
    }
}

/// The response as a line on the shared log axis.
struct EQCurveShape: Shape {
    var values: AnimatableVector
    let frequencies: [Double]
    let maxGain: Double

    var animatableData: AnimatableVector {
        get { values }
        set { values = newValue }
    }

    func path(in rect: CGRect) -> Path {
        EQGeometry.curvePath(values: values.values, frequencies: frequencies, maxGain: maxGain, size: rect.size)
    }
}

/// The line: what the filters really do, not a sketch through the knobs. Today's glowing line,
/// or the tuner theme's neon tube or chrome wire.
struct EQCurve: View {
    @Environment(\.theme) private var theme
    let values: [Float]
    let frequencies: [Double]
    let maxGain: Float

    var body: some View {
        let shape = EQCurveShape(
            values: AnimatableVector(values: values.map { Double($0) }),
            frequencies: frequencies,
            maxGain: Double(maxGain)
        )
        let tint = theme.tint(theme.style.curveTint)
        Group {
            switch theme.style.curve {
            case .glowLine:
                ZStack {
                    shape
                        .stroke(tint.opacity(0.7), lineWidth: 4)
                        .blur(radius: 6)
                    shape
                        .stroke(tint, lineWidth: 1.6)
                }
            case .neonTube:
                ZStack {
                    shape
                        .stroke(theme.glow.opacity(0.22), style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                    shape
                        .stroke(tint.opacity(0.75), style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                    shape
                        .stroke(theme.text.opacity(0.9), style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
                }
            case .chromeWire:
                ZStack {
                    shape
                        .stroke(theme.onAccent.opacity(0.6), style: StrokeStyle(lineWidth: 3.6, lineCap: .round, lineJoin: .round))
                    shape
                        .stroke(
                            LinearGradient(colors: theme.chrome, startPoint: .top, endPoint: .bottom),
                            style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                        )
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// The live spectrum, drawn by `SpectrumRenderer` in the theme's style. The only view that
/// redraws at 30 fps. With no live frame it draws the idle look (everything at level 0).
struct SpectrumView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var spectrum: SpectrumAnalyzer
    @ObservedObject private var motion = MotionMonitor.shared

    var body: some View {
        let canvas = Canvas { context, size in
            SpectrumRenderer.draw(
                &context,
                size: size,
                frame: spectrum.frame,
                theme: theme,
                motion: motion.decorativeAllowed
            )
        }
        Group {
            if theme.style.spectrum == .glow {
                // Today's soft glow keeps its blur; the tuner styles never blur.
                canvas.blur(radius: 1.5)
            } else {
                canvas
            }
        }
        .allowsHitTesting(false)
    }
}

/// One vertical band. Grab the knob to drag it from where it is, or press anywhere else on the
/// track to jump there. 0.1 dB steps with a soft detent at 0; hold Option for fine control (1/5
/// speed, no detent). Double-click springs back to 0 dB. While held, the knob swells and a halo
/// blooms around it; on release it bounces back.
struct EQBandSlider: View {
    @Environment(\.theme) private var theme
    let value: Float
    let maxGain: Float
    let label: String
    let onChange: (Float) -> Void
    let onCommit: () -> Void
    let onReset: () -> Void

    @State private var isDragging = false
    @State private var isHovering = false
    @State private var anchor: DragAnchor?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Where a drag is measured from. Re-anchored when Option changes mid-drag, so the knob
    /// doesn't jump.
    private struct DragAnchor {
        var y: CGFloat
        var value: Float
        var fine: Bool
    }

    /// Pressing this close to the knob grabs it instead of jumping.
    private static let grabRadius: CGFloat = 10
    private static let fineFactor: Float = 0.2
    private static let detent: Float = 0.3

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let usable = EQGeometry.usableHalfHeight(for: height)
            let middle = height / 2
            let y = middle - CGFloat(value / maxGain) * usable
            let centerX = geometry.size.width / 2
            ZStack {
                Capsule()
                    .fill(theme.eqSurface(0.08))
                    .frame(width: 3, height: height)
                    .position(x: centerX, y: middle)
                // Fill from 0 dB to the value: the accent, or the meter colors in tuner themes.
                if theme.isMinimal {
                    Capsule()
                        .fill(theme.accent.opacity(0.85))
                        .frame(width: 3, height: max(abs(y - middle), 1))
                        .position(x: centerX, y: (y + middle) / 2)
                } else {
                    Capsule()
                        .fill(LinearGradient(colors: theme.meter, startPoint: value >= 0 ? .bottom : .top, endPoint: value >= 0 ? .top : .bottom))
                        .opacity(0.85)
                        .frame(width: 3, height: max(abs(y - middle), 1))
                        .position(x: centerX, y: (y + middle) / 2)
                }
                knob
                    .position(x: centerX, y: y)
                if isDragging || isHovering {
                    Text(EQGeometry.formatDecibels(value))
                        .font(theme.mono(9, .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .fixedSize()
                        .position(x: centerX, y: y - 16 < 6 ? y + 16 : y - 16)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geometry.size.width, height: height)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        dragChanged(drag, middle: middle, usable: usable, knobY: y)
                    }
                    .onEnded { _ in
                        anchor = nil
                        isDragging = false
                        onCommit()
                    }
            )
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    withAnimation(reduceMotion ? nil : EQMotion.settle) {
                        onReset()
                    }
                }
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) band")
        .accessibilityValue("\(String(format: "%.1f", value)) dB")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(min(value + 0.5, maxGain))
            case .decrement: onChange(max(value - 0.5, -maxGain))
            @unknown default: return
            }
            onCommit()
        }
    }

    private func dragChanged(_ drag: DragGesture.Value, middle: CGFloat, usable: CGFloat, knobY: CGFloat) {
        if !isDragging {
            isDragging = true
        }
        let fine = NSEvent.modifierFlags.contains(.option)
        if anchor == nil {
            let startY = drag.startLocation.y
            if abs(startY - knobY) <= Self.grabRadius {
                anchor = DragAnchor(y: startY, value: value, fine: fine)
            } else {
                // Jump to the pointer, then drag from there.
                let jumped = snapped(Float((middle - startY) / usable) * maxGain, fine: fine)
                anchor = DragAnchor(y: startY, value: jumped, fine: fine)
                onChange(jumped)
            }
        }
        guard var current = anchor else { return }
        if current.fine != fine {
            current = DragAnchor(y: drag.location.y, value: value, fine: fine)
            anchor = current
        }
        let speed: Float = fine ? Self.fineFactor : 1
        let delta = Float((current.y - drag.location.y) / usable) * maxGain * speed
        onChange(snapped(current.value + delta, fine: fine))
    }

    /// 0.1 dB steps, clamped; outside fine mode, a soft detent pulls small values to 0.
    private func snapped(_ raw: Float, fine: Bool) -> Float {
        var v = (raw * 10).rounded() / 10
        if !fine && abs(v) < Self.detent {
            v = 0
        }
        return min(max(v, -maxGain), maxGain)
    }

    /// The `.animation` sits below `.position` (applied by the caller), so only the swell and
    /// halo animate on grab; the knob's position follows the pointer instantly.
    private var knob: some View {
        let tint = theme.tint(theme.style.knobTint)
        let size = EQGeometry.knobSize
        return ZStack {
            Circle()
                .stroke(tint.opacity(0.45), lineWidth: 1)
                .frame(width: size * 2.2, height: size * 2.2)
                .scaleEffect(isDragging ? 1 : 0.4)
                .opacity(isDragging ? 1 : 0)
            Group {
                switch theme.style.knob {
                case .dot:
                    Circle()
                        .fill(tint)
                        .frame(width: size, height: size)
                        .shadow(color: tint.opacity(isDragging ? 1 : 0.9), radius: isDragging ? 8 : 4)
                case .chrome:
                    Circle()
                        .fill(LinearGradient(colors: theme.chrome, startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay(Circle().strokeBorder(theme.onAccent.opacity(0.5), lineWidth: 0.5))
                        .overlay(Circle().fill(tint).frame(width: 3.5, height: 3.5))
                        .frame(width: size, height: size)
                        .shadow(color: theme.glow.opacity(isDragging ? 0.9 : 0.35), radius: isDragging ? 7 : 3)
                case .led:
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(tint)
                        .overlay(
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .strokeBorder(theme.surface(0.35), lineWidth: 0.5)
                        )
                        .frame(width: size, height: size * 0.66)
                        .shadow(color: theme.glow.opacity(isDragging ? 1 : 0.9), radius: isDragging ? 8 : 4)
                case .ring:
                    Circle()
                        .fill(theme.background)
                        .overlay(Circle().strokeBorder(tint, lineWidth: 2))
                        .frame(width: size, height: size)
                        .shadow(color: theme.glow.opacity(isDragging ? 1 : 0.9), radius: isDragging ? 8 : 4)
                }
            }
            .scaleEffect(isDragging ? 1.35 : 1)
        }
        .animation(reduceMotion ? nil : EQMotion.grab, value: isDragging)
    }
}
