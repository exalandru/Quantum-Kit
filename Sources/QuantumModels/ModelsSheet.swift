import AppKit
import QuantumStore
import QuantumUI
import QuantumUpdates
import SwiftUI

/// The in-app Models sheet every suite app presents (`quantum-requirements.json` rows over the shared store).
/// Drawn to `QuantumPortal/.hermes/mockups/models-sheet.html`: 780 pt wide, panel colour, rounded bottom corners; the
/// app attaches it under its toolbar over a dimmed window (`Theme.sheetBackdrop` + blur).
public struct ModelsSheet: View {
    public enum PortalLink: Sendable { case automatic, shown, hidden }
    public static let portalBundleId = QuantumPortal.bundleId

    /// What the footer shows about Portal: the manage button when it is installed, a quiet optional link when it is not.
    public enum FooterLink: Sendable, Equatable { case manage, optional, none }
    public static func footerLink(_ portalLink: PortalLink, detector: PortalDetector) -> FooterLink {
        switch portalLink {
        case .shown: .manage
        case .hidden: .none
        case .automatic: detector.isInstalled() ? .manage : .optional
        }
    }
    public static let width: CGFloat = 780

    let models: AppModels
    var focus: ModelsFocus?
    var portalLink: PortalLink
    var portalDetector: PortalDetector
    var onDone: () -> Void

    public init(models: AppModels, focus: ModelsFocus? = nil, portalLink: PortalLink = .automatic,
                portalDetector: PortalDetector = .system(), onDone: @escaping () -> Void) {
        self.models = models; self.focus = focus; self.portalLink = portalLink; self.portalDetector = portalDetector; self.onDone = onDone
    }

    private var footerLink: FooterLink { Self.footerLink(portalLink, detector: portalDetector) }

    private func openPortal() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.portalBundleId) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    public var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                if let req = models.licenseRequest {
                    LicenseStep(models: models, request: req)
                } else {
                    ListStep(models: models, onDone: onDone, footerLink: footerLink, openPortal: openPortal)
                }
            }
            if let prompt = models.removalPrompt, models.licenseRequest == nil {
                RemoveConfirm(models: models, prompt: prompt)
            }
        }
        .frame(width: Self.width)
        .background(GeometryReader { Color.clear.preference(key: SheetMetricsKey.self, value: SheetMetrics(sheet: $0.frame(in: .global))) })
        .background(UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl).fill(Theme.panel))
        .overlay(UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl)
            .strokeBorder(Theme.line, lineWidth: 1))
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl))
        .shadow(color: .black.opacity(0.75), radius: 32, y: 24)
        .preferredColorScheme(.dark)
        .onAppear { if let focus { models.applyFocus(focus) } }
    }
}

// MARK: - Content-hugging scroll

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// What the sheet measured of itself, in window coordinates (`.global`). Read by the layout tests: the sheet never draws
/// wider than `ModelsSheet.width` and its footer stays inside the host.
struct SheetMetrics: Equatable {
    /// Width the scrolled content asked for (above `ModelsSheet.width` = something refuses to shrink and gets clipped).
    var contentWidth: CGFloat = 0
    var footer: CGRect = .zero
    var sheet: CGRect = .zero
}

struct SheetMetricsKey: PreferenceKey {
    static let defaultValue = SheetMetrics()
    static func reduce(value: inout SheetMetrics, nextValue: () -> SheetMetrics) {
        let n = nextValue()
        value.contentWidth = max(value.contentWidth, n.contentWidth)
        if n.footer != .zero { value.footer = n.footer }
        if n.sheet != .zero { value.sheet = n.sheet }
    }
}

/// A scroll view as tall as its content (the sheet hugs its rows, like the mockup) up to `limit` and up to the height the
/// host leaves: header and footer keep their size, this part shrinks and scrolls.
private struct HuggingScroll<Content: View>: View {
    let limit: CGFloat
    @ViewBuilder var content: Content
    @State private var height: CGFloat = 0
    var body: some View {
        ScrollView {
            content.background(GeometryReader {
                Color.clear.preference(key: HeightKey.self, value: $0.size.height)
                    .preference(key: SheetMetricsKey.self, value: SheetMetrics(contentWidth: $0.size.width))
            })
        }
        .onPreferenceChange(HeightKey.self) { height = $0 }
        .scrollBounceBehavior(.basedOnSize)
        .frame(minHeight: 0, maxHeight: height == 0 ? nil : min(height, limit))
    }
}

// MARK: - Header

private struct SheetHeader<Content: View>: View {
    let app: SuiteApp
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: Theme.s3) {
            AppIcon(app: app, size: 52).shadow(color: .black.opacity(0.55), radius: 7, y: 6)
            VStack(alignment: .leading, spacing: 4) { content }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.s4).padding(.top, Theme.s4).padding(.bottom, Theme.s3)
    }
}

struct AppIcon: View {
    let app: SuiteApp
    let size: CGFloat
    var body: some View {
        if let img = app.icon {
            Image(nsImage: img).resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            Image(systemName: "app.dashed").resizable().scaledToFit().frame(width: size, height: size).foregroundStyle(Theme.faint)
        }
    }
}

// MARK: - Banner

private struct Banner: View {
    enum Kind { case info, warn, down }
    let kind: Kind
    let symbol: String
    let strong: String
    let rest: String
    var compact = false
    var trailing: AnyView?
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(Theme.icon(Theme.iconL)).foregroundStyle(accent).padding(.top, 1)
            (Text(strong).fontWeight(.semibold).foregroundColor(.white) + Text(rest.isEmpty ? "" : " " + rest))
                .font(Theme.fontSM()).foregroundStyle(text).lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let trailing { trailing }
        }
        .padding(.horizontal, 14).padding(.vertical, compact ? 8 : 12)
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(tint))
    }
    var accent: Color { switch kind { case .info: Theme.accent; case .warn: Theme.warn; case .down: Theme.down } }
    var tint: Color { switch kind { case .info: Theme.accentTint; case .warn: Theme.warnTint; case .down: Theme.downTint } }
    var text: Color { switch kind { case .info: Color(sheetHex: 0xcfe8ff); case .warn: Color(sheetHex: 0xfde68a); case .down: Color(sheetHex: 0xfecaca) } }
}

private func splitReason(_ s: String) -> (String, String) {
    guard let r = s.range(of: ". ") else { return (s, "") }
    return (String(s[..<r.upperBound]).trimmingCharacters(in: .whitespaces), String(s[r.upperBound...]))
}

// MARK: - List step

private struct ListStep: View {
    let models: AppModels
    let onDone: () -> Void
    let footerLink: ModelsSheet.FooterLink
    let openPortal: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(app: models.app) {
                Text("Models").font(Theme.fontLG(.semibold)).foregroundStyle(Theme.text)
                Text("\(models.app.name) uses these models. They live in the shared Quantum store: another suite app that needs one reuses it without downloading it again.")
                    .font(Theme.fontSM()).foregroundStyle(Theme.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            HuggingScroll(limit: 640) {
                VStack(alignment: .leading, spacing: Theme.s2) {
                    topBanner
                    ForEach(models.sections) { section in
                        HStack(spacing: Theme.s2) {
                            QHeaderLabel(section.title)
                            if let hint = section.hint { Text(hint).font(Theme.fontXS()).foregroundStyle(Theme.faint) }
                        }
                        .frame(height: 17).padding(.top, Theme.s2).padding(.bottom, 2)
                        ForEach(section.rows) { row in ModelRowView(models: models, row: row) }
                    }
                }
                .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s3)
            }
            footer.background(GeometryReader { Color.clear.preference(key: SheetMetricsKey.self, value: SheetMetrics(footer: $0.frame(in: .global))) })
        }
    }

    @ViewBuilder var topBanner: some View {
        if let text = models.updateRequiredText {
            Banner(kind: .warn, symbol: "arrow.down.circle", strong: "Update \(models.app.name).", rest: text)
        } else if models.reachability == .offline {
            Banner(kind: .warn, symbol: "wifi.slash", strong: "Can't reach the model catalogue.",
                   rest: "Installed models keep working. Downloads are available again when you're back online.",
                   trailing: AnyView(Button { Task { await models.refreshCatalogue() } } label: {
                       QButtonLabel(symbol: "arrow.clockwise", title: "Retry").font(Theme.fontSM())
                   }.buttonStyle(RetryButtonStyle())))
        } else if let f = models.focus, let rowId = models.focusedRowId, models.row(rowId)?.installedVariant == nil {
            let (a, b) = splitReason(f.reason)
            Banner(kind: .info, symbol: "info.circle", strong: a, rest: b)
        }
        if let line = models.newerVersionNotice {
            Text(line).font(Theme.fontXS()).foregroundStyle(Theme.faint).accessibilityIdentifier("models.newerVersion")
        }
    }

    var footer: some View {
        HStack(spacing: Theme.s2) {
            VStack(alignment: .leading, spacing: 3) {
                (Text(ModelsFormat.bytes(models.effectiveUsedBytes)).foregroundColor(Theme.muted).fontWeight(.medium)
                 + Text(" used by \(models.app.name) · ")
                 + Text(ModelsFormat.bytes(models.effectiveFreeBytes)).foregroundColor(Theme.muted).fontWeight(.medium)
                 + Text(" free on \(models.effectiveVolumeName)"))
                    .font(Theme.fontXS()).foregroundStyle(Theme.faint).lineLimit(1).truncationMode(.tail)
                Text("Quantum store · \(models.storePath)").font(Theme.mono).foregroundStyle(Theme.faint)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if footerLink == .optional {
                // Portal is not installed: one quiet line to its page, no window, no reminder, no state.
                Button { NSWorkspace.shared.open(QuantumPortal.pageURL) } label: {
                    Text(QuantumPortal.optionalLinkTitle).font(Theme.fontXS()).foregroundStyle(Theme.faint).lineLimit(1)
                }
                .buttonStyle(.plain).layoutPriority(1).help(QuantumPortal.pageURL.absoluteString)
                .accessibilityIdentifier("models.portal.optional")
            }
            if footerLink == .manage {
                Button(action: openPortal) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.forward.app").font(Theme.icon(Theme.iconS))
                        Text("Manage all models in Quantum Portal").font(Theme.fontSM()).lineLimit(1)
                    }.foregroundStyle(Theme.accent)
                }.buttonStyle(.plain).layoutPriority(1)
            }
            Button("Done", action: onDone).buttonStyle(QButtonStyle(kind: .normal)).padding(.leading, Theme.s2)
                .keyboardShortcut(.defaultAction).fixedSize().layoutPriority(2)
        }
        .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
        .overlay(alignment: .top) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
    }
}

private struct RetryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(Theme.warn).padding(.horizontal, 14).frame(height: Theme.hL)
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.warn.opacity(0.35)))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Row

private struct ModelRowView: View {
    let models: AppModels
    let row: ModelRow
    @State private var hover = false

    var focused: Bool { models.focusedRowId == row.id }
    var chosen: Variant { models.selection[row.id] ?? row.variants.first ?? .native }
    var activity: RowActivity? { models.activities[row.id] }
    var previewDownload: DownloadProgress? {
        if let p = models.preview?.download, p.rowId == row.id { return p.progress }
        return nil
    }
    var downloading: DownloadProgress? {
        if let p = previewDownload { return p }
        if case .downloading(let p)? = activity { return p }
        return nil
    }

    /// A download of this row that another app (or the Portal) is running (spec §4.4).
    var external: ExternalDownload? { models.externalDownloads[row.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: Theme.s3) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.s2) {
                        Text(row.title).font(Theme.fontMD(.semibold)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.tail)
                            .frame(minHeight: 20).layoutPriority(1)
                        if let role = row.role { Text(role).font(Theme.fontXS()).foregroundStyle(Theme.faint).lineLimit(1).truncationMode(.tail) }
                    }
                    QFlowLayout(spacing: 6) { tags }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                chooser
                Text(sizeText).font(Theme.monoSM).foregroundStyle(Theme.muted).frame(width: 76, alignment: .trailing)
                actions.frame(width: 168, alignment: .trailing)
            }
            wide
        }
        .padding(.leading, 18).padding(.trailing, Theme.s3).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(focused ? Color(sheetHex: 0x111a25) : Theme.sunken))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3).fill(models.familyColor(row))
                .frame(width: 3).padding(.vertical, 12)
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg)
            .strokeBorder(focused ? Theme.accentLine : (hover ? Theme.line : Theme.lineSoft), lineWidth: focused ? 2 : 1))
        .onHover { hover = $0 }
    }

    @ViewBuilder var tags: some View {
        ForEach(row.licenseNames, id: \.self) { QTag($0, icon: "doc.text", truncate: true) }
        if row.isRequired { QTag("Always needed") }
        if !row.isFixed, row.recommended == chosen, row.installedVariant != chosen, row.variants.count > 1 { QTag("Recommended for this Mac", style: .acc, icon: "star.fill") }
        ForEach(row.alsoUsedBy) { a in AlsoChip(app: a) }
    }

    var sizeText: String { row.sizes[chosen].map(ModelsFormat.bytes) ?? "—" }

    @ViewBuilder var chooser: some View {
        if row.isFixed || row.variants.isEmpty {
            QTag(row.variants.isEmpty ? chosen.rawValue : "native", mono: true)
        } else {
            HStack(spacing: 0) {
                ForEach(row.variants, id: \.self) { v in
                    Button { models.select(row.id, v) } label: {
                        HStack(spacing: 6) {
                            Text(v.rawValue)
                            if row.installedVariant == v { Circle().fill(Theme.live).frame(width: 6, height: 6) }
                            if row.recommended == v && row.installedVariant != v {
                                Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(Theme.accent)
                            }
                        }
                        .font(Theme.fontSM()).foregroundStyle(chosen == v ? Theme.text : Theme.muted)
                        .padding(.horizontal, 10).frame(height: Theme.hL - 6)
                        .background(RoundedRectangle(cornerRadius: Theme.radiusSeg).fill(chosen == v ? Theme.raised : .clear)
                            .shadow(color: chosen == v ? .black.opacity(0.4) : .clear, radius: 1.5, y: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(downloading != nil || external != nil)
                    .help(Self.hint(v))
                }
            }
            .padding(2).frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line))
            .fixedSize()
        }
    }

    static func hint(_ v: Variant) -> String {
        switch v {
        case .q8: "closest to the original weights"
        case .q6: "smaller, looked the same as q8 in our comparisons"
        case .q4: "smallest; quality not measured yet"
        case .native: "as published"
        }
    }

    @ViewBuilder var actions: some View {
        HStack(spacing: 6) {
            if downloading != nil {
                Button { models.cancel() } label: { QButtonLabel(symbol: "xmark", title: "Cancel").font(Theme.fontSM()) }
                    .buttonStyle(QButtonStyle(kind: .danger))
            } else if let x = external {
                QTag("Downloading in \(x.appName)…", style: .acc, icon: "arrow.down")
            } else {
                switch models.action(for: row) {
                case .installed:
                    QTag("Installed", style: .live, icon: "checkmark")
                    if row.canRemove {
                        QIconButton(symbol: "trash", kind: .toolbar, danger: true, help: "Remove \(row.title) \(chosen.rawValue) from \(models.app.name)") {
                            models.requestRemoval(row.id)
                        }.opacity(hover || focused ? 1 : 0)
                    }
                case .switchTo(let v):
                    Button { models.get(row.id) } label: { QButtonLabel(symbol: "arrow.triangle.swap", title: "Switch to \(v.rawValue)").font(Theme.fontSM()) }
                        .buttonStyle(QButtonStyle(kind: .normal)).disabled(!models.canDownload || models.isInstalling)
                case .get:
                    Button { models.get(row.id) } label: { QButtonLabel(symbol: "arrow.down", title: "Get").font(Theme.fontSM(focused ? .semibold : .regular)) }
                        .buttonStyle(QButtonStyle(kind: focused ? .primary : .normal)).disabled(!models.canDownload || models.isInstalling)
                }
            }
        }
    }

    @ViewBuilder var wide: some View {
        if let d = downloading {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: Theme.s2) {
                    QProgressBar(fraction: d.fraction)
                    Text("\(ModelsFormat.bytes(d.doneBytes)) / \(ModelsFormat.bytes(d.totalBytes))").font(Theme.mono).foregroundStyle(Theme.muted)
                }
                if d.phase == .converting {
                    Text("Converting \(d.variant.rawValue) on this Mac…").font(Theme.fontXS()).foregroundStyle(Theme.muted)
                    QHint("You can close this sheet: the conversion continues and shows in the status bar. Cancel stops it; Get starts it again.")
                } else {
                    HStack(spacing: 4) {
                        Text("Downloading \(d.variant.rawValue) ·")
                        Text("\(Int((d.bytesPerSecond / 1e6).rounded())) MB/s").font(Theme.mono)
                        Text("· \(d.secondsLeft.map { "about \($0) s left" } ?? "…")\(row.isLocalConversion ? ", then it is converted on this Mac" : ", then each file is checked (SHA-256)")")
                    }.font(Theme.fontXS()).foregroundStyle(Theme.muted)
                    QHint("You can close this sheet: the download continues and shows in the status bar. Cancel keeps what was downloaded; Get resumes there.")
                }
            }
        } else if let x = external {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: Theme.s2) {
                    QProgressBar(fraction: x.fraction)
                    Text("\(ModelsFormat.bytes(x.doneBytes)) / \(ModelsFormat.bytes(x.totalBytes))").font(Theme.mono).foregroundStyle(Theme.muted)
                }
                Text("Downloading \(x.variant.rawValue) in \(x.appName)…").font(Theme.fontXS()).foregroundStyle(Theme.muted)
                QHint("\(x.appName) is downloading this model. It shows as installed here when that finishes; nothing is downloaded twice.")
            }
        } else if case .paused(let v)? = activity {
            Banner(kind: .info, symbol: "pause.circle", strong: "Download paused.",
                   rest: "\(row.title) \(v.rawValue) stopped when you quit. What was downloaded is kept; Resume continues there.",
                   compact: true,
                   trailing: AnyView(Button { models.get(row.id) } label: { QButtonLabel(symbol: "arrow.down", title: "Resume").font(Theme.fontSM()) }
                       .buttonStyle(QButtonStyle(kind: .primary)).disabled(!models.canDownload || models.isInstalling)))
        } else if case .issue(let issue)? = activity {
            issueBanner(issue)
        } else if let inst = row.installedVariant, inst != chosen, !row.isFixed, let size = row.sizes[chosen] {
            QHint("Switch downloads \(chosen.rawValue) (\(ModelsFormat.bytes(size))), then removes \(inst.rawValue) from \(models.app.name). Files shared by both precisions (the VAE) are not downloaded again.")
        }
    }

    /// "Pick q6 or q4, or free space." (the precisions of the row that fit), else "Free space and try again."
    func fitAdvice(_ free: Int64) -> String {
        let fits = row.variants.filter { v in v != chosen && (row.sizes[v] ?? .max) <= free }
        guard !fits.isEmpty else { return "Free space, then try again." }
        return "Pick \(fits.map(\.rawValue).joined(separator: " or ")), or free space."
    }

    @ViewBuilder func issueBanner(_ issue: RowIssue) -> some View {
        switch issue {
        case .notEnoughSpace(let needed, let free, let volume):
            Banner(kind: .down, symbol: "internaldrive", strong: "Not enough space on \(volume).",
                   rest: "\(row.title) \(chosen.rawValue) needs \(ModelsFormat.bytes(needed)); \(ModelsFormat.bytes(free)) free. \(fitAdvice(free))",
                   compact: true)
        case .notInCatalogue:
            Banner(kind: .warn, symbol: "exclamationmark.triangle", strong: "Not in the model catalogue.",
                   rest: "Refresh the catalogue and try again.", compact: true)
        case .noCommonVariant:
            Banner(kind: .warn, symbol: "exclamationmark.triangle", strong: "No shared variant.",
                   rest: "The parts of \(row.title) offer different variants; the catalogue needs fixing.", compact: true)
        case .failed(let m):
            Banner(kind: .down, symbol: "exclamationmark.triangle", strong: row.isLocalConversion ? "Conversion failed." : "Download failed.",
                   rest: row.isLocalConversion ? m + " Get tries again." : m, compact: true)
        }
    }
}

private struct AlsoChip: View {
    let app: SuiteApp
    var body: some View {
        HStack(spacing: 6) {
            AppIcon(app: app, size: 16)
            Text("also \(app.name)").font(Theme.fontXS()).foregroundStyle(Theme.muted).lineLimit(1)
        }
        .padding(.leading, 4).padding(.trailing, 9).frame(height: Theme.hTag)
        .background(Capsule().fill(Theme.sunken))
        .overlay(Capsule().strokeBorder(Theme.lineSoft))
        .fixedSize()
    }
}

// MARK: - Remove confirmation

private struct RemoveConfirm: View {
    let models: AppModels
    let prompt: RemovalPrompt

    var message: String {
        if !prompt.stillUsedBy.isEmpty {
            let names = prompt.stillUsedBy.map(\.name)
            let list = names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names.last! : names[0]
            return "\(list) still uses it, so its files stay on this Mac and nothing is freed. \(models.app.name) just stops listing it as installed."
        }
        var s = "No other app uses it: its files are deleted and \(ModelsFormat.bytes(prompt.bytesFreed)) is freed."
        if prompt.keptSharedBytes > 0 {
            s += " The files it shares with another installed model (\(ModelsFormat.bytes(prompt.keptSharedBytes))) stay."
        }
        return s
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(sheetHex: 0x05070a, opacity: 0.45).onTapGesture { models.cancelRemoval() }
            VStack(alignment: .leading, spacing: Theme.s3) {
                Text("Remove \(prompt.title) \(prompt.variant.rawValue) from \(models.app.name)?")
                    .font(Theme.fontMD(.semibold)).foregroundStyle(Theme.text)
                Text(message).font(Theme.fontSM()).foregroundStyle(Theme.muted).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    GridRow {
                        Text("Jobs using it").foregroundStyle(Theme.faint)
                        Text(prompt.queuedJobs == 0 ? "0 in the queue" : "\(prompt.queuedJobs) in the queue — it will ask to Get the model again")
                            .font(Theme.mono).foregroundStyle(Theme.text)
                    }
                    GridRow {
                        Text("To get it back").foregroundStyle(Theme.faint)
                        Text("\(ModelsFormat.bytes(prompt.downloadBytes)) download").font(Theme.mono).foregroundStyle(Theme.text)
                    }
                }.font(Theme.fontXS())
                HStack(spacing: Theme.s2) {
                    Spacer()
                    Button("Cancel") { models.cancelRemoval() }.buttonStyle(QButtonStyle(kind: .ghost)).keyboardShortcut(.cancelAction)
                    Button { Task { _ = try? await models.confirmRemoval() } } label: { QButtonLabel(symbol: "trash", title: "Remove").font(Theme.fontSM()) }
                        .buttonStyle(QButtonStyle(kind: .danger))
                }
            }
            .padding(Theme.s4).frame(width: 440)
            .background(RoundedRectangle(cornerRadius: Theme.radiusXl).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusXl).strokeBorder(Theme.line))
            .shadow(color: .black.opacity(0.75), radius: 32, y: 24)
            .padding(.top, 120)
        }
    }
}

// MARK: - License step

private struct LicenseStep: View {
    let models: AppModels
    let request: LicenseRequest
    @State private var accepted = false
    @State private var token = ""

    var row: ModelRow? { models.row(request.rowId) }
    var chosen: Variant { models.selection[request.rowId] ?? .native }
    var requiresAcceptance: Bool { !request.content.reviewOnly && request.content.checkboxText != "" }
    var canGo: Bool { (!requiresAcceptance || accepted) && (!request.needsHFSignIn || request.hfSignedIn) }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(app: models.app) {
                Text(request.content.title).font(Theme.fontLG(.semibold)).foregroundStyle(Theme.text)
                QFlowLayout(spacing: 6) {
                    QTag(request.content.licenseName, style: .warn, icon: "doc.text")
                    QTag(request.content.converted ? "Converted on this Mac" : "Published by Quantum Suite" + (chosen == .native ? "" : " · quantized"))
                    if request.needsHFSignIn { QTag("Hugging Face sign-in") }
                }
            }
            HuggingScroll(limit: 640) {
                VStack(alignment: .leading, spacing: Theme.s2) {
                    if let label = request.content.label {
                        Banner(kind: .warn, symbol: "exclamationmark.triangle", strong: label,
                               rest: "The license is saved with the model and stays readable from this sheet and the Portal.")
                    } else {
                        Banner(kind: .warn, symbol: "exclamationmark.triangle", strong: "Read the license before you get this model.",
                               rest: "It is saved with the model and stays readable from this sheet and the Portal.")
                    }
                    if request.needsHFSignIn { steps }
                    licenseText
                    if let row, row.variants.count > 1 { precision(row) }
                    Button { accepted.toggle() } label: {
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 5).fill(accepted ? Theme.accent : .clear)
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(accepted ? Theme.accent : Theme.faint, lineWidth: 1.5))
                                .overlay(Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.onAccent).opacity(accepted ? 1 : 0))
                                .frame(width: 18, height: 18).padding(.top, 1)
                            Text(request.content.checkboxText).font(Theme.fontSM()).foregroundStyle(Theme.muted)
                                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).padding(.top, 2)
                }
                .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s3)
            }
            HStack(spacing: Theme.s2) {
                if let row, row.isLocalConversion, let size = row.sizes[chosen] {
                    (Text(ModelsFormat.bytes(row.downloadSizes[chosen] ?? 0)).foregroundColor(Theme.muted).fontWeight(.medium) + Text(" download, ")
                     + Text(ModelsFormat.bytes(size)).foregroundColor(Theme.muted).fontWeight(.medium) + Text(" converted · ")
                     + Text(ModelsFormat.bytes(models.effectiveFreeBytes)).foregroundColor(Theme.muted).fontWeight(.medium)
                     + Text(" free on \(models.effectiveVolumeName)")).font(Theme.fontXS()).foregroundStyle(Theme.faint)
                } else if let row, let size = row.sizes[chosen] {
                    (Text(ModelsFormat.bytes(size)).foregroundColor(Theme.muted).fontWeight(.medium) + Text(" download · ")
                     + Text(ModelsFormat.bytes(models.effectiveFreeBytes)).foregroundColor(Theme.muted).fontWeight(.medium)
                     + Text(" free on \(models.effectiveVolumeName)")).font(Theme.fontXS()).foregroundStyle(Theme.faint)
                }
                Spacer()
                Button("Back") { models.declineLicense() }.buttonStyle(QButtonStyle(kind: .ghost)).keyboardShortcut(.cancelAction)
                Button(request.content.acceptTitle) { models.acceptLicense() }
                    .buttonStyle(QButtonStyle(kind: .primary)).disabled(!canGo)
            }
            .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
            .overlay(alignment: .top) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
        }
    }

    var steps: some View {
        HStack(alignment: .top, spacing: Theme.s2) {
            step(symbol: "doc.text", title: "1 · Accept the license", detail: "below, once for every suite app")
            VStack(alignment: .leading, spacing: 6) {
                step(symbol: "arrow.up.forward.app", title: "2 · Sign in to Hugging Face",
                     detail: request.hfSignedIn ? "signed in" : "the publisher requires it; paste a read token")
                if !request.hfSignedIn {
                    HStack(spacing: 6) {
                        SecureField("hf_…", text: $token).textFieldStyle(.plain).font(Theme.mono).padding(.horizontal, 10)
                            .frame(height: Theme.hS).background(RoundedRectangle(cornerRadius: Theme.radiusSeg).fill(Theme.bg))
                        Button("Save") { models.saveHFToken(token); token = "" }.buttonStyle(QButtonStyle(kind: .normal)).disabled(token.isEmpty)
                    }
                }
            }
        }
    }

    func step(symbol: String, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) { Image(systemName: symbol).font(Theme.icon(Theme.iconS)); Text(title).font(Theme.fontSM(.semibold)) }.foregroundStyle(Theme.text)
            Text(detail).font(Theme.fontXS()).foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(Theme.sunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.lineSoft))
    }

    var licenseText: some View {
        ScrollView {
            Group {
                if let t = request.text { Text(t) }
                else if let url = request.content.licenseURL {
                    Text("The license text is not available offline. Read it at ") + Text(url.absoluteString).foregroundColor(Theme.accent)
                } else { Text("The license text is not available.") }
            }
            .font(.system(size: 12, design: .monospaced)).lineSpacing(4).foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 14).textSelection(.enabled)
        }
        .frame(height: 210)
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(Theme.sunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.line))
    }

    func precision(_ row: ModelRow) -> some View {
        HStack(spacing: Theme.s3) {
            QHeaderLabel("Precision")
            HStack(spacing: 0) {
                ForEach(row.variants, id: \.self) { v in
                    Button { models.select(row.id, v) } label: {
                        Text("\(v.rawValue)\(row.sizes[v].map { " · " + ModelsFormat.bytes($0) } ?? "")")
                            .font(Theme.fontSM()).foregroundStyle(chosen == v ? Theme.text : Theme.muted)
                            .padding(.horizontal, 10).frame(height: Theme.hL - 6)
                            .background(RoundedRectangle(cornerRadius: Theme.radiusSeg).fill(chosen == v ? Theme.raised : .clear))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            .padding(2).frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line))
            Spacer()
        }
    }
}

extension Color {
    /// sRGB colour from 0xRRGGBB (the mockup's one-off tints that have no `Theme` token).
    init(sheetHex hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255, opacity: opacity)
    }
}
