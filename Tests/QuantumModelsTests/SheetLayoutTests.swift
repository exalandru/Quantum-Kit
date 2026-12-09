import AppKit
import SwiftUI
import Testing
import QuantumStore
@testable import QuantumModels

/// Lays the real `ModelsSheet` out in an `NSHostingView` inside an offscreen window and reads what the sheet measured of
/// itself (`SheetMetrics`, window coordinates). It proves: the scrolled content never asks for more than `ModelsSheet.width`
/// (what clipped the left edge and the Done button in QIS), and the footer lies inside the host bounds however many rows
/// there are (what pushed the footer below the window). It does not prove pixel appearance.
@MainActor
@Suite(.serialized) struct SheetLayoutTests {
    final class Box { var metrics = SheetMetrics() }

    static let longName = "Gemma 4 E4B (instruction-tuned) with an extremely long published display name that cannot fit a row"
    static let longLicense = "Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International Public License (extended)"
    static let longRole = "Text to image and reference-image edits · 7B image model + 8B text encoder + a long note that goes on and on"

    static func env(rows: Int) async throws -> Env {
        let ids = (0..<rows).map { "m\($0)" }
        let reqs = AppRequirements(models: ids.enumerated().map { i, id in
            AppRequirement(modelId: id, minRelease: 1, defaultVariant: .q8, optional: i % 3 != 0,
                           section: i < rows / 2 ? "Image models" : "Upscale", sectionHint: "install the ones you use", role: Self.longRole)
        })
        return try await Env.make(requirements: reqs) { cat in
            for (i, id) in ids.enumerated() {
                try cat.add(modelId: id, displayName: i % 2 == 0 ? Self.longName : "Model \(i)",
                            license: License(id: "lic\(i)", name: i % 2 == 0 ? Self.longLicense : "Apache-2.0", acceptance: .none, contentFilter: .none),
                            variants: [.q8, .q6, .q4].map { .init(variant: $0, files: [.init(remote: "\(id)/\($0.rawValue).bin", logical: "w.bin", component: "m",
                                                                                                data: MemoryCatalogue.pattern(1_000, seed: UInt8(i)))]) })
            }
        }
    }

    /// Hosts the sheet in a window of `size`, below a 52 pt toolbar like the apps do, and returns what it measured.
    static func measure(_ env: Env, size: CGSize, portalLink: ModelsSheet.PortalLink = .shown) async -> (SheetMetrics, CGSize) {
        let box = Box()
        let root = ZStack(alignment: .top) {
            Color.clear
            ModelsSheet(models: env.models, portalLink: portalLink, onDone: {}).padding(.top, 52)
        }
        .frame(width: size.width, height: size.height)
        .onPreferenceChange(SheetMetricsKey.self) { box.metrics = $0 }
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(60))
        }
        window.contentView = nil
        return (box.metrics, host.fittingSize)
    }

    @Test func twelveLongRowsStayInsideTheHost() async throws {
        let env = try await Self.env(rows: 12); defer { env.cleanup() }
        #expect(env.models.rows.count == 12)
        let size = CGSize(width: 960, height: 700)
        let (m, fitting) = await Self.measure(env, size: size)
        #expect(m.contentWidth > 0 && m.footer != .zero && m.sheet != .zero, "the sheet reported no layout")
        #expect(m.contentWidth <= ModelsSheet.width, "content asks for \(m.contentWidth) pt, sheet is \(ModelsSheet.width)")
        #expect(m.sheet.width <= ModelsSheet.width && m.sheet.minX >= 0 && m.sheet.maxX <= size.width)
        let bounds = CGRect(origin: .zero, size: size)
        #expect(bounds.contains(m.footer), "footer \(m.footer) outside host \(bounds)")
        #expect(m.sheet.maxY <= size.height, "sheet bottom \(m.sheet.maxY) below host \(size.height)")
        #expect(fitting.width <= size.width)
    }

    @Test func fewRowsHugTheirContent() async throws {
        let env = try await Self.env(rows: 2); defer { env.cleanup() }
        let (m, _) = await Self.measure(env, size: CGSize(width: 960, height: 900))
        #expect(m.contentWidth <= ModelsSheet.width && m.footer != .zero)
        #expect(m.sheet.height < 500, "two rows must not fill the window: \(m.sheet.height)")
    }

    @Test func tallerHostsDoNotMakeTheListLongerThanItsCap() async throws {
        let env = try await Self.env(rows: 12); defer { env.cleanup() }
        let (m, _) = await Self.measure(env, size: CGSize(width: 960, height: 1400))
        #expect(m.contentWidth <= ModelsSheet.width && m.footer.maxY <= 1400)
    }
}
