import Foundation

/// The prompt format a rewriter serves. It is detected from the model's files (the `stylus.json` marker), never from the
/// job's model id: one job shape serves the store rewriter, a developer's custom folder and Stylus.
public enum PromptFormat: Equatable, Sendable {
    /// Any model that is not Stylus (a custom rewriter folder without a `stylus.json` marker): the app's own system prompts for generic models.
    case generic
    /// Stylus: one verbatim system prompt and a `Target:` line in the user turn (`StylusFormat`).
    case stylus

    /// The format the files at `markerURL` select: a `stylus.json` marker with the supported `promptFormat` is Stylus; no marker
    /// (or no URL) is the generic format; a marker with any other `promptFormat`, or an invalid one, is an error.
    public static func detect(markerURL: URL?) throws -> PromptFormat {
        guard let marker = try StylusMarker.load(from: markerURL) else { return .generic }
        guard marker.promptFormat == StylusMarker.supportedPromptFormat else {
            throw StylusMarkerError.unknownPromptFormat(marker.promptFormat)
        }
        return .stylus
    }
}

/// The `stylus.json` marker a Stylus weights folder ships (`{"model": …, "version": …, "promptFormat": …}`).
public struct StylusMarker: Equatable, Sendable {
    /// The marker's file name inside the model folder.
    public static let fileName = "stylus.json"
    /// The logical path of the marker in a job's `files` map (a store job carries it as `model/stylus.json`).
    public static let logicalPath = "model/" + fileName
    /// The only prompt format value the engines serve.
    public static let supportedPromptFormat = 1

    public let model: String
    public let version: String
    public let promptFormat: Int

    public init(model: String, version: String, promptFormat: Int) {
        self.model = model
        self.version = version
        self.promptFormat = promptFormat
    }

    /// Parses marker bytes; anything else is an error.
    public static func parse(data: Data) throws -> StylusMarker {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let model = obj["model"] as? String, !model.isEmpty,
              let promptFormat = obj["promptFormat"] as? Int
        else {
            throw StylusMarkerError.invalid
        }
        let version = (obj["version"] as? String) ?? ""
        return StylusMarker(model: model, version: version, promptFormat: promptFormat)
    }

    /// Reads the marker at `url`; nil when there is no URL or the file is absent (the generic format).
    public static func load(from url: URL?) throws -> StylusMarker? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try parse(data: Data(contentsOf: url))
    }
}

public enum StylusMarkerError: Error, LocalizedError, Equatable {
    case invalid
    case unknownPromptFormat(Int)

    public var errorDescription: String? {
        switch self {
        case .invalid:
            return "'stylus.json' is not a valid marker (expected {\"model\": …, \"version\": …, \"promptFormat\": …})"
        case .unknownPromptFormat(let value):
            return "'stylus.json' names promptFormat \(value); this engine serves promptFormat \(StylusMarker.supportedPromptFormat)"
        }
    }
}

/// Stylus's prompt format (QuantumStylus/docs/HF-USAGE.md): the verbatim system prompt and the `Target:` user turn. Which targets
/// exist, their options and their token budgets are the apps' data.
public enum StylusFormat {
    /// The system prompt, verbatim: Stylus was trained on exactly this text.
    public static let systemPrompt = "You are Stylus, a prompt rewriter for generative models. The first line names the target model and its options; rewrite the request that follows into the prompt that model expects. Output only that prompt."

    /// Stylus answers a request it refuses with one fixed line starting `Refused:` (HF-USAGE.md, layer 2 of the minors-safety policy).
    /// That line is not a prompt: an engine that gets it back fails the rewrite with `refusalNote` instead of using it.
    public static let refusalPrefix = "Refused:"

    /// What the user reads when Stylus refused the request.
    public static let refusalNote = "Stylus doesn't write nude or sexual depictions of minors, so this request was not rewritten."

    /// Whether `reply` is Stylus's refusal line.
    public static func isRefusal(_ reply: String) -> Bool {
        reply.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(refusalPrefix)
    }

    /// The user turn: the target line (`Target: ltx, 5 s`), one blank line, the idea. `options` follow the target, in order.
    public static func userTurn(target: String, options: [String] = [], idea: String) -> String {
        "Target: \(([target] + options).joined(separator: ", "))\n\n\(idea)"
    }
}
