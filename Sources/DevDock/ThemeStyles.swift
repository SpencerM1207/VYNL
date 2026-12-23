import AppKit
import SwiftUI

/// Which look VYNL wears. `.minimal` covers the six palettes (Mint, Tokyo Night, ...), which
/// render exactly as they always have; the rest are the tuner themes in `ThemeCatalog`.
enum ThemeID: String, CaseIterable {
    case minimal
    case underglow
    case flameJob = "flame-job"
    case candyImport = "candy-import"
    case chromeNight = "chrome-night"
    case bassBoat = "bass-boat"
    case carbonDrift = "carbon-drift"
}

/// How the record is built: its body, paint, decoration and rim.
struct RecordStyle: Equatable {
    enum Body: Equatable { case vinyl, hubcap, subwoofer }
    enum Finish: Equatable { case black, candy, carbon, chrome }
    enum Decor: Equatable { case none, flames, stripes, checker }
    enum Rim: Equatable { case glow, neonDouble, chrome }

    var body: Body = .vinyl
    var finish: Finish = .black
    var decor: Decor = .none
    var rim: Rim = .glow
    /// Tints the grooves with accent2 at this opacity instead of today's faint white.
    var grooveTint: Double?

    static let minimal = RecordStyle()
}

/// How the live spectrum behind the EQ is drawn (see `SpectrumRenderer`).
enum SpectrumStyle: Equatable {
    /// Today's soft filled glow.
    case glow
    case neonLine
    case ledSegments(pill: Bool, peakHold: Bool)
    case lightStrip
    case flameBars
    case mirrorBars
}

/// The EQ's response line.
enum CurveStyle: Equatable { case glowLine, neonTube, chromeWire }

/// The EQ's band knobs.
enum KnobStyle: Equatable { case dot, chrome, led, ring }

/// What sits behind the player's content.
enum BackgroundStyle: Equatable { case blurTint, underglow, flameDecal, candyStripes, chromeTrim, grille, carbon }

/// Tabs, chips and preset buttons.
enum ControlStyle: Equatable { case minimal, neon, chrome, gloss, decal }

enum SeekBarStyle: Equatable { case capsule, gradient, segmented }

/// The collapsed record's progress ring.
enum ProgressRingStyle: Equatable { case thin, neonDouble, gradient, tach }

/// The player's outline.
enum BorderStyle: Equatable { case hairline, neon, chrome }

enum DecalStyle: Equatable { case none, roundel33, checkerStrip }

/// Which theme color a styled part uses.
enum TintRole: Equatable { case accent, accent2 }

/// A one-shot Core Animation flourish when the song changes (at most 0.8 s, only when
/// decorative motion is allowed).
enum TrackFlourish: Equatable { case none, rimFlicker, flameFlare, sheenSweep, burnout, thump, checkerBlink }

/// Every visual choice a theme makes. The defaults are today's look, so `ThemeStyle()` is the
/// minimal style, and it's the only style the minimal palettes ever produce.
struct ThemeStyle: Equatable {
    var record: RecordStyle = .minimal
    var spectrum: SpectrumStyle = .glow
    var curve: CurveStyle = .glowLine
    var curveTint: TintRole = .accent
    var knob: KnobStyle = .dot
    var knobTint: TintRole = .accent
    var background: BackgroundStyle = .blurTint
    var controls: ControlStyle = .minimal
    var seekBar: SeekBarStyle = .capsule
    /// The lit color of a segmented seek bar.
    var seekTint: TintRole = .accent
    var progressRing: ProgressRingStyle = .thin
    var border: BorderStyle = .hairline
    var decal: DecalStyle = .none
    var flourish: TrackFlourish = .none

    static let minimal = ThemeStyle()

    var isMinimal: Bool { self == .minimal }
}

/// A tuner theme's colors beyond accent, background and text, as hex strings. A nil field
/// means "use today's literal" (see `DevDockTheme`).
struct ThemePalette: Equatable {
    var accent2: String?
    var glow: String?
    var onAccent: String?
    var surface: String?
    var recordBody: String?
    var meter: [String] = []
    var backdrop: [String] = []
    var chrome: [String] = []
    /// Flame colors from the base of the flame to the tallest tip. Empty uses `meter`.
    var flameHeat: [String] = []
}

/// One tuner theme: original names and procedural art only.
struct ThemeDefinition: Identifiable {
    let id: ThemeID
    let name: String
    let blurb: String
    let accent: String
    let background: String
    let text: String
    let palette: ThemePalette
    /// PostScript name of the face for titles, tabs and headers.
    let displayFont: String
    /// Font family for body text when the font setting is "theme".
    let bodyFamily: String
    /// PostScript or family name for times and labels; nil means the system monospaced font.
    let monoFont: String?
    let style: ThemeStyle

    /// The theme exactly as designed (ignoring any color tweaks), for the picker's cards.
    func previewTheme() -> DevDockTheme {
        DevDockTheme(definition: self, accentHex: accent, backgroundHex: background, textHex: text, fontChoice: "theme")
    }
}

/// Everything the record needs from the theme, in a form that's cheap to compare, so
/// `RecordLayerView` only rebuilds when something really changed.
struct RecordLook: Equatable {
    var style: RecordStyle
    var flourish: TrackFlourish
    var accentHex: String
    var accent2Hex: String
    var glowHex: String
    var recordBodyHex: String?
    var meterHex: [String]
    var chromeHex: [String]

    var isMinimal: Bool { style == .minimal }
}

/// Decorative motion (breathing glows, flourishes, audio-reactive touches) runs only when
/// neither Reduce Motion nor Low Power Mode is on. Reduce Motion alone stops the record's spin.
enum MotionPolicy {
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    static var decorativeAllowed: Bool { !reduceMotion && !lowPower }
}

/// Publishes `MotionPolicy` changes so SwiftUI views can start or stop decorative motion.
/// Main thread only.
final class MotionMonitor: ObservableObject {
    static let shared = MotionMonitor()

    @Published private(set) var decorativeAllowed = MotionPolicy.decorativeAllowed
    @Published private(set) var reduceMotion = MotionPolicy.reduceMotion

    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    private init() {
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.refresh() }))
        let center = NotificationCenter.default
        observers.append((center, center.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.refresh() }))
    }

    private func refresh() {
        let allowed = MotionPolicy.decorativeAllowed
        let reduce = MotionPolicy.reduceMotion
        if allowed != decorativeAllowed { decorativeAllowed = allowed }
        if reduce != reduceMotion { reduceMotion = reduce }
    }
}

/// Font names checked once each, so a missing face falls back to the system font instead of
/// showing missing glyphs.
enum FontResolver {
    private static var cache: [String: Bool] = [:]
    private static let lock = NSLock()

    static func isAvailable(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let known = cache[name] { return known }
        let found = NSFont(name: name, size: 12) != nil
        cache[name] = found
        return found
    }
}
