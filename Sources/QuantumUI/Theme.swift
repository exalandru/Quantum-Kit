// Extracted from QME @ c901c8c (Sources/QMEApp/Theme.swift) and QVU @ 6484e67 (src/app/Sources/QVU/Theme.swift)
import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255, opacity: opacity)
    }
}

/// Design tokens shared by the Quantum apps. Mirrored 1:1 by `Resources/tokens.css`.
public enum Theme {
    public static let bg = Color(hex: 0x0d1117)
    public static let panel = Color(hex: 0x151b24)
    public static let raised = Color(hex: 0x1c242f)
    public static let sunken = Color(hex: 0x10151c)
    public static let line = Color(hex: 0x232c3a)
    public static let lineSoft = Color(hex: 0x1a212b)
    public static let fieldset = Color(hex: 0x1b2330)
    public static let text = Color(hex: 0xe8edf5)
    public static let muted = Color(hex: 0x93a1b5)
    public static let faint = Color(hex: 0x5f6d80)
    public static let accent = Color(hex: 0x5eb8ff)
    public static let accentLine = Color(hex: 0x1d6fb8)
    public static let live = Color(hex: 0x4ade80)
    public static let warn = Color(hex: 0xfbbf24)
    public static let down = Color(hex: 0xf87171)
    public static let liveTint = Color(hex: 0x4ade80, opacity: 0.15)
    public static let warnTint = Color(hex: 0xfacc15, opacity: 0.15)
    public static let downTint = Color(hex: 0xf87171, opacity: 0.15)
    public static let accentTint = Color(hex: 0x5eb8ff, opacity: 0.16)
    public static let overlayDark = Color(hex: 0x0d1117, opacity: 0.72)
    public static let shade = Color(hex: 0x0d1117, opacity: 0.45)
    /// Sheet backdrop (rgba(5,7,10,.55) + blur 3px).
    public static let sheetBackdrop = Color(hex: 0x05070a, opacity: 0.55)
    public static let sheetBackdropBlur: CGFloat = 3
    /// The cut-away part of a filmstrip.
    public static let mask = Color(hex: 0x05070a, opacity: 0.68)
    public static let onAccent = Color(hex: 0x06121f)
    public static let window = Color(hex: 0x05070a)
    public static let windowBorder = Color(hex: 0x2a3342)

    // Per-app colours of the suite (storage bar, legend). Mirrored by `--c-*` in tokens.css.
    public static let suiteQIS = Color(hex: 0x5eb8ff)
    public static let suiteQVU = Color(hex: 0xa78bfa)
    public static let suiteQIU = Color(hex: 0x2dd4bf)
    public static let suiteQFM = Color(hex: 0xf472b6)
    public static let suiteQMC = Color(hex: 0xfbbf24)
    public static let suiteQME = Color(hex: 0x93a1b5)
    public static let suiteShared = Color(hex: 0x4ade80)
    /// Colour of an app (`qis`, `qvu`, …) or of `shared`; `Theme.faint` for an unknown id.
    public static func suite(_ id: String) -> Color {
        switch id {
        case "qis": return suiteQIS
        case "qvu": return suiteQVU
        case "qiu": return suiteQIU
        case "qfm": return suiteQFM
        case "qmc": return suiteQMC
        case "qme": return suiteQME
        case "shared": return suiteShared
        default: return faint
        }
    }

    // Spacing and radii.
    public static let s1: CGFloat = 6, s2: CGFloat = 10, s3: CGFloat = 16, s4: CGFloat = 24, s5: CGFloat = 36
    public static let radius: CGFloat = 8, radiusLg: CGFloat = 12, radiusXl: CGFloat = 18
    public static let radiusOverlay: CGFloat = 7, radiusDrop: CGFloat = 24, radiusSeg: CGFloat = 6

    // Size system: two control heights only.
    public static let hL: CGFloat = 32        // buttons, fields, pickers, segmented, toolbar icon buttons
    public static let hS: CGFloat = 28        // overlay icons, per-row hover actions
    public static let hTag: CGFloat = 22
    public static let iconL: CGFloat = 16
    public static let iconS: CGFloat = 14
    public static let controlH = hL

    // Component metrics.
    public static let progressH: CGFloat = 6
    public static let dotSize: CGFloat = 7
    public static let spinnerSize: CGFloat = 11

    public static func fontXS(_ w: Font.Weight = .regular) -> Font { .system(size: 12, weight: w) }
    public static func fontSM(_ w: Font.Weight = .regular) -> Font { .system(size: 13, weight: w) }
    public static func fontMD(_ w: Font.Weight = .regular) -> Font { .system(size: 14, weight: w) }
    public static func fontLG(_ w: Font.Weight = .semibold) -> Font { .system(size: 17, weight: w) }
    public static let fontJob = Font.system(size: 15, weight: .semibold)
    public static let fontBig = Font.system(size: 22, weight: .semibold)
    public static let mono = Font.system(size: 12, design: .monospaced)
    public static let monoSM = Font.system(size: 13, design: .monospaced)
    public static func icon(_ size: CGFloat, _ w: Font.Weight = .medium) -> Font { .system(size: size, weight: w) }
}

/// Access to the packaged web tokens.
public enum QuantumUIResources {
    /// URL of `tokens.css` inside the package resource bundle.
    public static var tokensCSSURL: URL? { Bundle.module.url(forResource: "tokens", withExtension: "css") }
}
