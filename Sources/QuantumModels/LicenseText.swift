import Foundation
import PDFKit

/// Turns a model's license file into the text the license step shows. Licenses come as plain text / Markdown or as PDF
/// (Krea 2's `LICENSE.pdf`); a PDF is shown as its extracted text, never as raw PDF bytes.
public enum LicenseText {
    /// Largest license file read for display (a PDF must be read whole to be parsed).
    public static let maxBytes: Int64 = 4 * 1024 * 1024

    public static func isPDF(_ data: Data) -> Bool { data.starts(with: Array("%PDF-".utf8)) }

    /// Readable text of a license file, or nil when a PDF cannot be parsed (the step then shows its link fallback).
    public static func readable(_ data: Data) -> String? {
        guard isPDF(data) else { return String(decoding: data, as: UTF8.self) }
        guard let text = PDFDocument(data: data)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return text
    }
}
