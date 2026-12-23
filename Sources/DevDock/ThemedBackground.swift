import AppKit
import Combine
import QuartzCore
import SwiftUI

/// What sits behind the player's content. Clear is today's 2% black (rule 7) with no
/// decorations in every theme; `.blurTint` is today's blur and tint, unchanged. Tuner
/// backgrounds add static decorations (drawn once from seeded generators, scaled down with the
/// background opacity) and, for a few, a Core Animation glow.
struct ThemedBackground: View {
    @Environment(\.theme) private var theme
    let clear: Bool
    let opacity: Double
    /// Scales the decorations' fixed sizes (the picker's cards use 0.6).
    var decorationScale: CGFloat = 1
    /// The picker's cards skip the blur.
    var blur = true
    /// Breathing glows run only while expanded, playing and decorative motion is allowed.
    var animated = false
    /// The live spectrum, for the grille's bass-following vignette. Pass it only while expanded
    /// and decorative motion is allowed.
    var spectrum: SpectrumAnalyzer?

    var body: some View {
        if clear {
            // Invisible, but not fully transparent: macOS sends clicks on fully transparent
            // pixels to the window behind, which would close the player.
            Color.black.opacity(0.02)
        } else if theme.style.background == .blurTint {
            ZStack {
                VisualEffectBackground()
                theme.background.opacity(opacity)
            }
        } else {
            let alpha = min(1, opacity / 0.6)
            ZStack {
                if blur {
                    VisualEffectBackground()
                }
                theme.background.opacity(opacity)
                LinearGradient(colors: theme.backdrop, startPoint: .topLeading, endPoint: .bottomTrailing)
                    .opacity(opacity * 0.6)
                tiles
                    .opacity(alpha)
                BackgroundDecor(
                    style: theme.style.background,
                    decal: theme.style.decal,
                    accent: theme.accent,
                    accent2: theme.accent2,
                    glow: theme.glow,
                    surface: theme.surfaceBase,
                    meter: theme.meter,
                    chrome: theme.chrome,
                    displayFont: theme.display(18 * decorationScale),
                    scale: decorationScale
                )
                .equatable()
                .opacity(alpha)
                glowLayer(alpha: alpha)
            }
        }
    }

    /// Cached texture tiles, repeated.
    @ViewBuilder
    private var tiles: some View {
        switch theme.style.background {
        case .grille:
            Image(nsImage: TextureCache.grille)
                .resizable(resizingMode: .tile)
        case .carbon:
            Image(nsImage: TextureCache.carbonTwill)
                .resizable(resizingMode: .tile)
                .opacity(0.8)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func glowLayer(alpha: Double) -> some View {
        switch theme.style.background {
        case .underglow:
            GlowLayer(
                kind: .bottomGlow,
                color: theme.accent,
                peakOpacity: 0.38 * alpha,
                scale: decorationScale,
                breathing: animated,
                spectrum: nil
            )
        case .grille:
            GlowLayer(
                kind: .edgeVignette,
                color: theme.accent,
                peakOpacity: 0.10 * alpha,
                scale: decorationScale,
                breathing: false,
                spectrum: spectrum
            )
        default:
            EmptyView()
        }
    }
}

/// The static shapes of each tuner background. Equatable, so SwiftUI only redraws it when the
/// theme or the size changes, never on the player's frequent updates.
private struct BackgroundDecor: View, Equatable {
    let style: BackgroundStyle
    let decal: DecalStyle
    let accent: Color
    let accent2: Color
    let glow: Color
    let surface: Color
    let meter: [Color]
    let chrome: [Color]
    let displayFont: Font
    let scale: CGFloat

    static func == (lhs: BackgroundDecor, rhs: BackgroundDecor) -> Bool {
        lhs.style == rhs.style && lhs.decal == rhs.decal && lhs.accent == rhs.accent
            && lhs.accent2 == rhs.accent2 && lhs.glow == rhs.glow && lhs.surface == rhs.surface
            && lhs.meter == rhs.meter && lhs.chrome == rhs.chrome && lhs.scale == rhs.scale
    }

    var body: some View {
        Canvas { context, size in
            switch style {
            case .underglow: drawUnderglow(&context, size)
            case .flameDecal: drawFlames(&context, size)
            case .candyStripes: drawCandy(&context, size)
            case .chromeTrim: drawChromeTrim(&context, size)
            case .carbon: drawCarbon(&context, size)
            case .grille, .blurTint: break
            }
        }
        .allowsHitTesting(false)
    }

    /// A neon line along the bottom edge and a violet haze top-left. The glow under the car is
    /// a `GlowLayer`, so it can breathe.
    private func drawUnderglow(_ context: inout GraphicsContext, _ size: CGSize) {
        let haze = CGRect(x: -size.width * 0.3, y: -size.height * 0.35, width: size.width * 0.9, height: size.height * 0.8)
        context.fill(
            Path(ellipseIn: haze),
            with: .radialGradient(
                Gradient(colors: [accent2.opacity(0.10), accent2.opacity(0)]),
                center: CGPoint(x: haze.midX, y: haze.midY),
                startRadius: 0,
                endRadius: haze.width / 2
            )
        )
        let lineWidth = 1.5 * scale
        let line = Path(CGRect(x: 0, y: size.height - lineWidth, width: size.width, height: lineWidth))
        var lit = context
        lit.addFilter(.shadow(color: accent.opacity(0.9), radius: 6 * scale))
        lit.fill(line, with: .color(accent.opacity(0.7)))
    }

    /// Seven tongues licking in from the leading edge across the top 40%, in the meter colors,
    /// with a pinstripe, fading out by 65% of the width.
    private func drawFlames(_ context: inout GraphicsContext, _ size: CGSize) {
        let path = Self.flamePath(in: CGSize(width: size.width, height: size.height * 0.4))
        let fadeEnd = CGPoint(x: size.width * 0.65, y: 0)
        var stops: [Gradient.Stop] = []
        let colors = meter.isEmpty ? [accent] : meter
        for (index, color) in colors.enumerated() {
            let location = 0.45 * Double(index) / Double(max(colors.count - 1, 1))
            stops.append(.init(color: color.opacity(0.16), location: location))
        }
        stops.append(.init(color: colors[colors.count - 1].opacity(0), location: 1))
        context.fill(path, with: .linearGradient(Gradient(stops: stops), startPoint: .zero, endPoint: fadeEnd))
        context.stroke(
            path,
            with: .linearGradient(
                Gradient(colors: [accent2.opacity(0.25), accent2.opacity(0)]),
                startPoint: .zero,
                endPoint: fadeEnd
            ),
            lineWidth: max(0.6, scale)
        )
    }

    static func flamePath(in area: CGSize) -> Path {
        var path = Path()
        var random = SeededRandom(seed: 7)
        let count = 7
        let band = area.height / CGFloat(count)
        for i in 0..<count {
            let mid = band * (CGFloat(i) + 0.5)
            let half = band * (0.55 + random.next() * 0.25)
            let length = area.width * (0.32 + random.next() * 0.3)
            let curl = band * (0.4 + random.next() * 0.5)
            let top = max(0, mid - half)
            let bottom = mid + half
            let tip = CGPoint(x: length, y: mid - curl)
            path.move(to: CGPoint(x: 0, y: top))
            path.addCurve(
                to: tip,
                control1: CGPoint(x: length * 0.35, y: top - band * 0.2),
                control2: CGPoint(x: length * 0.7, y: tip.y + band * 0.5)
            )
            path.addCurve(
                to: CGPoint(x: 0, y: bottom),
                control1: CGPoint(x: length * 0.75, y: mid + band * 0.1),
                control2: CGPoint(x: length * 0.3, y: bottom + band * 0.3)
            )
            path.closeSubpath()
        }
        return path
    }

    /// Metal flake and twin diagonal racing stripes with pinstripes.
    private func drawCandy(_ context: inout GraphicsContext, _ size: CGSize) {
        // 220 seeded flakes in four alpha buckets: four fills.
        var random = SeededRandom(seed: 33)
        var buckets = [Path](repeating: Path(), count: 4)
        for _ in 0..<220 {
            let x = random.next() * size.width
            let y = random.next() * size.height
            let d = (0.6 + random.next() * 0.6) * scale
            let bucket = min(3, Int(random.next() * 4))
            buckets[bucket].addEllipse(in: CGRect(x: x, y: y, width: d, height: d))
        }
        for (index, flakes) in buckets.enumerated() {
            context.fill(flakes, with: .color(surface.opacity(0.05 + 0.0433 * Double(index))))
        }

        let width = 26 * scale
        let gap = 6 * scale
        let lean = size.height * 0.55
        let start = size.width * 0.58
        var stripes = Path()
        var pins = Path()
        for k in 0..<2 {
            let x0 = start + CGFloat(k) * (width + gap)
            let band = Path { p in
                p.move(to: CGPoint(x: x0 + lean, y: 0))
                p.addLine(to: CGPoint(x: x0 + lean + width, y: 0))
                p.addLine(to: CGPoint(x: x0 + width, y: size.height))
                p.addLine(to: CGPoint(x: x0, y: size.height))
                p.closeSubpath()
            }
            stripes.addPath(band)
            for edge in [x0 - 2 * scale, x0 + width + 2 * scale] {
                pins.move(to: CGPoint(x: edge + lean, y: 0))
                pins.addLine(to: CGPoint(x: edge, y: size.height))
            }
        }
        context.fill(stripes, with: .color(accent2.opacity(0.10)))
        context.stroke(pins, with: .color(surface.opacity(0.12)), lineWidth: max(0.5, 0.75 * scale))
    }

    /// A chrome line under the top bar and an icy glow along the top edge.
    private func drawChromeTrim(_ context: inout GraphicsContext, _ size: CGSize) {
        context.fill(
            Path(CGRect(x: 0, y: 0, width: size.width, height: 44 * scale)),
            with: .linearGradient(
                Gradient(colors: [accent.opacity(0.10), accent.opacity(0)]),
                startPoint: .zero,
                endPoint: CGPoint(x: 0, y: 44 * scale)
            )
        )
        let y = 40 * scale
        context.fill(
            Path(CGRect(x: 16 * scale, y: y, width: size.width - 32 * scale, height: 1)),
            with: .linearGradient(
                Gradient(colors: chrome.isEmpty ? [surface.opacity(0.5)] : chrome),
                startPoint: CGPoint(x: 0, y: y),
                endPoint: CGPoint(x: size.width, y: y)
            )
        )
    }

    /// A checker strip along the bottom with a lime line over it, and a "33" roundel.
    private func drawCarbon(_ context: inout GraphicsContext, _ size: CGSize) {
        let cell = 6 * scale
        let rows = 2
        let stripTop = size.height - cell * CGFloat(rows)
        var checks = Path()
        let columns = Int(size.width / cell) + 1
        for row in 0..<rows {
            for column in 0..<columns where (row + column) % 2 == 0 {
                checks.addRect(CGRect(x: CGFloat(column) * cell, y: stripTop + CGFloat(row) * cell, width: cell, height: cell))
            }
        }
        context.fill(checks, with: .color(surface.opacity(0.12)))
        context.fill(Path(CGRect(x: 0, y: stripTop - 2 * scale, width: size.width, height: 1)), with: .color(accent.opacity(0.5)))

        if decal == .roundel33 {
            let diameter = 46 * scale
            let center = CGPoint(x: size.width - diameter / 2 - 14 * scale, y: stripTop - diameter / 2 - 10 * scale)
            let ring = CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
            context.stroke(Path(ellipseIn: ring), with: .color(surface.opacity(0.12)), lineWidth: 2 * scale)
            context.stroke(Path(ellipseIn: ring.insetBy(dx: 4 * scale, dy: 4 * scale)), with: .color(surface.opacity(0.12)), lineWidth: 0.75 * scale)
            let number = context.resolve(Text("33").font(displayFont).foregroundColor(surface.opacity(0.12)))
            context.draw(number, at: center)
        }
    }
}

/// Deterministic pseudo-random numbers in 0..<1, so decorations look the same every launch.
struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    }

    mutating func next() -> CGFloat {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return CGFloat(state % 1_000_000) / 1_000_000
    }
}

/// Small texture tiles, drawn once and repeated.
@MainActor
enum TextureCache {
    /// Speaker-grille holes, hex-staggered: 1.2 px every 5 px, white at 0.035.
    static let grille: NSImage = makeTile(size: CGSize(width: 10, height: 8.66)) { size in
        NSColor(white: 1, alpha: 0.035).setFill()
        let d: CGFloat = 1.2
        for point in [
            CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 0, y: size.height), CGPoint(x: 10, y: size.height),
            CGPoint(x: 5, y: 0), CGPoint(x: 5, y: size.height),
            CGPoint(x: 2.5, y: size.height / 2), CGPoint(x: 7.5, y: size.height / 2),
        ] {
            NSBezierPath(ovalIn: CGRect(x: point.x - d / 2, y: point.y - d / 2, width: d, height: d)).fill()
        }
    }

    /// An 8 x 8 twill weave.
    static let carbonTwill: NSImage = twill(unit: 1, light: (0.16, 0.09), dark: (0.11, 0.05))

    /// The record's weave: twice as coarse and lower in contrast. The fine background weave
    /// shimmers when it turns, because its 2 pt strands fall between pixels at every angle.
    static let carbonTwillSpinning: NSImage = twill(unit: 2, light: (0.14, 0.10), dark: (0.11, 0.07))

    /// A twill tile of four strands, alternating direction, each lit along one edge. `unit`
    /// scales the 8 x 8 pt base tile.
    private static func twill(unit: CGFloat, light: (CGFloat, CGFloat), dark: (CGFloat, CGFloat)) -> NSImage {
        let side = 8 * unit
        return makeTile(size: CGSize(width: side, height: side)) { _ in
            NSColor(white: 0.07, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: side, height: side).fill()
            let w = 4 * unit, h = 2 * unit
            for (index, rect) in [
                NSRect(x: 0, y: 0, width: w, height: h), NSRect(x: w, y: h, width: w, height: h),
                NSRect(x: 0, y: 2 * h, width: w, height: h), NSRect(x: w, y: 3 * h, width: w, height: h),
            ].enumerated() {
                let gradient = NSGradient(colors: [NSColor(white: light.0, alpha: 1), NSColor(white: light.1, alpha: 1)])
                gradient?.draw(in: rect, angle: index % 2 == 0 ? 90 : 0)
                let cross = NSRect(x: rect.minX < w ? w : 0, y: rect.minY, width: w, height: h)
                let other = NSGradient(colors: [NSColor(white: dark.0, alpha: 1), NSColor(white: dark.1, alpha: 1)])
                other?.draw(in: cross, angle: index % 2 == 0 ? 0 : 90)
            }
        }
    }

    private static var discs: [String: CGImage] = [:]

    /// A disc-sized carbon image for the record's carbon finish, cached per size.
    static func carbonDisc(side: CGFloat, scale: CGFloat) -> CGImage? {
        let key = "\(Int(side))@\(Int(scale))"
        if let cached = discs[key] { return cached }
        let pixels = Int((side * scale).rounded())
        guard pixels > 0, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = CGSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(patternImage: carbonTwillSpinning).setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        NSGraphicsContext.restoreGraphicsState()
        let image = rep.cgImage
        if discs.count > 8 { discs.removeAll() }
        discs[key] = image
        return image
    }

    /// Draws a tile into a 2x bitmap once.
    private static func makeTile(size: CGSize, draw: (CGSize) -> Void) -> NSImage {
        let scale: CGFloat = 2
        let image = NSImage(size: size)
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()),
            pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) {
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            draw(size)
            NSGraphicsContext.restoreGraphicsState()
            image.addRepresentation(rep)
        }
        return image
    }
}

/// A radial glow as a Core Animation gradient layer, so it can breathe (an opacity animation
/// the GPU runs) or follow the bass (one opacity write per spectrum frame) without SwiftUI
/// redrawing anything.
struct GlowLayer: NSViewRepresentable {
    enum Kind: Equatable {
        /// An ellipse centred below the bottom edge, 60% of the width.
        case bottomGlow
        /// A soft accent vignette around the edges.
        case edgeVignette
    }

    var kind: Kind
    var color: Color
    var peakOpacity: Double
    /// The decoration scale: sizes the glow and the corner clip (the picker's cards use 0.6).
    var scale: CGFloat = 1
    var breathing: Bool
    var spectrum: SpectrumAnalyzer?

    func makeNSView(context: Context) -> GlowLayerView {
        GlowLayerView(frame: .zero)
    }

    func updateNSView(_ view: GlowLayerView, context: Context) {
        view.configure(kind: kind, color: NSColor(color), peakOpacity: peakOpacity, scale: scale)
        view.setBreathing(breathing)
        view.setSpectrum(spectrum)
    }
}

final class GlowLayerView: NSView {
    /// Clips the glow to the player's rounded corners: an AppKit view isn't reliably clipped
    /// by SwiftUI's clipShape, and the vignette is brightest right in the corners.
    private let clip = CALayer()
    private let gradient = CAGradientLayer()
    private var kind: GlowLayer.Kind = .bottomGlow
    private var color: NSColor?
    private var peakOpacity: Double = -1
    private var scale: CGFloat = 1
    private var breathing = false
    private weak var spectrum: SpectrumAnalyzer?
    private var spectrumSink: AnyCancellable?
    private var followingBass = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        gradient.type = .radial
        clip.masksToBounds = true
        clip.cornerCurve = .continuous
        clip.addSublayer(gradient)
        layer?.addSublayer(clip)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layoutGradient()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        clip.contentsScale = scale
        gradient.contentsScale = scale
    }

    func configure(kind: GlowLayer.Kind, color: NSColor, peakOpacity: Double, scale: CGFloat) {
        guard kind != self.kind || color != self.color || peakOpacity != self.peakOpacity || scale != self.scale else { return }
        self.kind = kind
        self.color = color
        self.peakOpacity = peakOpacity
        self.scale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let peak = color.withAlphaComponent(CGFloat(peakOpacity)).cgColor
        let none = color.withAlphaComponent(0).cgColor
        switch kind {
        case .bottomGlow:
            gradient.colors = [peak, none]
            gradient.locations = [0, 1]
        case .edgeVignette:
            gradient.colors = [none, none, peak]
            gradient.locations = [0, 0.55, 1]
        }
        CATransaction.commit()
        layoutGradient()
    }

    func setBreathing(_ on: Bool) {
        guard on != breathing else { return }
        breathing = on
        if on {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.75
            breathe.toValue = 1.0
            breathe.duration = 1.8
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            gradient.add(breathe, forKey: "breathe")
        } else {
            gradient.removeAnimation(forKey: "breathe")
        }
    }

    /// Follows the bass while frames arrive; at rest it sits at its static strength.
    func setSpectrum(_ analyzer: SpectrumAnalyzer?) {
        guard analyzer !== spectrum || (analyzer != nil) != (spectrumSink != nil) else { return }
        spectrum = analyzer
        spectrumSink = nil
        setBassOpacity(1)
        guard let analyzer else { return }
        spectrumSink = analyzer.$frame.sink { [weak self] frame in
            self?.follow(frame)
        }
    }

    private func follow(_ frame: SpectrumFrame) {
        let count = min(5, frame.levels.count)
        guard count > 0 else { return }
        var sum: Float = 0
        for i in 0..<count { sum += frame.levels[i] }
        if sum == 0 {
            if followingBass {
                followingBass = false
                setBassOpacity(1)
            }
            return
        }
        followingBass = true
        let bass = Double(sum / Float(count))
        setBassOpacity(Float(0.4 + bass * 1.6))
    }

    private func setBassOpacity(_ value: Float) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.opacity = value
        CATransaction.commit()
    }

    private func layoutGradient() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let size = bounds.size
        clip.frame = bounds
        clip.cornerRadius = 16 * scale
        switch kind {
        case .bottomGlow:
            // Layer coordinates run upward here, so the bottom edge is y = 0.
            let rx = size.width * 0.3
            let ry = 90 * scale
            gradient.frame = CGRect(x: size.width / 2 - rx, y: -20 * scale - ry, width: rx * 2, height: ry * 2)
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 1)
        case .edgeVignette:
            gradient.frame = CGRect(origin: .zero, size: size)
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 1.21, y: 1.21)
        }
    }
}
