import AppKit
import QuartzCore

/// The tuner records: hubcap and subwoofer bodies, candy / carbon / chrome paint, flames,
/// stripes and checker decoration, neon and chrome rims, and the one-shot track-change
/// flourishes. Everything is static CAShapeLayer / CAGradientLayer work, rebuilt only when the
/// look or the size changes. Below 70 px (the collapsed record) the fine detail is skipped.
extension RecordLayerView {
    private struct Colors {
        let accent: NSColor
        let accent2: NSColor
        let glow: NSColor
        let body: NSColor?
        let meter: [NSColor]
        let chrome: [NSColor]
    }

    func buildTunerRecord(side: CGFloat, local: CGRect) {
        clearDecorations()
        let look = self.look
        let accent = HexColor.nsColor(look.accentHex) ?? DevDockTheme.standard.accentNS
        let chrome = look.chromeHex.compactMap(HexColor.nsColor)
        let meter = look.meterHex.compactMap(HexColor.nsColor)
        let colors = Colors(
            accent: accent,
            accent2: HexColor.nsColor(look.accent2Hex) ?? accent,
            glow: HexColor.nsColor(look.glowHex) ?? accent,
            body: look.recordBodyHex.flatMap(HexColor.nsColor),
            meter: meter.isEmpty ? [accent] : meter,
            chrome: chrome.isEmpty ? DevDockTheme.defaultChromeHex.compactMap(HexColor.nsColor) : chrome
        )
        let small = side < 70
        let style = look.style

        // Start from the minimal record's base, then repaint.
        applyMinimalBase(accent: accent)

        switch style.body {
        case .vinyl:
            buildVinyl(style: style, colors: colors, side: side, local: local, small: small)
        case .hubcap:
            buildHubcap(colors: colors, side: side, local: local, small: small)
        case .subwoofer:
            buildSubwoofer(colors: colors, side: side, local: local, small: small)
        }

        switch style.decor {
        case .none: break
        case .flames: buildFlames(colors: colors, side: side, local: local)
        case .stripes: buildStripes(colors: colors, side: side, local: local)
        case .checker: buildChecker(side: side, local: local, small: small)
        }

        buildRim(style.rim, colors: colors, side: side, local: local)
    }

    // MARK: - Bodies

    private func buildVinyl(style: RecordStyle, colors: Colors, side: CGFloat, local: CGRect, small: Bool) {
        grooveLayer.path = Self.groovePath(in: local, sparse: small)
        if let tint = style.grooveTint {
            grooveLayer.strokeColor = colors.accent2.withAlphaComponent(CGFloat(tint)).cgColor
        }
        switch style.finish {
        case .black:
            break
        case .candy:
            // Deep candy paint with a metallic sweep that turns with the disc.
            let base = colors.body ?? colors.accent.blended(withFraction: 0.75, of: .black) ?? colors.accent
            discLayer.fillColor = base.cgColor
            let sweep = CAGradientLayer()
            sweep.type = .conic
            sweep.frame = local
            sweep.startPoint = CGPoint(x: 0.5, y: 0.5)
            sweep.endPoint = CGPoint(x: 0.5, y: 1)
            let a = colors.accent
            sweep.colors = [
                a.withAlphaComponent(0.05).cgColor, a.withAlphaComponent(0.32).cgColor,
                a.withAlphaComponent(0.05).cgColor, colors.accent2.withAlphaComponent(0.14).cgColor,
                a.withAlphaComponent(0.05).cgColor, a.withAlphaComponent(0.26).cgColor,
                a.withAlphaComponent(0.05).cgColor,
            ]
            sweep.mask = circleMask(local)
            finishLayer.addSublayer(sweep)
            grooveLayer.strokeColor = NSColor(white: 1, alpha: 0.06).cgColor
        case .carbon:
            let weave = CALayer()
            weave.frame = local
            weave.contents = TextureCache.carbonDisc(side: side, scale: window?.backingScaleFactor ?? 2)
            // Mipmapped sampling keeps the turning weave from crawling.
            weave.minificationFilter = .trilinear
            weave.mask = circleMask(local)
            finishLayer.addSublayer(weave)
            grooveLayer.strokeColor = NSColor(white: 1, alpha: 0.05).cgColor
        case .chrome:
            finishLayer.addSublayer(chromeDisc(local, colors: colors))
        }
    }

    /// A tire with tread, a chrome face with six spokes, a small label and five lug nuts.
    private func buildHubcap(colors: Colors, side: CGFloat, local: CGRect, small: Bool) {
        let r = side / 2
        let c = CGPoint(x: local.midX, y: local.midY)
        discLayer.fillColor = NSColor(white: 0.05, alpha: 1).cgColor

        // Tread, drawn with the groove layer.
        let tread = CGMutablePath()
        let ticks = small ? 24 : 36
        for i in 0..<ticks {
            let angle = CGFloat(i) / CGFloat(ticks) * 2 * .pi
            tread.move(to: polar(c, r * 0.88, angle))
            tread.addLine(to: polar(c, r * 0.97, angle))
        }
        grooveLayer.path = tread
        grooveLayer.strokeColor = NSColor(white: 1, alpha: 0.08).cgColor
        grooveLayer.lineWidth = max(0.75, side * 0.008)

        let faceRect = local.insetBy(dx: r * 0.16, dy: r * 0.16)
        finishLayer.addSublayer(chromeDisc(faceRect, colors: colors))

        // Dark windows between the spokes.
        let windows = CGMutablePath()
        for i in 0..<6 {
            let mid = CGFloat(i) / 6 * 2 * .pi + .pi / 6
            let half: CGFloat = 0.32
            windows.addPath(annularSector(c, inner: r * 0.42, outer: r * 0.76, from: mid - half, to: mid + half))
        }
        let windowLayer = CAShapeLayer()
        windowLayer.frame = local
        windowLayer.path = windows
        windowLayer.fillColor = NSColor(white: 0.06, alpha: 0.92).cgColor
        windowLayer.strokeColor = colors.chrome[min(3, colors.chrome.count - 1)].cgColor
        windowLayer.lineWidth = 0.5
        decorSpinLayer.addSublayer(windowLayer)

        let edge = CAShapeLayer()
        edge.frame = local
        edge.path = CGPath(ellipseIn: faceRect, transform: nil)
        edge.fillColor = nil
        edge.strokeColor = colors.chrome[min(3, colors.chrome.count - 1)].withAlphaComponent(0.8).cgColor
        edge.lineWidth = 1
        decorSpinLayer.addSublayer(edge)

        if !small {
            let lugs = CGMutablePath()
            let d = side * 0.045
            for i in 0..<5 {
                let p = polar(c, r * 0.36, CGFloat(i) / 5 * 2 * .pi + .pi / 2)
                lugs.addEllipse(in: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d))
            }
            let lugLayer = CAShapeLayer()
            lugLayer.frame = local
            lugLayer.path = lugs
            lugLayer.fillColor = colors.chrome[0].cgColor
            lugLayer.strokeColor = colors.chrome[min(3, colors.chrome.count - 1)].cgColor
            lugLayer.lineWidth = 0.5
            decorSpinLayer.addSublayer(lugLayer)
        }
    }

    /// A cone with ridges, a rubber surround, eight bolts and a dust-cap label.
    private func buildSubwoofer(colors: Colors, side: CGFloat, local: CGRect, small: Bool) {
        let r = side / 2
        let c = CGPoint(x: local.midX, y: local.midY)
        discLayer.fillColor = NSColor(white: 0.12, alpha: 1).cgColor

        let coneRect = local.insetBy(dx: r * 0.2, dy: r * 0.2)
        let cone = CAGradientLayer()
        cone.type = .radial
        cone.frame = coneRect
        cone.startPoint = CGPoint(x: 0.5, y: 0.5)
        cone.endPoint = CGPoint(x: 1, y: 1)
        cone.colors = [NSColor(white: 0.22, alpha: 1).cgColor, NSColor(white: 0.06, alpha: 1).cgColor]
        cone.mask = circleMask(CGRect(origin: .zero, size: coneRect.size))
        finishLayer.addSublayer(cone)

        let surround = CAShapeLayer()
        surround.frame = local
        let surroundRadius = r * 0.865
        surround.path = CGPath(
            ellipseIn: CGRect(x: c.x - surroundRadius, y: c.y - surroundRadius, width: surroundRadius * 2, height: surroundRadius * 2),
            transform: nil
        )
        surround.fillColor = nil
        surround.strokeColor = NSColor(white: 0.03, alpha: 1).cgColor
        surround.lineWidth = r * 0.13
        finishLayer.addSublayer(surround)

        let highlight = CAShapeLayer()
        highlight.frame = local
        let highlightRadius = r * 0.875
        highlight.path = CGPath(
            ellipseIn: CGRect(x: c.x - highlightRadius, y: c.y - highlightRadius, width: highlightRadius * 2, height: highlightRadius * 2),
            transform: nil
        )
        highlight.fillColor = nil
        highlight.strokeColor = NSColor(white: 1, alpha: 0.10).cgColor
        highlight.lineWidth = max(0.75, side * 0.01)
        finishLayer.addSublayer(highlight)

        // Cone ridges, drawn with the groove layer.
        let ridges = CGMutablePath()
        for fraction in small ? [0.58] : [0.45, 0.58, 0.70] {
            let radius = r * CGFloat(fraction)
            ridges.addEllipse(in: CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2))
        }
        grooveLayer.path = ridges
        grooveLayer.strokeColor = NSColor(white: 1, alpha: 0.06).cgColor
        grooveLayer.lineWidth = 0.75

        if !small {
            let bolts = CGMutablePath()
            let d = side * 0.03
            for i in 0..<8 {
                let p = polar(c, r * 0.965, CGFloat(i) / 8 * 2 * .pi + .pi / 8)
                bolts.addEllipse(in: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d))
            }
            let boltLayer = CAShapeLayer()
            boltLayer.frame = local
            boltLayer.path = bolts
            boltLayer.fillColor = colors.chrome[min(1, colors.chrome.count - 1)].cgColor
            decorFixedLayer.addSublayer(boltLayer)
        }
    }

    // MARK: - Decor

    /// Eight swept flame tongues from the label out, yellow to red, with a pinstripe.
    private func buildFlames(colors: Colors, side: CGFloat, local: CGRect) {
        let r = side / 2
        let c = CGPoint(x: local.midX, y: local.midY)
        let path = CGMutablePath()
        var random = SeededRandom(seed: 88)
        for i in 0..<8 {
            let theta = CGFloat(i) / 8 * 2 * .pi + 0.1
            let tip = r * (0.82 + random.next() * 0.13)
            let base = r * 0.44
            path.move(to: polar(c, base, theta - 0.2))
            path.addQuadCurve(to: polar(c, tip, theta + 0.45), control: polar(c, r * 0.72, theta - 0.05))
            path.addQuadCurve(to: polar(c, base, theta + 0.2), control: polar(c, r * 0.62, theta + 0.32))
            path.closeSubpath()
        }
        let container = CALayer()
        container.frame = local

        let fill = CAGradientLayer()
        fill.type = .radial
        fill.frame = local
        fill.startPoint = CGPoint(x: 0.5, y: 0.5)
        fill.endPoint = CGPoint(x: 1, y: 1)
        let meter = colors.meter
        fill.colors = [meter[meter.count - 1].cgColor, meter[meter.count / 2].cgColor, meter[0].cgColor]
        fill.locations = [0.42, 0.66, 0.95]
        let mask = CAShapeLayer()
        mask.frame = local
        mask.path = path
        fill.mask = mask
        container.addSublayer(fill)

        let stripe = CAShapeLayer()
        stripe.frame = local
        stripe.path = path
        stripe.fillColor = nil
        stripe.strokeColor = colors.accent2.withAlphaComponent(0.7).cgColor
        stripe.lineWidth = max(0.5, side * 0.006)
        container.addSublayer(stripe)

        decorSpinLayer.addSublayer(container)
        flameLayer = container
    }

    /// Twin racing stripes across the disc, with pinstripes.
    private func buildStripes(colors: Colors, side: CGFloat, local: CGRect) {
        let container = CALayer()
        container.frame = local
        container.mask = circleMask(local)
        let width = side * 0.11
        let gap = side * 0.035
        let bands = CGMutablePath()
        let pins = CGMutablePath()
        for k in [-1.0, 1.0] {
            let x = local.midX + CGFloat(k) * (gap / 2 + width / 2) - width / 2
            bands.addRect(CGRect(x: x, y: 0, width: width, height: side))
            for edge in [x - side * 0.012, x + width + side * 0.012] {
                pins.move(to: CGPoint(x: edge, y: 0))
                pins.addLine(to: CGPoint(x: edge, y: side))
            }
        }
        let bandLayer = CAShapeLayer()
        bandLayer.frame = local
        bandLayer.path = bands
        bandLayer.fillColor = colors.accent2.withAlphaComponent(0.85).cgColor
        container.addSublayer(bandLayer)
        let pinLayer = CAShapeLayer()
        pinLayer.frame = local
        pinLayer.path = pins
        pinLayer.strokeColor = NSColor(white: 1, alpha: 0.5).cgColor
        pinLayer.lineWidth = 0.5
        container.addSublayer(pinLayer)
        decorSpinLayer.addSublayer(container)
    }

    /// A two-row checker band near the edge.
    private func buildChecker(side: CGFloat, local: CGRect, small: Bool) {
        let r = side / 2
        let c = CGPoint(x: local.midX, y: local.midY)
        let cells = small ? 16 : 24
        let path = CGMutablePath()
        let rows: [(CGFloat, CGFloat)] = [(0.80, 0.87), (0.87, 0.94)]
        for (row, bounds) in rows.enumerated() {
            for i in 0..<cells where (i + row) % 2 == 0 {
                let from = CGFloat(i) / CGFloat(cells) * 2 * .pi
                let to = CGFloat(i + 1) / CGFloat(cells) * 2 * .pi
                path.addPath(annularSector(c, inner: r * bounds.0, outer: r * bounds.1, from: from, to: to))
            }
        }
        let layer = CAShapeLayer()
        layer.frame = local
        layer.path = path
        layer.fillColor = NSColor(white: 1, alpha: 0.85).cgColor
        decorSpinLayer.addSublayer(layer)
        checkerLayer = layer
    }

    // MARK: - Rims

    private func buildRim(_ rim: RecordStyle.Rim, colors: Colors, side: CGFloat, local: CGRect) {
        switch rim {
        case .glow:
            rimLayer.shadowColor = colors.glow.cgColor
        case .neonDouble:
            rimLayer.strokeColor = colors.accent.withAlphaComponent(0.85).cgColor
            rimLayer.shadowColor = colors.glow.cgColor
            rimLayer.shadowOpacity = 0.9
            let inset = max(2, side * 0.025)
            let inner = CAShapeLayer()
            inner.frame = local
            inner.path = CGPath(ellipseIn: local.insetBy(dx: inset, dy: inset), transform: nil)
            inner.fillColor = nil
            inner.strokeColor = colors.accent2.withAlphaComponent(0.75).cgColor
            inner.lineWidth = 1
            inner.shadowColor = colors.accent2.cgColor
            inner.shadowOpacity = 0.8
            inner.shadowRadius = 4
            inner.shadowOffset = .zero
            decorFixedLayer.addSublayer(inner)
        case .chrome:
            let width = max(1.5, side * 0.02)
            rimLayer.strokeColor = colors.chrome[min(3, colors.chrome.count - 1)].withAlphaComponent(0.8).cgColor
            rimLayer.lineWidth = 0.5
            rimLayer.shadowColor = colors.glow.cgColor
            rimLayer.shadowOpacity = 0.35
            let band = CAGradientLayer()
            band.frame = local
            band.colors = colors.chrome.map(\.cgColor)
            band.startPoint = CGPoint(x: 0.2, y: 1)
            band.endPoint = CGPoint(x: 0.8, y: 0)
            let mask = CAShapeLayer()
            mask.frame = local
            mask.path = CGPath(ellipseIn: local.insetBy(dx: width / 2 + 0.5, dy: width / 2 + 0.5), transform: nil)
            mask.fillColor = nil
            mask.strokeColor = NSColor.black.cgColor
            mask.lineWidth = width
            band.mask = mask
            decorFixedLayer.addSublayer(band)
        }
    }

    // MARK: - Flourishes

    /// One-shot Core Animation, at most 0.8 s.
    func playFlourish(_ flourish: TrackFlourish) {
        switch flourish {
        case .none:
            return
        case .rimFlicker:
            let flicker = keyframes("opacity", [1, 0.3, 1, 0.6, 1], duration: 0.45)
            rimLayer.add(flicker, forKey: "flourish")
            decorFixedLayer.add(flicker, forKey: "flourish")
        case .flameFlare:
            flameLayer?.add(keyframes("transform.scale", [1, 1.12, 1], duration: 0.5), forKey: "flourish")
        case .sheenSweep:
            let sweep = CABasicAnimation(keyPath: "transform.rotation.z")
            sweep.fromValue = 0
            sweep.toValue = -2 * Double.pi
            sweep.duration = 0.7
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sheenLayer.add(sweep, forKey: "flourish")
        case .burnout:
            let burnout = CABasicAnimation(keyPath: "transform.rotation.z")
            burnout.fromValue = 0
            burnout.toValue = -2 * Double.pi
            burnout.duration = 0.8
            burnout.isAdditive = true
            burnout.timingFunction = CAMediaTimingFunction(name: .easeOut)
            spinLayer.add(burnout, forKey: "burnout")
        case .thump:
            pulseLayer.add(keyframes("transform.scale", [1, 1.06, 0.99, 1], duration: 0.5), forKey: "flourish")
        case .checkerBlink:
            checkerLayer?.add(keyframes("opacity", [1, 0, 1, 0, 1], duration: 0.6), forKey: "flourish")
        }
    }

    // MARK: - Helpers

    private func keyframes(_ keyPath: String, _ values: [Double], duration: Double) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return animation
    }

    /// A polished disc in the chrome colors.
    private func chromeDisc(_ rect: CGRect, colors: Colors) -> CALayer {
        let face = CAGradientLayer()
        face.frame = rect
        face.colors = colors.chrome.map(\.cgColor)
        face.startPoint = CGPoint(x: 0.2, y: 1)
        face.endPoint = CGPoint(x: 0.8, y: 0)
        face.mask = circleMask(CGRect(origin: .zero, size: rect.size))
        return face
    }

    private func circleMask(_ rect: CGRect) -> CAShapeLayer {
        let mask = CAShapeLayer()
        mask.frame = CGRect(origin: .zero, size: CGSize(width: rect.maxX, height: rect.maxY))
        mask.path = CGPath(ellipseIn: rect, transform: nil)
        mask.fillColor = NSColor.black.cgColor
        return mask
    }

    private func polar(_ center: CGPoint, _ radius: CGFloat, _ angle: CGFloat) -> CGPoint {
        CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
    }

    private func annularSector(_ c: CGPoint, inner: CGFloat, outer: CGFloat, from: CGFloat, to: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addArc(center: c, radius: outer, startAngle: from, endAngle: to, clockwise: false)
        path.addArc(center: c, radius: inner, startAngle: to, endAngle: from, clockwise: true)
        path.closeSubpath()
        return path
    }
}
