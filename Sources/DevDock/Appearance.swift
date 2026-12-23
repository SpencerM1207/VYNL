import AppKit
import Combine
import SwiftUI

/// "#8fdbc9", "8FDBC9" or "#8fd" → "#8FDBC9"; nil when it isn't a hex color.
enum HexColor {
    static func normalize(_ text: String) -> String? {
        var digits = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if digits.hasPrefix("#") {
            digits.removeFirst()
        }
        if digits.count == 3 {
            digits = digits.map { "\($0)\($0)" }.joined()
        }
        guard digits.count == 6, digits.allSatisfy({ $0.isHexDigit }) else { return nil }
        return "#" + digits
    }

    static func components(_ text: String) -> (red: Double, green: Double, blue: Double)? {
        guard let hex = normalize(text), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return (
            Double((value >> 16) & 0xFF) / 255,
            Double((value >> 8) & 0xFF) / 255,
            Double(value & 0xFF) / 255
        )
    }

    static func color(_ text: String) -> Color? {
        components(text).map { Color(.sRGB, red: $0.red, green: $0.green, blue: $0.blue, opacity: 1) }
    }

    static func nsColor(_ text: String) -> NSColor? {
        components(text).map { NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: 1) }
    }
}

/// Colors and font for every view, passed down through the SwiftUI environment so a change in
/// the Appearance tab restyles everything at once. For the minimal palettes every token below
/// equals the literal it replaced, so they look exactly as before.
struct DevDockTheme: Equatable {
    var accentHex: String
    var accent: Color
    var background: Color
    var text: Color
    /// "theme", "system", "rounded", "serif", "monospaced", or an installed font family name.
    var fontChoice: String

    /// Which theme this is. `.minimal` for the six palettes.
    var id: ThemeID = .minimal
    /// Every styling choice; `.minimal` for the palettes.
    var style: ThemeStyle = .minimal
    /// The tuner themes' second color (stripes, rims, peaks). The accent for minimal.
    var accent2: Color
    /// Glows and halos. The accent for minimal.
    var glow: Color
    /// Text and marks drawn on an accent fill. Black for minimal.
    var onAccent: Color = .black
    /// The color faint washes are made of (tracks, idle buttons). White for minimal.
    var surfaceBase: Color = .white
    /// Level-meter colors, low to high.
    var meter: [Color]
    /// The backdrop gradient's stops.
    var backdrop: [Color]
    /// Chrome highlights and shadows, light to dark.
    var chrome: [Color]
    /// Flame-spectrum colors from base to the tallest tip; empty means `meter`.
    var flameHeat: [Color] = []
    /// PostScript name of the display face; nil uses `font()`.
    var displayFontName: String?
    /// Body family and mono face for the "theme" font setting; nil uses the system fonts.
    var bodyFamily: String?
    var monoFontName: String?

    // Hex forms for the record, which draws with Core Animation.
    private var accent2Hex: String
    private var glowHex: String
    private var recordBodyHex: String?
    private var meterHex: [String]
    private var chromeHex: [String]

    static let defaultChromeHex = ["#F7F9FB", "#9AA4AE", "#DDE3E8", "#6B747D"]

    static let standard = DevDockTheme(
        accentHex: AppearanceSettings.defaultAccent,
        backgroundHex: AppearanceSettings.defaultBackground,
        textHex: AppearanceSettings.defaultText,
        fontChoice: "system"
    )

    /// A minimal palette.
    init(accentHex: String, backgroundHex: String, textHex: String, fontChoice: String) {
        let accentNormalized = HexColor.normalize(accentHex) ?? AppearanceSettings.defaultAccent
        self.accentHex = accentNormalized
        accent = HexColor.color(accentHex) ?? HexColor.color(AppearanceSettings.defaultAccent)!
        background = HexColor.color(backgroundHex) ?? HexColor.color(AppearanceSettings.defaultBackground)!
        text = HexColor.color(textHex) ?? .white
        self.fontChoice = fontChoice
        accent2 = accent
        glow = accent
        meter = [accent]
        backdrop = [background]
        chrome = Self.defaultChromeHex.compactMap(HexColor.color)
        accent2Hex = accentNormalized
        glowHex = accentNormalized
        meterHex = [accentNormalized]
        chromeHex = Self.defaultChromeHex
    }

    /// A tuner theme, with the user's accent, background and text (which start as the theme's own).
    init(definition: ThemeDefinition, accentHex: String, backgroundHex: String, textHex: String, fontChoice: String) {
        self.init(accentHex: accentHex, backgroundHex: backgroundHex, textHex: textHex, fontChoice: fontChoice)
        let palette = definition.palette
        id = definition.id
        style = definition.style
        if let hex = palette.accent2.flatMap(HexColor.normalize) {
            accent2Hex = hex
            accent2 = HexColor.color(hex) ?? accent
        }
        if let hex = palette.glow.flatMap(HexColor.normalize) {
            glowHex = hex
            glow = HexColor.color(hex) ?? accent
        }
        if let color = palette.onAccent.flatMap(HexColor.color) {
            onAccent = color
        }
        if let color = palette.surface.flatMap(HexColor.color) {
            surfaceBase = color
        }
        recordBodyHex = palette.recordBody.flatMap(HexColor.normalize)
        let meterNormalized = palette.meter.compactMap(HexColor.normalize)
        if !meterNormalized.isEmpty {
            meterHex = meterNormalized
            meter = meterNormalized.compactMap(HexColor.color)
        }
        let backdropColors = palette.backdrop.compactMap(HexColor.color)
        if !backdropColors.isEmpty {
            backdrop = backdropColors
        }
        let chromeNormalized = palette.chrome.compactMap(HexColor.normalize)
        if !chromeNormalized.isEmpty {
            chromeHex = chromeNormalized
            chrome = chromeNormalized.compactMap(HexColor.color)
        }
        flameHeat = palette.flameHeat.compactMap(HexColor.color)
        displayFontName = FontResolver.isAvailable(definition.displayFont) ? definition.displayFont : nil
        bodyFamily = FontResolver.isAvailable(definition.bodyFamily) ? definition.bodyFamily : nil
        monoFontName = definition.monoFont.flatMap { FontResolver.isAvailable($0) ? $0 : nil }
    }

    var textPrimary: Color { text.opacity(0.92) }
    var textSecondary: Color { text.opacity(0.55) }

    /// A faint wash: `Color.white.opacity(o)` for minimal.
    func surface(_ opacity: Double) -> Color { surfaceBase.opacity(opacity) }

    /// Warnings and invalid input.
    var warning: Color { Color.orange }

    var isMinimal: Bool { id == .minimal }

    /// The color a style part asks for.
    func tint(_ role: TintRole) -> Color {
        switch role {
        case .accent: return accent
        case .accent2: return accent2
        }
    }

    var accentNS: NSColor {
        HexColor.nsColor(accentHex) ?? HexColor.nsColor(AppearanceSettings.defaultAccent)!
    }

    /// What the record draws.
    var recordLook: RecordLook {
        RecordLook(
            style: style.record,
            flourish: style.flourish,
            accentHex: accentHex,
            accent2Hex: accent2Hex,
            glowHex: glowHex,
            recordBodyHex: recordBodyHex,
            meterHex: meterHex,
            chromeHex: chromeHex
        )
    }

    func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        switch fontChoice {
        case "system": return .system(size: size, weight: weight)
        case "rounded": return .system(size: size, weight: weight, design: .rounded)
        case "serif": return .system(size: size, weight: weight, design: .serif)
        case "monospaced": return .system(size: size, weight: weight, design: .monospaced)
        case "theme":
            // The tuner theme's body family; the system font for minimal or a missing family.
            if let bodyFamily {
                return Font.custom(bodyFamily, size: size).weight(weight)
            }
            return .system(size: size, weight: weight)
        default: return Font.custom(fontChoice, size: size).weight(weight)
        }
    }

    /// For times and band labels. A chosen font family is used as is (Nerd Fonts are usually
    /// monospaced already); the built-in choices fall back to the system monospaced font.
    func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        switch fontChoice {
        case "system", "rounded", "serif", "monospaced":
            return .system(size: size, weight: weight, design: .monospaced)
        case "theme":
            if let monoFontName {
                return Font.custom(monoFontName, size: size).weight(weight)
            }
            return .system(size: size, weight: weight, design: .monospaced)
        default:
            return Font.custom(fontChoice, size: size).weight(weight)
        }
    }

    /// Titles, tabs and headers: the theme's display face, or exactly `font()` for minimal (and
    /// when the face isn't installed). Display faces carry their own weight.
    func display(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        if let displayFontName {
            return Font.custom(displayFontName, size: size)
        }
        return font(size, weight)
    }
}

private struct ThemeKey: EnvironmentKey {
    static var defaultValue: DevDockTheme { .standard }
}

extension EnvironmentValues {
    var theme: DevDockTheme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

/// Wraps a panel's root view and keeps its theme in step with the settings.
struct ThemedRoot<Content: View>: View {
    @ObservedObject var appearance: AppearanceSettings
    let content: Content

    var body: some View {
        content.environment(\.theme, appearance.theme)
    }
}

/// A ready-made palette for the Appearance tab.
struct ThemePreset: Identifiable {
    let name: String
    let accent: String
    let background: String
    let text: String
    var id: String { name }

    static let all: [ThemePreset] = [
        ThemePreset(name: "Mint", accent: "#8FDBC9", background: "#090F11", text: "#FFFFFF"),
        ThemePreset(name: "Tokyo Night", accent: "#7AA2F7", background: "#1A1B26", text: "#C0CAF5"),
        ThemePreset(name: "Catppuccin", accent: "#CBA6F7", background: "#1E1E2E", text: "#CDD6F4"),
        ThemePreset(name: "Rosé Pine", accent: "#EBBCBA", background: "#191724", text: "#E0DEF4"),
        ThemePreset(name: "Gruvbox", accent: "#FABD2F", background: "#282828", text: "#EBDBB2"),
        ThemePreset(name: "Nord", accent: "#88C0D0", background: "#2E3440", text: "#ECEFF4"),
    ]
}

/// Everything in the Appearance tab, saved in UserDefaults. Main thread only.
final class AppearanceSettings: ObservableObject {
    static let defaultAccent = "#8FDBC9"
    static let defaultBackground = "#090F11"
    static let defaultText = "#FFFFFF"
    static let defaultBackgroundOpacity = 0.78

    /// No blur and no tint: the player floats straight over the wallpaper.
    @Published var clearBackground: Bool {
        didSet { save(clearBackground, Keys.clear) }
    }
    /// Strength of the background tint over the blur, 0...1.
    @Published var backgroundOpacity: Double {
        didSet { save(backgroundOpacity, Keys.backgroundOpacity) }
    }
    /// How solid the collapsed record looks, 0.2...1.
    @Published var recordOpacity: Double {
        didSet { save(recordOpacity, Keys.recordOpacity) }
    }
    @Published var fontChoice: String {
        didSet { save(fontChoice, Keys.font) }
    }
    @Published var accentHex: String {
        didSet { save(accentHex, Keys.accent) }
    }
    @Published var backgroundHex: String {
        didSet { save(backgroundHex, Keys.background) }
    }
    @Published var textHex: String {
        didSet { save(textHex, Keys.text) }
    }
    /// The theme: `.minimal` (the palettes) or one of the tuner themes.
    @Published var themeID: ThemeID {
        didSet { save(themeID.rawValue, Keys.themeID) }
    }

    private enum Keys {
        static let clear = "appearance.clearBackground"
        static let backgroundOpacity = "appearance.backgroundOpacity"
        static let recordOpacity = "appearance.recordOpacity"
        static let font = "appearance.font"
        static let accent = "appearance.accent"
        static let background = "appearance.background"
        static let text = "appearance.text"
        static let themeID = "appearance.themeID"
    }

    init() {
        let defaults = UserDefaults.standard
        clearBackground = defaults.bool(forKey: Keys.clear)
        backgroundOpacity = defaults.object(forKey: Keys.backgroundOpacity) as? Double ?? Self.defaultBackgroundOpacity
        recordOpacity = defaults.object(forKey: Keys.recordOpacity) as? Double ?? 1
        fontChoice = defaults.string(forKey: Keys.font) ?? "system"
        accentHex = defaults.string(forKey: Keys.accent).flatMap(HexColor.normalize) ?? Self.defaultAccent
        backgroundHex = defaults.string(forKey: Keys.background).flatMap(HexColor.normalize) ?? Self.defaultBackground
        textHex = defaults.string(forKey: Keys.text).flatMap(HexColor.normalize) ?? Self.defaultText
        // Missing or unknown means minimal.
        themeID = defaults.string(forKey: Keys.themeID).flatMap(ThemeID.init(rawValue:)) ?? .minimal
    }

    /// The tuner theme in effect, if any.
    var themeDefinition: ThemeDefinition? {
        ThemeCatalog.definition(for: themeID)
    }

    var theme: DevDockTheme {
        if let definition = themeDefinition {
            return DevDockTheme(
                definition: definition,
                accentHex: accentHex,
                backgroundHex: backgroundHex,
                textHex: textHex,
                fontChoice: fontChoice
            )
        }
        return DevDockTheme(accentHex: accentHex, backgroundHex: backgroundHex, textHex: textHex, fontChoice: fontChoice)
    }

    /// A minimal palette. Leaves a tuner theme, so the "theme" font goes back to "system".
    func apply(_ preset: ThemePreset) {
        themeID = .minimal
        accentHex = preset.accent
        backgroundHex = preset.background
        textHex = preset.text
        if fontChoice == "theme" {
            fontChoice = "system"
        }
    }

    /// A tuner theme. Its colors go into the usual hex keys, so the Colors section still
    /// fine-tunes them. The system font becomes the theme's font; a font Spencer picked stays.
    /// Opacities are never touched.
    func apply(_ definition: ThemeDefinition) {
        themeID = definition.id
        accentHex = definition.accent
        backgroundHex = definition.background
        textHex = definition.text
        if fontChoice == "system" {
            fontChoice = "theme"
        }
    }

    /// True when the colors no longer match the theme's own (drives "Reset to theme colors").
    func isModified(_ definition: ThemeDefinition) -> Bool {
        HexColor.normalize(accentHex) != HexColor.normalize(definition.accent)
            || HexColor.normalize(backgroundHex) != HexColor.normalize(definition.background)
            || HexColor.normalize(textHex) != HexColor.normalize(definition.text)
    }

    func resetColors(to definition: ThemeDefinition) {
        accentHex = definition.accent
        backgroundHex = definition.background
        textHex = definition.text
    }

    func restoreDefaults() {
        clearBackground = false
        backgroundOpacity = Self.defaultBackgroundOpacity
        recordOpacity = 1
        fontChoice = "system"
        apply(ThemePreset.all[0])
    }

    private func save(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }
}
