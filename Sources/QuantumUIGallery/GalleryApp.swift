import SwiftUI
import AppKit
import QuantumUI

@main
struct GalleryApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async { NSApplication.shared.activate(ignoringOtherApps: true) }
    }
    var body: some Scene {
        WindowGroup("QuantumUI Gallery") {
            GalleryRoot()
        }
        .windowResizability(.contentSize)
    }
}

/// Components page, Models sheet page. `QUANTUM_GALLERY_PAGE=models QUANTUM_GALLERY_STATE=<state>` opens a state directly (captures).
struct GalleryRoot: View {
    enum Page: String { case components, models }
    @State private var page: Page = ProcessInfo.processInfo.environment["QUANTUM_GALLERY_PAGE"] == "models" ? .models : .components
    var body: some View {
        VStack(spacing: 0) {
            switch page {
            case .components: GalleryView().frame(width: 760, height: 900)
            case .models: ModelsGalleryPage().frame(width: 1440, height: 900)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if ProcessInfo.processInfo.environment["QUANTUM_GALLERY_STATE"] == nil {
                Button(page == .models ? "Components" : "Models sheet") { page = page == .models ? .components : .models }
                    .buttonStyle(QButtonStyle(kind: .normal)).padding(8)
            }
        }
    }
}

struct Section_<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            QHeaderLabel(title)
            content
        }
    }
}

struct GalleryView: View {
    @State private var on = true
    @State private var off = false
    @State private var seg = "a"
    @State private var pick = "x"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.s3) {
                Section_(title: "Tags") {
                    QFlowLayout(spacing: 6) {
                        QTag("plain"); QTag("live", style: .live); QTag("warn", style: .warn)
                        QTag("down", style: .down); QTag("acc", style: .acc)
                        QTag("mono 1080p", mono: true); QTag("icon", style: .live, icon: "checkmark")
                        QTag("dot", style: .live, dot: true); QTag("spinner", style: .acc, spinner: true)
                    }
                }
                Section_(title: "Buttons") {
                    HStack {
                        Button { } label: { QButtonLabel(symbol: "play.fill", title: "Normal") }.buttonStyle(QButtonStyle(kind: .normal))
                        Button { } label: { QButtonLabel(symbol: "bolt.fill", title: "Primary") }.buttonStyle(QButtonStyle(kind: .primary))
                        Button("Ghost") { }.buttonStyle(QButtonStyle(kind: .ghost))
                        Button("Danger") { }.buttonStyle(QButtonStyle(kind: .danger))
                        Button("Disabled") { }.buttonStyle(QButtonStyle(kind: .normal)).disabled(true)
                    }
                }
                Section_(title: "Icon buttons (L 32 / S 28)") {
                    HStack {
                        QIconButton(symbol: "gearshape", kind: .toolbar, help: "toolbar") { }
                        QIconButton(symbol: "pin.fill", kind: .toolbar, on: true, help: "on") { }
                        QIconButton(symbol: "trash", kind: .toolbar, danger: true, help: "danger") { }
                        QIconButton(symbol: "xmark", kind: .toolbar, help: "disabled", enabled: false) { }
                        QIconButton(symbol: "ellipsis", kind: .row, help: "row") { }
                        QIconButton(symbol: "xmark", kind: .thumb, help: "thumb") { }
                        QTextIconButton("Text button") { }
                    }
                }
                Section_(title: "Switch") {
                    HStack { QSwitch(isOn: $on); QSwitch(isOn: $off) }
                }
                Section_(title: "Segmented") {
                    QSegmented(items: [QSegItem(id: "a", label: "All", count: 12), QSegItem(id: "b", label: "Running", count: 3), QSegItem(id: "c", label: "Off", enabled: false)], selected: seg) { seg = $0 }
                }
                Section_(title: "Picker / select menu") {
                    HStack {
                        QPicker(options: [(id: "x", label: "Option X"), (id: "y", label: "Option Y")], selected: pick) { pick = $0 }
                            .frame(width: 180)
                        QSelectMenu(title: "Select menu", width: 180) { Button("One") { }; Button("Two") { } }
                    }
                }
                Section_(title: "Hint") {
                    QHint("Plain hint text under a field.")
                    QHint("mono hint 4096x2160", mono: true)
                }
                Section_(title: "Progress / spinner") {
                    QProgressBar(fraction: 0.0)
                    QProgressBar(fraction: 0.42)
                    QProgressBar(fraction: 1)
                    QSpinner(color: Theme.accent)
                }
                Section_(title: "Palette") {
                    QFlowLayout(spacing: 6) {
                        ForEach(Array([("bg", Theme.bg), ("panel", Theme.panel), ("raised", Theme.raised), ("sunken", Theme.sunken), ("line", Theme.line), ("accent", Theme.accent), ("live", Theme.live), ("warn", Theme.warn), ("down", Theme.down)].enumerated()), id: \.offset) { _, p in
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: Theme.radius).fill(p.1).frame(width: 64, height: 32)
                                    .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line))
                                QHint(p.0)
                            }
                        }
                    }
                }
            }
            .padding(Theme.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.bg)
        .preferredColorScheme(.dark)
    }
}
