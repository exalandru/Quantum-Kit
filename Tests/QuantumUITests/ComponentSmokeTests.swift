import Testing
import SwiftUI
import AppKit
import QuantumUI

@MainActor
struct ComponentSmokeTests {
    func fit<V: View>(_ v: V) -> CGSize {
        NSHostingView(rootView: v.frame(minWidth: 0)).fittingSize
    }
    func check<V: View>(_ name: String, _ v: V) {
        let s = fit(v)
        #expect(s.width > 0 && s.height > 0, "\(name) fitting size \(s)")
    }

    @Test func tag() { check("QTag", QTag("hello", style: .live, mono: true, icon: "checkmark", spinner: true, dot: true)) }
    @Test func spinner() { check("QSpinner", QSpinner(color: Theme.accent)) }
    @Test func headerLabel() { check("QHeaderLabel", QHeaderLabel("Section")) }
    @Test func buttonStyles() {
        for k in [QButtonStyle.Kind.normal, .primary, .ghost, .danger] {
            check("QButtonStyle \(k)", Button { } label: { QButtonLabel(symbol: "play.fill", title: "Go") }.buttonStyle(QButtonStyle(kind: k)))
        }
    }
    @Test func iconButton() {
        for k in [QIconButton.Kind.toolbar, .row, .thumb] {
            check("QIconButton \(k)", QIconButton(symbol: "gear", kind: k, help: "h") { })
        }
    }
    @Test func iconButtonSizes() {
        #expect(fit(QIconButton(symbol: "gear", kind: .toolbar, help: "h") { }) == CGSize(width: 32, height: 32))
        #expect(fit(QIconButton(symbol: "gear", kind: .row, help: "h") { }) == CGSize(width: 28, height: 28))
    }
    @Test func textIconButton() { check("QTextIconButton", QTextIconButton("Text") { }) }
    @Test func switchControl() {
        let s = fit(QSwitch(isOn: .constant(true)))
        #expect(s.width >= 34 && s.height >= 20)
    }
    @Test func segmented() {
        check("QSegmented", QSegmented(items: [QSegItem(id: 1, label: "A", count: 2), QSegItem(id: 2, label: "B")], selected: 1) { _ in })
    }
    @Test func picker() {
        check("QPicker", QPicker(options: [(id: 1, label: "One"), (id: 2, label: "Two")], selected: 1) { _ in })
    }
    @Test func selectMenu() { check("QSelectMenu", QSelectMenu(title: "Menu") { Button("x") { } }) }
    @Test func hint() { check("QHint", QHint("hint")) }
    @Test func progress() { check("QProgressBar", QProgressBar(fraction: 0.5).frame(width: 100)) }
    @Test func flow() {
        check("QFlowLayout", QFlowLayout { QTag("a"); QTag("b") })
    }
    @Test func dragArea() { check("QWindowDragArea", QWindowDragArea().frame(width: 10, height: 10)) }
}
