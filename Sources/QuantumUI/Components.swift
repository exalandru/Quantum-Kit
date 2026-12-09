// Extracted from QME @ c901c8c (Sources/QMEApp/Components.swift) and QVU @ 6484e67 (src/app/Sources/QVU/Theme.swift)
import SwiftUI
import AppKit

// MARK: - Tag

public enum QTagStyle: Sendable { case plain, live, warn, down, acc }

public struct QTag: View {
    let text: String
    var style: QTagStyle
    var mono: Bool
    var icon: String?
    var spinner: Bool
    var dot: Bool
    var truncate: Bool

    public init(_ text: String, style: QTagStyle = .plain, mono: Bool = false, icon: String? = nil,
                spinner: Bool = false, dot: Bool = false, truncate: Bool = false) {
        self.text = text; self.style = style; self.mono = mono; self.icon = icon
        self.spinner = spinner; self.dot = dot; self.truncate = truncate
    }

    public var body: some View {
        HStack(spacing: 6) {
            if dot { Circle().fill(fg).frame(width: Theme.dotSize, height: Theme.dotSize) }
            if spinner { QSpinner(color: fg) }
            if let icon { Image(systemName: icon).font(Theme.icon(Theme.iconS, .semibold)) }
            Text(text)
                .font(mono ? Theme.mono : Theme.fontXS())
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 9)
        .frame(height: Theme.hTag)
        .background(Capsule().fill(bg))
        .fixedSize(horizontal: !truncate, vertical: true)
    }
    var fg: Color { switch style { case .plain: Theme.muted; case .live: Theme.live; case .warn: Theme.warn; case .down: Theme.down; case .acc: Theme.accent } }
    var bg: Color { switch style { case .plain: Theme.raised; case .live: Theme.liveTint; case .warn: Theme.warnTint; case .down: Theme.downTint; case .acc: Theme.accentTint } }
}

public struct QSpinner: View {
    var color: Color
    @State private var spin = false
    public init(color: Color) { self.color = color }
    public var body: some View {
        Circle().trim(from: 0, to: 0.75)
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: Theme.spinnerSize, height: Theme.spinnerSize)
            .rotationEffect(.degrees(spin ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spin)
            .onAppear { spin = true }
    }
}

public struct QHeaderLabel: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text.uppercased()).font(.system(size: 12, weight: .semibold)).tracking(0.96).foregroundStyle(Theme.faint).lineLimit(1)
    }
}

// MARK: - Buttons

public struct QButtonStyle: ButtonStyle {
    public enum Kind: Sendable { case normal, primary, ghost, danger }
    var kind: Kind
    public init(kind: Kind = .normal) { self.kind = kind }
    public func makeBody(configuration: Configuration) -> some View {
        QStyledButtonBody(configuration: configuration, kind: kind)
    }
}

private struct QStyledButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: QButtonStyle.Kind
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        configuration.label
            .font(Theme.fontSM(kind == .primary ? .semibold : .regular))
            .foregroundStyle(fg)
            .padding(.horizontal, 14)
            .frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(bg))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(border, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            .onHover { hover = $0 }
    }
    var fg: Color {
        switch kind {
        case .primary: Theme.onAccent
        case .ghost: hover ? Theme.text : Theme.muted
        case .normal: Theme.text
        case .danger: hover ? Color(hex: 0x1a0606) : Theme.down
        }
    }
    var bg: Color {
        switch kind {
        case .primary: hover ? Color(hex: 0x7cc6ff) : Theme.accent
        case .normal: hover ? Theme.raised : Theme.sunken
        case .ghost: hover ? Theme.raised : .clear
        case .danger: hover ? Theme.down : .clear
        }
    }
    var border: Color {
        switch kind {
        case .primary: Theme.accent
        case .normal: Theme.line
        case .ghost: .clear
        case .danger: hover ? Theme.down : Theme.down.opacity(0.4)
        }
    }
}

/// Icon + label row used inside buttons (icon 16, gap 8).
public struct QButtonLabel: View {
    let symbol: String
    let title: String
    public init(symbol: String, title: String) { self.symbol = symbol; self.title = title }
    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(Theme.icon(Theme.iconL))
            Text(title)
        }
    }
}

public struct QIconButton: View {
    /// `toolbar` is the large control (32); `row` and `thumb` are the small one (28).
    public enum Kind: Sendable { case toolbar, row, thumb }
    let symbol: String
    var kind: Kind
    var on: Bool
    var danger: Bool
    var help: String
    var enabled: Bool
    let action: () -> Void
    @State private var hover = false

    public init(symbol: String, kind: Kind = .toolbar, on: Bool = false, danger: Bool = false,
                help: String, enabled: Bool = true, action: @escaping () -> Void) {
        self.symbol = symbol; self.kind = kind; self.on = on; self.danger = danger
        self.help = help; self.enabled = enabled; self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Theme.icon(kind == .toolbar ? Theme.iconL : Theme.iconS))
                .foregroundStyle(fg)
                .frame(width: side, height: side)
                .background(RoundedRectangle(cornerRadius: radius).fill(bg))
                .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(border, lineWidth: kind == .thumb ? 0 : 1))
                .contentShape(RoundedRectangle(cornerRadius: radius))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hover = $0 }
        .help(help)
    }

    var side: CGFloat { kind == .toolbar ? Theme.hL : Theme.hS }
    var radius: CGFloat { kind == .toolbar ? Theme.radius : Theme.radiusOverlay }
    var fg: Color {
        if on { return Theme.accent }
        if hover && enabled { return danger ? Color(hex: 0x1a0606) : Theme.text }
        return kind == .thumb ? Theme.text : Theme.muted
    }
    var bg: Color {
        if on { return Theme.accentTint }
        if hover && enabled { return danger ? Theme.down : Theme.raised }
        return kind == .thumb ? Theme.overlayDark : Theme.sunken
    }
    var border: Color {
        if on { return Theme.accentLine }
        if hover && enabled && danger { return Theme.down }
        return Theme.line
    }
}

/// Small text-only overlay button (from QVU).
public struct QTextIconButton: View {
    let text: String
    var help: String
    let action: () -> Void
    @State private var hover = false
    public init(_ text: String, help: String = "", action: @escaping () -> Void) {
        self.text = text; self.help = help; self.action = action
    }
    public var body: some View {
        Button(action: action) {
            Text(text).font(Theme.fontXS(.medium)).foregroundStyle(Theme.text)
                .padding(.horizontal, 10).frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(hover ? Theme.raised : Theme.bg.opacity(0.7)))
        }
        .buttonStyle(.plain).onHover { hover = $0 }.help(help)
    }
}

/// 34x20 pill switch (from QVU).
public struct QSwitch: View {
    @Binding var isOn: Bool
    public init(isOn: Binding<Bool>) { self._isOn = isOn }
    public var body: some View {
        Button { isOn.toggle() } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Theme.accentLine : Theme.line).frame(width: 34, height: 20)
                Circle().fill(isOn ? Color.white : Theme.muted).frame(width: 14, height: 14).padding(3)
            }
            .animation(.easeOut(duration: 0.15), value: isOn)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Segmented control

public struct QSegItem<ID: Hashable>: Identifiable {
    public let id: ID
    public let label: String
    public var count: Int?
    public var enabled: Bool
    public init(id: ID, label: String, count: Int? = nil, enabled: Bool = true) {
        self.id = id; self.label = label; self.count = count; self.enabled = enabled
    }
}

public struct QSegmented<ID: Hashable>: View {
    let items: [QSegItem<ID>]
    let selected: ID?
    var full: Bool
    let onSelect: (ID) -> Void

    public init(items: [QSegItem<ID>], selected: ID?, full: Bool = false, onSelect: @escaping (ID) -> Void) {
        self.items = items; self.selected = selected; self.full = full; self.onSelect = onSelect
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                Button { onSelect(item.id) } label: {
                    HStack(spacing: 6) {
                        Text(item.label).lineLimit(1).truncationMode(.middle)
                        if let n = item.count {
                            Text("\(n)").font(Theme.mono).foregroundStyle(Theme.faint)
                        }
                    }
                    .font(Theme.fontSM())
                    .foregroundStyle(item.id == selected ? Theme.text : Theme.muted)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: full ? .infinity : nil, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: Theme.radiusSeg).fill(item.id == selected ? Theme.raised : .clear))
                    .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSeg))
                }
                .buttonStyle(.plain)
                .disabled(!item.enabled)
                .opacity(item.enabled ? 1 : 0.4)
            }
        }
        .padding(3)
        .frame(height: Theme.hL)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
        .fixedSize(horizontal: !full, vertical: true)
    }
}

// MARK: - Pickers

public struct QPicker<ID: Hashable>: View {
    let options: [(id: ID, label: String)]
    let selected: ID?
    var currentLabel: String?
    /// Options shown but not selectable; `disabledHelp` is the tooltip explaining why.
    var disabledIDs: Set<ID>
    var disabledHelp: String?
    /// A separator line is drawn before these options.
    var separatorBefore: Set<ID>
    let onSelect: (ID) -> Void

    public init(options: [(id: ID, label: String)], selected: ID?, currentLabel: String? = nil,
                disabledIDs: Set<ID> = [], disabledHelp: String? = nil, separatorBefore: Set<ID> = [],
                onSelect: @escaping (ID) -> Void) {
        self.options = options; self.selected = selected; self.currentLabel = currentLabel
        self.disabledIDs = disabledIDs; self.disabledHelp = disabledHelp
        self.separatorBefore = separatorBefore; self.onSelect = onSelect
    }

    public var body: some View {
        Menu {
            ForEach(options.indices, id: \.self) { i in
                if separatorBefore.contains(options[i].id) { Divider() }
                Button(options[i].label) { onSelect(options[i].id) }
                    .disabled(disabledIDs.contains(options[i].id))
            }
        } label: {
            HStack {
                Text(currentLabel ?? options.first(where: { $0.id == selected })?.label ?? "—")
                    .font(Theme.fontSM()).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(Theme.icon(10, .semibold)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 12)
            .frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(disabledIDs.isEmpty ? "" : (disabledHelp ?? ""))
    }
}

/// `<select>`-look dropdown with free menu content (from QVU).
public struct QSelectMenu<Content: View>: View {
    let title: String
    var width: CGFloat?
    /// Fill the available width (the title truncates) instead of the fixed width.
    var fill: Bool
    var maxWidth: CGFloat?
    @ViewBuilder let content: () -> Content

    public init(title: String, width: CGFloat? = nil, fill: Bool = false, maxWidth: CGFloat? = nil,
                @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.width = width; self.fill = fill; self.maxWidth = maxWidth; self.content = content
    }

    public var body: some View {
        Menu(content: content) {
            HStack(spacing: 8) {
                Text(title).font(Theme.fontSM()).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 11)
            .frame(width: fill ? nil : width, height: Theme.controlH)
            .frame(maxWidth: fill ? .infinity : maxWidth)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.line, lineWidth: 1))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize(horizontal: width == nil && !fill && maxWidth == nil, vertical: true)
    }
}

public struct QHint: View {
    let text: String
    var mono: Bool
    var color: Color
    public init(_ text: String, mono: Bool = false, color: Color = Theme.faint) {
        self.text = text; self.mono = mono; self.color = color
    }
    public var body: some View {
        Text(text).font(mono ? Theme.mono : Theme.fontXS()).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

public struct QProgressBar: View {
    let fraction: Double
    public init(fraction: Double) { self.fraction = fraction }
    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.line)
                Capsule().fill(Theme.accent).frame(width: max(0, min(1, fraction)) * geo.size.width)
            }
        }
        .frame(height: Theme.progressH)
    }
}

// MARK: - Wrapping layout (tags)

public struct QFlowLayout: Layout {
    var spacing: CGFloat
    public init(spacing: CGFloat = 6) { self.spacing = spacing }
    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }
    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (i, p) in result.points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y),
                              proposal: ProposedViewSize(width: min(subviews[i].sizeThatFits(.unspecified).width, bounds.width), height: nil))
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        var points: [CGPoint] = []
        for s in subviews {
            // A child wider than the row is placed at the row's width (a truncating view shortens, never overflows).
            var sz = s.sizeThatFits(.unspecified)
            sz.width = min(sz.width, width)
            if x > 0 && x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            points.append(CGPoint(x: x, y: y))
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), points)
    }
}

/// Makes the hidden-title-bar toolbar draggable.
public struct QWindowDragArea: NSViewRepresentable {
    final class DragView: NSView { override var mouseDownCanMoveWindow: Bool { true } }
    public init() {}
    public func makeNSView(context: Context) -> NSView { DragView() }
    public func updateNSView(_ nsView: NSView, context: Context) {}
}
