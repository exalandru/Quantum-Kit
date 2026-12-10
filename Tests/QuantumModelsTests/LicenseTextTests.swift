import AppKit
import Foundation
import Testing
@testable import QuantumModels

@Suite struct LicenseTextTests {
    /// A one-page PDF whose text layer holds `text` (drawn with Core Text through a PDF graphics context).
    static func pdf(_ text: String) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
            .draw(in: CGRect(x: 72, y: 72, width: 468, height: 648))
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    @Test func plainTextIsShownAsIs() {
        #expect(LicenseText.readable(Data("MIT License\n\nPermission is hereby granted".utf8)) == "MIT License\n\nPermission is hereby granted")
    }

    @Test func pdfIsShownAsItsTextNotItsBytes() throws {
        let data = Self.pdf("KREA COMMUNITY LICENSE AGREEMENT")
        #expect(LicenseText.isPDF(data))
        let text = try #require(LicenseText.readable(data))
        #expect(text.contains("KREA COMMUNITY LICENSE AGREEMENT"))
        #expect(!text.contains("%PDF"))
    }

    @Test func unreadablePdfGivesNil() {
        #expect(LicenseText.readable(Data("%PDF-1.4\nnot really a pdf".utf8)) == nil)
    }
}
