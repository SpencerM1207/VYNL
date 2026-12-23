import Foundation

/// The tuner themes: street-tuner car looks (neon underglow, flame jobs, candy paint, chrome,
/// subwoofers, carbon fiber) with original names and procedural art only. The six minimal
/// palettes live in `ThemePreset`.
enum ThemeCatalog {
    static func definition(for id: ThemeID) -> ThemeDefinition? {
        all.first { $0.id == id }
    }

    static let all: [ThemeDefinition] = [
        underglow, flameJob, candyImport, chromeNight, bassBoat, carbonDrift,
    ]

    /// Violet paint with green neon underneath.
    static let underglow = ThemeDefinition(
        id: .underglow,
        name: "Underglow",
        blurb: "Violet paint, green neon underneath.",
        accent: "#39FF88",
        background: "#0B0716",
        text: "#EDE9FF",
        palette: ThemePalette(
            accent2: "#B026FF",
            glow: "#39FF88",
            onAccent: "#0B0716",
            meter: ["#B026FF", "#39FF88"],
            backdrop: ["#1A0B33", "#0B0716"]
        ),
        displayFont: "AvenirNextCondensed-HeavyItalic",
        bodyFamily: "Avenir Next Condensed",
        monoFont: "Menlo",
        style: ThemeStyle(
            record: RecordStyle(body: .vinyl, finish: .black, decor: .none, rim: .neonDouble, grooveTint: 0.10),
            spectrum: .neonLine,
            curve: .neonTube,
            knob: .ring,
            background: .underglow,
            controls: .neon,
            seekBar: .gradient,
            progressRing: .neonDouble,
            border: .neon,
            flourish: .rimFlicker
        )
    )

    /// Hot-rod flames over gloss black.
    static let flameJob = ThemeDefinition(
        id: .flameJob,
        name: "Flame Job",
        blurb: "Hot-rod flames over gloss black.",
        accent: "#FF6A13",
        background: "#0D0A08",
        text: "#FFF4E6",
        palette: ThemePalette(
            accent2: "#FFD23F",
            glow: "#FF8A00",
            onAccent: "#1A0A00",
            meter: ["#E3170A", "#FF8A00", "#FFE45C"],
            backdrop: ["#1A0D06", "#0D0A08"],
            // Orange at the base, through yellow and white-hot, to blue on the tallest peaks.
            flameHeat: ["#FF5A0A", "#FF8A00", "#FFC23D", "#FFE9B0", "#7FBFFF", "#2F6BFF"]
        ),
        displayFont: "Phosphate-Solid",
        bodyFamily: "Futura",
        monoFont: "Menlo",
        style: ThemeStyle(
            record: RecordStyle(body: .vinyl, finish: .black, decor: .flames, rim: .glow),
            spectrum: .flameBars,
            curve: .glowLine,
            curveTint: .accent2,
            knob: .dot,
            knobTint: .accent2,
            background: .flameDecal,
            controls: .decal,
            seekBar: .gradient,
            progressRing: .gradient,
            border: .hairline,
            flourish: .flameFlare
        )
    )

    /// Candy-pink metallic paint, teal racing stripes, metal flake.
    static let candyImport = ThemeDefinition(
        id: .candyImport,
        name: "Candy Import",
        blurb: "Candy-pink metallic, teal stripes, metal flake.",
        accent: "#FF4FA3",
        background: "#1A0612",
        text: "#FFEAF4",
        palette: ThemePalette(
            accent2: "#36E2E0",
            glow: "#FF4FA3",
            onAccent: "#2A0018",
            recordBody: "#3A0A2A",
            meter: ["#FF4FA3", "#36E2E0"],
            backdrop: ["#3A0A2A", "#1A0612", "#0F0410"]
        ),
        displayFont: "Krungthep",
        bodyFamily: "Avenir Next",
        monoFont: nil,
        style: ThemeStyle(
            record: RecordStyle(body: .vinyl, finish: .candy, decor: .stripes, rim: .glow),
            spectrum: .ledSegments(pill: true, peakHold: false),
            curve: .neonTube,
            knob: .chrome,
            background: .candyStripes,
            controls: .gloss,
            seekBar: .gradient,
            progressRing: .gradient,
            border: .hairline,
            flourish: .sheenSweep
        )
    )

    /// Chrome wheels, black paint, ice-blue LEDs.
    static let chromeNight = ThemeDefinition(
        id: .chromeNight,
        name: "Chrome Night",
        blurb: "Chrome wheels, black paint, ice-blue LEDs.",
        accent: "#9FE8FF",
        background: "#07090C",
        text: "#F2F5F8",
        palette: ThemePalette(
            accent2: "#E6EBF0",
            onAccent: "#0A0D10",
            meter: ["#5FC8F0", "#9FE8FF", "#FFFFFF"],
            backdrop: ["#1B2027", "#07090C"],
            chrome: ["#F7F9FB", "#9AA4AE", "#DDE3E8", "#6B747D"]
        ),
        displayFont: "DINCondensed-Bold",
        bodyFamily: "Avenir Next",
        monoFont: "DINAlternate-Bold",
        style: ThemeStyle(
            record: RecordStyle(body: .hubcap, finish: .chrome, decor: .none, rim: .chrome),
            spectrum: .lightStrip,
            curve: .chromeWire,
            knob: .chrome,
            background: .chromeTrim,
            controls: .chrome,
            seekBar: .capsule,
            progressRing: .tach,
            border: .chrome,
            flourish: .burnout
        )
    )

    /// A trunk full of subwoofers: electric blue with magenta amp LEDs.
    static let bassBoat = ThemeDefinition(
        id: .bassBoat,
        name: "Bass Boat",
        blurb: "A trunk full of subwoofers, blue and magenta amp lights.",
        accent: "#2F7DFF",
        background: "#06080F",
        text: "#EEF2FF",
        palette: ThemePalette(
            accent2: "#FF2BD6",
            glow: "#2F7DFF",
            onAccent: "#050814",
            meter: ["#2F7DFF", "#8A5CFF", "#FF2BD6"],
            backdrop: ["#0E1530", "#06080F"]
        ),
        displayFont: "Impact",
        bodyFamily: "Avenir Next Condensed",
        monoFont: "Menlo",
        style: ThemeStyle(
            record: RecordStyle(body: .subwoofer, finish: .black, decor: .none, rim: .glow),
            spectrum: .mirrorBars,
            curve: .glowLine,
            knob: .led,
            background: .grille,
            controls: .neon,
            seekBar: .segmented,
            seekTint: .accent2,
            progressRing: .tach,
            border: .neon,
            flourish: .thump
        )
    )

    /// A carbon-fiber hood, acid-lime livery and checker flags.
    static let carbonDrift = ThemeDefinition(
        id: .carbonDrift,
        name: "Carbon Drift",
        blurb: "Carbon fiber, acid-lime livery, checker flags.",
        accent: "#D7FF1F",
        background: "#0E0F10",
        text: "#EDEFF0",
        palette: ThemePalette(
            accent2: "#FFFFFF",
            onAccent: "#0E0F10",
            meter: ["#3DFF6E", "#F5E21B", "#FF3B30"],
            backdrop: ["#16181A", "#0E0F10"]
        ),
        displayFont: "Futura-CondensedExtraBold",
        bodyFamily: "Avenir Next Condensed",
        monoFont: "Menlo",
        style: ThemeStyle(
            record: RecordStyle(body: .vinyl, finish: .carbon, decor: .checker, rim: .chrome),
            spectrum: .ledSegments(pill: false, peakHold: true),
            curve: .neonTube,
            knob: .led,
            background: .carbon,
            controls: .decal,
            seekBar: .segmented,
            progressRing: .tach,
            border: .hairline,
            decal: .roundel33,
            flourish: .checkerBlink
        )
    )
}
