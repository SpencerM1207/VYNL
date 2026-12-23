import AppKit
import Combine
import QuartzCore
import SwiftUI

/// A vinyl record with the album art as its label. The spin is a Core Animation layer
/// animation, so the GPU does the work and SwiftUI doesn't redraw every frame. Tuner themes
/// swap the body (hubcap, subwoofer), paint, decoration and rim (see RecordStyles.swift).
struct RecordView: NSViewRepresentable {
    var artwork: NSImage?
    var artworkKey: Int
    var isSpinning: Bool
    var look: RecordLook
    /// Title + artist + source. A change plays the theme's track-change flourish.
    var songID: String?
    /// The live spectrum, so a subwoofer can thump with the bass. Only passed while expanded
    /// and decorative motion is allowed.
    var spectrum: SpectrumAnalyzer?

    func makeNSView(context: Context) -> RecordLayerView {
        RecordLayerView(frame: .zero)
    }

    func updateNSView(_ view: RecordLayerView, context: Context) {
        view.setArtwork(artwork, key: artworkKey)
        view.apply(look)
        view.setSpinning(isSpinning)
        view.noteSong(songID)
        view.setSpectrum(look.style.body == .subwoofer ? spectrum : nil)
    }
}

/// A song's identity for flourishes: not the artwork key, which changes again when the
/// artwork arrives.
func songIdentity(_ info: NowPlayingInfo?) -> String? {
    guard let info else { return nil }
    return info.title + "\u{1F}" + info.artist + "\u{1F}" + info.sourceBundleID
}

final class RecordLayerView: NSView {
    /// 33⅓ rpm.
    private static let secondsPerTurn: Double = 1.8
    private static let spinUpDuration: Double = 0.6
    private static let coastDuration: Double = 0.9
    private static var angularSpeed: Double { 2 * Double.pi / secondsPerTurn }

    /// Scales the whole record (the subwoofer's thump); identity otherwise.
    let pulseLayer = CALayer()

    // Rotating parts.
    let spinLayer = CALayer()
    let discLayer = CAShapeLayer()
    /// Tuner paint under the grooves: candy, carbon, a hubcap's chrome face, a cone.
    let finishLayer = CALayer()
    let grooveLayer = CAShapeLayer()
    /// Tuner paint and decoration that turns with the disc, under the label.
    let decorSpinLayer = CALayer()
    let labelLayer = CALayer()
    let labelMarkLayer = CALayer() // shows the spin when there's no artwork

    // Fixed parts drawn over the spinning disc.
    let sheenLayer = CAGradientLayer()
    let sheenMask = CAShapeLayer()
    let holeLayer = CAShapeLayer()
    let rimLayer = CAShapeLayer()
    /// Tuner parts that stay put: extra rims, bolts.
    let decorFixedLayer = CALayer()

    /// Layers a flourish animates, set while building decorations.
    var flameLayer: CALayer?
    var checkerLayer: CALayer?

    private var artworkKey = Int.min
    private(set) var look = RecordLook(
        style: .minimal,
        flourish: .none,
        accentHex: "",
        accent2Hex: "",
        glowHex: "",
        recordBodyHex: nil,
        meterHex: [],
        chromeHex: []
    )
    private var builtSide: CGFloat = 0
    private var requestedSpin = false
    private var spinning = false
    private var transitionToken = 0
    private var songID: String?
    private weak var spectrum: SpectrumAnalyzer?
    private var spectrumSink: AnyCancellable?
    private var followingBass = false
    private var motionSink: AnyCancellable?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setUpLayers()
        // Reduce Motion (and Low Power Mode) can change while the record is on screen.
        let motion = MotionMonitor.shared
        motionSink = motion.$reduceMotion.dropFirst().map { _ in () }
            .merge(with: motion.$decorativeAllowed.dropFirst().map { _ in () })
            .sink { [weak self] in
                DispatchQueue.main.async { self?.motionChanged() }
            }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Clicks go to whatever is underneath (the panel handles record clicks itself).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layoutLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyContentsScale()
    }

    func setArtwork(_ image: NSImage?, key: Int) {
        guard key != artworkKey else { return }
        artworkKey = key
        let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.25
        labelLayer.add(fade, forKey: "artwork")
        labelLayer.contents = cgImage
        labelMarkLayer.isHidden = cgImage != nil
    }

    /// Restyles the record. Does nothing when the look is unchanged; otherwise recolors the base
    /// layers and rebuilds only the decoration sublayers.
    func apply(_ newLook: RecordLook) {
        guard newLook != look else { return }
        let bodyChanged = newLook.style.body != look.style.body
        look = newLook
        if bodyChanged {
            // The subwoofer thumps instead of turning: reset and restart the motion.
            spinLayer.removeAllAnimations()
            pulseLayer.removeAllAnimations()
            setModelAngle(0)
            setPulseScale(1)
            spinning = false
        }
        builtSide = 0
        layoutLayers()
        if bodyChanged {
            setSpinning(requestedSpin)
        }
    }

    func setSpinning(_ shouldSpin: Bool) {
        requestedSpin = shouldSpin
        let target = shouldSpin && !MotionPolicy.reduceMotion
        guard target != spinning else { return }
        spinning = target
        transitionToken += 1
        let token = transitionToken

        if look.style.body == .subwoofer {
            setThumping(target)
            return
        }

        let angle = currentAngle()
        spinLayer.removeAnimation(forKey: "spin")
        setModelAngle(angle)

        // Negative angles turn clockwise, like a real turntable seen from above.
        if target {
            // Spin up with a quadratic ease-in, ending at exactly 33⅓ rpm.
            let end = angle - Self.angularSpeed * Self.spinUpDuration / 2
            CATransaction.begin()
            // Core Animation runs completion blocks on the main thread.
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.transitionToken == token else { return }
                    self.startSteadySpin(from: end)
                }
            }
            let ramp = CABasicAnimation(keyPath: "transform.rotation.z")
            ramp.fromValue = angle
            ramp.toValue = end
            ramp.duration = Self.spinUpDuration
            ramp.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 0, 0.67, 0.33)
            setModelAngle(end)
            spinLayer.add(ramp, forKey: "spin")
            CATransaction.commit()
        } else {
            // Coast to a stop with a quadratic ease-out that starts at full speed.
            let end = angle - Self.angularSpeed * Self.coastDuration / 2
            let coast = CABasicAnimation(keyPath: "transform.rotation.z")
            coast.fromValue = angle
            coast.toValue = end
            coast.duration = Self.coastDuration
            coast.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 0.67, 0.67, 1)
            setModelAngle(end)
            spinLayer.add(coast, forKey: "spin")
        }
    }

    /// Plays the theme's flourish when the song changes (not on the first song, and only when
    /// decorative motion is allowed).
    func noteSong(_ id: String?) {
        guard id != songID else { return }
        let previous = songID
        songID = id
        guard previous != nil, id != nil, window?.isVisible == true, MotionPolicy.decorativeAllowed else { return }
        playFlourish(look.flourish)
    }

    /// Follows the bass with one scale write per spectrum frame; at rest the thump returns.
    func setSpectrum(_ analyzer: SpectrumAnalyzer?) {
        guard analyzer !== spectrum || (analyzer != nil) != (spectrumSink != nil) else { return }
        spectrum = analyzer
        spectrumSink = nil
        if followingBass {
            followingBass = false
            setPulseScale(1)
            if spinning, look.style.body == .subwoofer {
                setThumping(true)
            }
        }
        guard let analyzer else { return }
        spectrumSink = analyzer.$frame.sink { [weak self] frame in
            self?.followBass(frame)
        }
    }

    // MARK: - Private

    private func motionChanged() {
        setSpinning(requestedSpin)
    }

    private func followBass(_ frame: SpectrumFrame) {
        let count = min(5, frame.levels.count)
        guard count > 0 else { return }
        var sum: Float = 0
        for i in 0..<count { sum += frame.levels[i] }
        if sum == 0 {
            if followingBass {
                followingBass = false
                setPulseScale(1)
                if spinning { setThumping(true) }
            }
            return
        }
        if !followingBass {
            followingBass = true
            pulseLayer.removeAnimation(forKey: "thump")
        }
        setPulseScale(1 + 0.04 * CGFloat(sum / Float(count)))
    }

    private func setThumping(_ on: Bool) {
        if on && !followingBass {
            let thump = CABasicAnimation(keyPath: "transform.scale")
            thump.fromValue = 1.0
            thump.toValue = 1.015
            thump.duration = 0.45
            thump.autoreverses = true
            thump.repeatCount = .infinity
            thump.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulseLayer.add(thump, forKey: "thump")
        } else if !on {
            pulseLayer.removeAnimation(forKey: "thump")
        }
    }

    private func setPulseScale(_ scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulseLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }

    private func startSteadySpin(from angle: Double) {
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = angle
        spin.toValue = angle - 2 * Double.pi
        spin.duration = Self.secondsPerTurn
        spin.repeatCount = .infinity
        setModelAngle(angle)
        spinLayer.add(spin, forKey: "spin")
    }

    private func currentAngle() -> Double {
        let source = spinLayer.presentation() ?? spinLayer
        return (source.value(forKeyPath: "transform.rotation.z") as? NSNumber)?.doubleValue ?? 0
    }

    private func setModelAngle(_ angle: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinLayer.setValue(angle, forKeyPath: "transform.rotation.z")
        CATransaction.commit()
    }

    private func applyContentsScale() {
        let scale = window?.backingScaleFactor ?? 2
        var stack: [CALayer] = [pulseLayer]
        while let layer = stack.popLast() {
            layer.contentsScale = scale
            if let mask = layer.mask { stack.append(mask) }
            stack.append(contentsOf: layer.sublayers ?? [])
        }
    }

    private func setUpLayers() {
        guard let root = layer else { return }
        root.masksToBounds = false

        grooveLayer.fillColor = nil
        labelLayer.contentsGravity = .resizeAspectFill
        labelLayer.masksToBounds = true

        spinLayer.addSublayer(discLayer)
        spinLayer.addSublayer(finishLayer)
        spinLayer.addSublayer(grooveLayer)
        spinLayer.addSublayer(decorSpinLayer)
        spinLayer.addSublayer(labelLayer)
        spinLayer.addSublayer(labelMarkLayer)

        // A light reflection that stays put while the disc turns underneath it.
        sheenLayer.type = .conic
        sheenLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        sheenLayer.endPoint = CGPoint(x: 0.5, y: 1)
        sheenLayer.mask = sheenMask

        rimLayer.fillColor = nil

        pulseLayer.addSublayer(spinLayer)
        pulseLayer.addSublayer(sheenLayer)
        pulseLayer.addSublayer(holeLayer)
        pulseLayer.addSublayer(rimLayer)
        pulseLayer.addSublayer(decorFixedLayer)
        root.addSublayer(pulseLayer)

        applyMinimalBase(accent: DevDockTheme.standard.accentNS)
    }

    /// The minimal record's literals, exactly as they always were.
    func applyMinimalBase(accent: NSColor) {
        discLayer.fillColor = NSColor(white: 0.06, alpha: 1).cgColor
        grooveLayer.strokeColor = NSColor(white: 1, alpha: 0.07).cgColor
        grooveLayer.lineWidth = 0.5
        labelLayer.backgroundColor = accent.withAlphaComponent(0.8).cgColor
        labelMarkLayer.backgroundColor = NSColor(white: 1, alpha: 0.85).cgColor

        let clear = NSColor(white: 1, alpha: 0).cgColor
        sheenLayer.colors = [
            clear,
            NSColor(white: 1, alpha: 0.13).cgColor,
            clear,
            clear,
            NSColor(white: 1, alpha: 0.09).cgColor,
            clear,
        ]
        sheenLayer.locations = [0, 0.1, 0.22, 0.5, 0.6, 0.72]
        sheenLayer.isHidden = false

        holeLayer.fillColor = NSColor.black.cgColor
        holeLayer.strokeColor = NSColor(white: 1, alpha: 0.25).cgColor
        holeLayer.lineWidth = 0.5

        rimLayer.strokeColor = accent.withAlphaComponent(0.55).cgColor
        rimLayer.lineWidth = 1
        rimLayer.shadowColor = accent.cgColor
        rimLayer.shadowOpacity = 0.75
        rimLayer.shadowRadius = 5
        rimLayer.shadowOffset = .zero
        rimLayer.isHidden = false
    }

    private func layoutLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let rect = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        let local = CGRect(origin: .zero, size: rect.size)

        // Bounds and position, not frame, because pulseLayer and spinLayer carry transforms.
        pulseLayer.bounds = local
        pulseLayer.position = CGPoint(x: rect.midX, y: rect.midY)
        spinLayer.bounds = local
        spinLayer.position = CGPoint(x: local.midX, y: local.midY)

        discLayer.frame = local
        discLayer.path = CGPath(ellipseIn: local, transform: nil)
        finishLayer.frame = local
        grooveLayer.frame = local
        decorSpinLayer.frame = local

        let labelSide = side * labelFraction
        labelLayer.frame = CGRect(x: local.midX - labelSide / 2, y: local.midY - labelSide / 2, width: labelSide, height: labelSide)
        labelLayer.cornerRadius = labelSide / 2

        let mark = max(2, side * 0.04)
        labelMarkLayer.frame = CGRect(x: local.midX - mark / 2, y: local.midY + labelSide * 0.28, width: mark, height: mark)
        labelMarkLayer.cornerRadius = mark / 2

        sheenLayer.bounds = local
        sheenLayer.position = CGPoint(x: local.midX, y: local.midY)
        sheenMask.frame = local
        sheenMask.path = CGPath(ellipseIn: local, transform: nil)

        let hole = max(3, side * 0.05)
        holeLayer.frame = local
        holeLayer.path = CGPath(ellipseIn: CGRect(x: side / 2 - hole / 2, y: side / 2 - hole / 2, width: hole, height: hole), transform: nil)

        rimLayer.frame = local
        rimLayer.path = CGPath(ellipseIn: local.insetBy(dx: 0.5, dy: 0.5), transform: nil)
        decorFixedLayer.frame = local

        // Paint and decorations depend on the size, so rebuild them when it changes.
        if side != builtSide {
            builtSide = side
            if look.isMinimal {
                let accent = HexColor.nsColor(look.accentHex) ?? DevDockTheme.standard.accentNS
                applyMinimalBase(accent: accent)
                grooveLayer.path = Self.groovePath(in: local)
                clearDecorations()
            } else {
                buildTunerRecord(side: side, local: local)
            }
            applyContentsScale()
        }
    }

    /// How much of the record the label covers.
    private var labelFraction: CGFloat {
        switch look.style.body {
        case .vinyl: return 0.42
        case .hubcap: return 0.30
        case .subwoofer: return 0.34
        }
    }

    func clearDecorations() {
        finishLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        decorSpinLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        decorFixedLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        flameLayer = nil
        checkerLayer = nil
    }

    static func groovePath(in rect: CGRect, sparse: Bool = false) -> CGPath {
        let path = CGMutablePath()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = rect.width * 0.47
        var step = max(1.2, rect.width * 0.022)
        if sparse { step *= 2 }
        var radius = rect.width * 0.24
        while radius < outer {
            path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            radius += step
        }
        return path
    }
}
