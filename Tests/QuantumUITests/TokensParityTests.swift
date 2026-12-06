import Testing
import SwiftUI
import AppKit
import Foundation
import QuantumUI

struct TokensParityTests {
    /// css custom property name (without `--`) -> Theme colour.
    static let colors: [String: Color] = [
        "bg": Theme.bg, "panel": Theme.panel, "raised": Theme.raised, "sunken": Theme.sunken,
        "line": Theme.line, "line-soft": Theme.lineSoft, "fieldset": Theme.fieldset,
        "text": Theme.text, "muted": Theme.muted, "faint": Theme.faint,
        "accent": Theme.accent, "accent-line": Theme.accentLine,
        "live": Theme.live, "warn": Theme.warn, "down": Theme.down,
        "live-tint": Theme.liveTint, "warn-tint": Theme.warnTint, "down-tint": Theme.downTint,
        "accent-tint": Theme.accentTint, "overlay-dark": Theme.overlayDark, "shade": Theme.shade,
        "sheet-backdrop": Theme.sheetBackdrop, "mask": Theme.mask, "on-accent": Theme.onAccent,
        "window": Theme.window, "window-border": Theme.windowBorder,
        "c-qis": Theme.suite("qis"), "c-qvu": Theme.suite("qvu"), "c-qiu": Theme.suite("qiu"),
        "c-qfm": Theme.suite("qfm"), "c-qmc": Theme.suite("qmc"), "c-qme": Theme.suite("qme"),
        "c-shared": Theme.suite("shared"),
    ]
    static let sizes: [String: CGFloat] = [
        "s1": Theme.s1, "s2": Theme.s2, "s3": Theme.s3, "s4": Theme.s4, "s5": Theme.s5,
        "r": Theme.radius, "r-lg": Theme.radiusLg, "r-xl": Theme.radiusXl,
        "r-overlay": Theme.radiusOverlay, "r-drop": Theme.radiusDrop, "r-seg": Theme.radiusSeg,
        "r-pill": 999,
        "h-l": Theme.hL, "h-s": Theme.hS, "h-tag": Theme.hTag,
        "icon-l": Theme.iconL, "icon-s": Theme.iconS,
        "progress-h": Theme.progressH, "dot": Theme.dotSize, "spinner": Theme.spinnerSize,
        "sheet-backdrop-blur": Theme.sheetBackdropBlur,
    ]

    static func parse() throws -> [String: String] {
        let url = try #require(QuantumUIResources.tokensCSSURL)
        var text = try String(contentsOf: url, encoding: .utf8)
        while let r = text.range(of: "/\\*.*?\\*/", options: .regularExpression) { text.removeSubrange(r) }
        var out: [String: String] = [:]
        let re = try NSRegularExpression(pattern: "--([a-z0-9-]+)\\s*:\\s*([^;]+);")
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            #expect(out[name] == nil, "duplicate token --\(name)")
            out[name] = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    static func cssColor(_ s: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        if s.hasPrefix("#"), s.count == 7, let v = UInt32(s.dropFirst(), radix: 16) {
            return (Double((v >> 16) & 0xff) / 255, Double((v >> 8) & 0xff) / 255, Double(v & 0xff) / 255, 1)
        }
        if s.hasPrefix("rgba("), s.hasSuffix(")") {
            let p = s.dropFirst(5).dropLast().split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if p.count == 4 { return (p[0] / 255, p[1] / 255, p[2] / 255, p[3]) }
        }
        return nil
    }

    static func rgba(_ c: Color) throws -> (r: Double, g: Double, b: Double, a: Double) {
        let ns = try #require(NSColor(c).usingColorSpace(.sRGB))
        return (Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent), Double(ns.alphaComponent))
    }

    @Test func tokenSetsMatchExactly() throws {
        let css = try Self.parse()
        let expected = Set(Self.colors.keys).union(Self.sizes.keys)
        #expect(Set(css.keys).subtracting(expected).sorted() == [], "tokens in css but not in Theme")
        #expect(expected.subtracting(css.keys).sorted() == [], "tokens in Theme but not in css")
    }

    @Test func colorsMatch() throws {
        let css = try Self.parse()
        let tol = 0.5 / 255
        for (name, color) in Self.colors {
            let raw = try #require(css[name], "missing --\(name)")
            let want = try #require(Self.cssColor(raw), "unparsable colour --\(name): \(raw)")
            let got = try Self.rgba(color)
            #expect(abs(want.r - got.r) <= tol && abs(want.g - got.g) <= tol && abs(want.b - got.b) <= tol,
                    "--\(name) rgb differs: css \(raw)")
            #expect(abs(want.a - got.a) <= tol, "--\(name) alpha differs: css \(raw)")
        }
    }

    @Test func sizesMatch() throws {
        let css = try Self.parse()
        for (name, value) in Self.sizes {
            let raw = try #require(css[name], "missing --\(name)")
            #expect(raw.hasSuffix("px"), "--\(name) not px: \(raw)")
            let n = try #require(Double(raw.dropLast(2)), "unparsable --\(name): \(raw)")
            #expect(n == Double(value), "--\(name) css \(n) != Theme \(value)")
        }
    }

    @Test func unknownSuiteIdFallsBackToFaint() throws {
        let a = try Self.rgba(Theme.suite("nope")), b = try Self.rgba(Theme.faint)
        #expect(a.r == b.r && a.g == b.g && a.b == b.b)
    }
}
