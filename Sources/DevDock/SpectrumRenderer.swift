import SwiftUI

/// Draws a spectrum frame in the theme's style. A pure function of its inputs, used by the live
/// spectrum behind the EQ and by the theme picker's cards. Each style builds a few combined
/// paths and fills each once: no per-bar views, and no blur except in the minimal glow (which
/// the caller blurs exactly as before). Reads `levels.count`; never assumes 40.
enum SpectrumRenderer {
    /// A frozen frame for previews.
    static let preview = SpectrumFrame(
        levels: [0.35, 0.6, 0.85, 0.7, 0.5, 0.65, 0.4, 0.55],
        peaks: [0.45, 0.7, 0.92, 0.8, 0.6, 0.72, 0.5, 0.62],
        tick: 0
    )

    /// `motion` false freezes the flame flicker (Reduce Motion, Low Power Mode, previews).
    static func draw(
        _ context: inout GraphicsContext,
        size: CGSize,
        frame: SpectrumFrame,
        theme: DevDockTheme,
        motion: Bool
    ) {
        guard size.width > 0, size.height > 0 else { return }
        switch theme.style.spectrum {
        case .glow:
            drawGlow(&context, size: size, levels: frame.levels, theme: theme)
        case .neonLine:
            drawNeonLine(&context, size: size, levels: frame.levels, theme: theme)
        case .ledSegments(let pill, let peakHold):
            drawLEDs(&context, size: size, frame: frame, theme: theme, pill: pill, peakHold: peakHold)
        case .lightStrip:
            drawLightStrip(&context, size: size, levels: frame.levels, theme: theme)
        case .flameBars:
            drawFlames(&context, size: size, frame: frame, theme: theme, motion: motion)
        case .mirrorBars:
            drawMirror(&context, size: size, levels: frame.levels, theme: theme)
        }
    }

    /// A level in 0...1; anything non-finite reads as 0, so an odd frame can't trap an Int
    /// conversion below.
    private static func unit(_ value: Float) -> Float {
        value.isFinite ? min(max(value, 0), 1) : 0
    }

    // MARK: - Styles

    /// Today's soft filled glow, verbatim (the caller adds the 1.5 pt blur).
    private static func drawGlow(_ context: inout GraphicsContext, size: CGSize, levels: [Float], theme: DevDockTheme) {
        guard levels.count > 1 else { return }
        let count = CGFloat(levels.count)
        func y(_ level: Float) -> CGFloat {
            size.height - CGFloat(level) * size.height * 0.9
        }
        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        path.addLine(to: CGPoint(x: 0, y: y(levels[0])))
        for (index, level) in levels.enumerated() {
            path.addLine(to: CGPoint(x: (CGFloat(index) + 0.5) / count * size.width, y: y(level)))
        }
        path.addLine(to: CGPoint(x: size.width, y: y(levels[levels.count - 1])))
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        let gradient = Gradient(colors: [theme.accent.opacity(0.35), theme.accent.opacity(0.02)])
        context.fill(
            path,
            with: .linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
        )
    }

    /// A neon tube tracing the levels, with a faint wash under it.
    private static func drawNeonLine(_ context: inout GraphicsContext, size: CGSize, levels: [Float], theme: DevDockTheme) {
        guard levels.count > 1 else { return }
        let count = CGFloat(levels.count)
        func y(_ level: Float) -> CGFloat {
            size.height - 1.5 - CGFloat(level) * (size.height - 3) * 0.9
        }
        var line = Path()
        line.move(to: CGPoint(x: 0, y: y(levels[0])))
        for (index, level) in levels.enumerated() {
            line.addLine(to: CGPoint(x: (CGFloat(index) + 0.5) / count * size.width, y: y(level)))
        }
        line.addLine(to: CGPoint(x: size.width, y: y(levels[levels.count - 1])))
        var area = line
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()
        context.fill(
            area,
            with: .linearGradient(
                Gradient(colors: [theme.accent2.opacity(0.18), theme.accent2.opacity(0)]),
                startPoint: .zero,
                endPoint: CGPoint(x: 0, y: size.height)
            )
        )
        let round = StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
        context.stroke(line, with: .color(theme.glow.opacity(0.18)), style: round)
        context.stroke(line, with: .color(theme.glow.opacity(0.9)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        context.stroke(line, with: .color(theme.text.opacity(0.6)), style: StrokeStyle(lineWidth: 0.6, lineCap: .round, lineJoin: .round))
    }

    /// Stacked LED segments: dim, low, mid and hot fills, plus optional peak markers.
    private static func drawLEDs(
        _ context: inout GraphicsContext,
        size: CGSize,
        frame: SpectrumFrame,
        theme: DevDockTheme,
        pill: Bool,
        peakHold: Bool
    ) {
        let levels = frame.levels
        guard !levels.isEmpty else { return }
        let count = levels.count
        let slot = size.width / CGFloat(count)
        let barWidth = max(slot * 0.68, 1)
        let gap: CGFloat = size.height > 40 ? 2 : 1.5
        let target: CGFloat = size.height > 40 ? 6 : 3.5
        let rows = max(3, Int((size.height + gap) / (target + gap)))
        let segment = (size.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
        let corner = pill ? min(segment, barWidth) / 2 : min(1, segment / 3)
        var dim = Path()
        var zones = [Path](repeating: Path(), count: 3)
        var peaks = Path()
        func rect(_ column: Int, _ row: Int) -> CGRect {
            CGRect(
                x: (CGFloat(column) + 0.5) * slot - barWidth / 2,
                y: size.height - CGFloat(row + 1) * segment - CGFloat(row) * gap,
                width: barWidth,
                height: segment
            )
        }
        func zone(_ row: Int) -> Int {
            let position = Double(row) / Double(rows)
            return position < 0.6 ? 0 : (position < 0.85 ? 1 : 2)
        }
        for column in 0..<count {
            let lit = Int((Double(unit(levels[column])) * Double(rows)).rounded())
            let peakRow = peakHold && column < frame.peaks.count
                ? Int((Double(unit(frame.peaks[column])) * Double(rows)).rounded()) - 1
                : -1
            for row in 0..<rows {
                let cell = Path(roundedRect: rect(column, row), cornerRadius: corner)
                if row < lit {
                    zones[zone(row)].addPath(cell)
                } else {
                    dim.addPath(cell)
                }
            }
            // The peak is a thin cap on top of its cell, drawn over everything. Swapping the
            // whole cell's color made the top LED flicker between the meter color and the peak
            // color whenever the level hovered at the peak.
            if peakRow >= 0, peakRow < rows {
                let top = rect(column, peakRow)
                let cap = CGRect(x: top.minX, y: top.minY, width: top.width, height: min(top.height, max(1, top.height * 0.3)))
                peaks.addRect(cap)
            }
        }
        context.fill(dim, with: .color(theme.surface(0.06)))
        let meter = theme.meter.isEmpty ? [theme.accent] : theme.meter
        for index in 0..<3 {
            let color = meter[min(meter.count - 1, index * meter.count / 3)]
            context.fill(zones[index], with: .color(color))
        }
        if peakHold {
            context.fill(peaks, with: .color(theme.accent2.opacity(0.9)))
        }
    }

    /// A strip of lights: brightness in six buckets, plus a halo behind the brightest.
    private static func drawLightStrip(_ context: inout GraphicsContext, size: CGSize, levels: [Float], theme: DevDockTheme) {
        guard !levels.isEmpty else { return }
        let count = levels.count
        let slot = size.width / CGFloat(count)
        let barWidth = max(slot * 0.45, 1)
        let middle = size.height / 2
        let alphas: [Double] = [0.18, 0.32, 0.48, 0.64, 0.82, 1]
        var buckets = [Path](repeating: Path(), count: alphas.count)
        var halo = Path()
        for (index, raw) in levels.enumerated() {
            let level = unit(raw)
            let height = max(2, CGFloat(level) * size.height * 0.9)
            let x = (CGFloat(index) + 0.5) * slot
            let rect = CGRect(x: x - barWidth / 2, y: middle - height / 2, width: barWidth, height: height)
            let bucket = min(alphas.count - 1, Int(level * Float(alphas.count)))
            buckets[bucket].addRoundedRect(in: rect, cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2))
            if level > 0.45 {
                let wide = rect.insetBy(dx: -barWidth * 0.9, dy: -3)
                halo.addRoundedRect(in: wide, cornerSize: CGSize(width: wide.width / 2, height: wide.width / 2))
            }
        }
        context.fill(halo, with: .color(theme.glow.opacity(0.12)))
        let meter = theme.meter.isEmpty ? [theme.accent] : theme.meter
        for (index, path) in buckets.enumerated() {
            let color = meter[min(meter.count - 1, index * meter.count / alphas.count)]
            context.fill(path, with: .color(color.opacity(alphas[index])))
        }
    }

    /// Flame tongues in the meter colors with a bright core. They flicker with the frame tick
    /// (frozen when motion isn't allowed); at rest they're embers at 4%.
    private static func drawFlames(
        _ context: inout GraphicsContext,
        size: CGSize,
        frame: SpectrumFrame,
        theme: DevDockTheme,
        motion: Bool
    ) {
        let levels = frame.levels
        guard !levels.isEmpty else { return }
        let count = levels.count
        let slot = size.width / CGFloat(count)
        let base = slot * 0.9
        var outer = Path()
        var core = Path()
        for (index, level) in levels.enumerated() {
            let flicker = motion ? 1 + 0.06 * sin(Double(frame.tick) * 1.7 + Double(index) * 2.3) : 1
            let height = max(size.height * 0.04, CGFloat(Double(level) * flicker) * size.height * 0.9)
            let x = (CGFloat(index) + 0.5) * slot
            outer.addPath(tongue(x: x, base: base, height: height, floor: size.height))
            if height > size.height * 0.08 {
                core.addPath(tongue(x: x, base: base * 0.5, height: height * 0.55, floor: size.height))
            }
        }
        // Color follows height: short flames stay orange, the tallest peaks burn blue.
        let heat = !theme.flameHeat.isEmpty ? theme.flameHeat : (theme.meter.isEmpty ? [theme.accent] : theme.meter)
        context.fill(
            outer,
            with: .linearGradient(
                Gradient(colors: heat),
                startPoint: CGPoint(x: 0, y: size.height),
                endPoint: CGPoint(x: 0, y: size.height * 0.1)
            )
        )
        context.fill(core, with: .color(theme.accent2.opacity(0.55)))
    }

    private static func tongue(x: CGFloat, base: CGFloat, height: CGFloat, floor: CGFloat) -> Path {
        var path = Path()
        let left = x - base / 2
        let right = x + base / 2
        let tip = CGPoint(x: x + base * 0.15, y: floor - height)
        path.move(to: CGPoint(x: left, y: floor))
        path.addQuadCurve(to: tip, control: CGPoint(x: left - base * 0.1, y: floor - height * 0.55))
        path.addQuadCurve(to: CGPoint(x: right, y: floor), control: CGPoint(x: right + base * 0.05, y: floor - height * 0.4))
        path.closeSubpath()
        return path
    }

    /// Bars growing up from a centre line with a dimmer reflection below.
    private static func drawMirror(_ context: inout GraphicsContext, size: CGSize, levels: [Float], theme: DevDockTheme) {
        guard !levels.isEmpty else { return }
        let count = levels.count
        let slot = size.width / CGFloat(count)
        let barWidth = max(slot * 0.6, 1)
        let middle = size.height * 0.62
        var up = Path()
        var down = Path()
        for (index, level) in levels.enumerated() {
            let height = max(1, CGFloat(level) * middle * 0.95)
            let x = (CGFloat(index) + 0.5) * slot - barWidth / 2
            let corner = CGSize(width: min(1.5, barWidth / 2), height: min(1.5, barWidth / 2))
            up.addRoundedRect(in: CGRect(x: x, y: middle - height, width: barWidth, height: height), cornerSize: corner)
            down.addRoundedRect(in: CGRect(x: x, y: middle + 1, width: barWidth, height: height * 0.55), cornerSize: corner)
        }
        let meter = theme.meter.isEmpty ? [theme.accent] : theme.meter
        context.fill(
            Path(CGRect(x: 0, y: middle, width: size.width, height: 1)),
            with: .color(theme.surface(0.12))
        )
        context.fill(
            up,
            with: .linearGradient(Gradient(colors: meter), startPoint: CGPoint(x: 0, y: middle), endPoint: CGPoint(x: 0, y: 0))
        )
        context.fill(
            down,
            with: .linearGradient(
                Gradient(colors: meter.map { $0.opacity(0.3) }),
                startPoint: CGPoint(x: 0, y: middle),
                endPoint: CGPoint(x: 0, y: size.height)
            )
        )
    }
}
