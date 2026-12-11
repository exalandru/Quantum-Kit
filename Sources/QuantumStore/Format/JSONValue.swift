import Foundation

/// A JSON tree restricted to what the store formats use. Non-integer numbers are unrepresentable.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue: Codable {
    /// Decodes from any decoder. The cases are probed in order with `try?`, so the failure of a probe is never the
    /// failure reported: when no case fits, the error names the value's real problem (a number that is not an
    /// integer, with the number and its path), not the last case tried ("Expected Array but found a dictionary").
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int64.self) { self = .int(i); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        // A container: its real failure is the probe error that is not a mere kind mismatch (an array probe on an object
        // reports "found a dictionary"; that is the wrong probe, not the problem).
        var probeErrors: [Error] = []
        do { self = .array(try c.decode([JSONValue].self)); return } catch { probeErrors.append(error) }
        do { self = .object(try c.decode([String: JSONValue].self)); return } catch { probeErrors.append(error) }
        if let real = probeErrors.first(where: { !JSONValue.isKindMismatch($0) }) { throw real }
        if let d = try? c.decode(Double.self) {
            throw DecodingError.dataCorruptedError(
                in: c, debugDescription: "\(JSONValue.describeNumber(d)) is not an integer; the store formats allow integers only")
        }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
    }

    /// A probe that failed only because the value is not of the probed kind (`typeMismatch` at the probe's own level).
    private static func isKindMismatch(_ error: Error) -> Bool {
        if case DecodingError.typeMismatch = error { return true }
        return false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

extension JSONValue {
    /// Parses JSON bytes. Throws on malformed JSON or on any non-integer number; the error names the path
    /// (`requirements[2].app`) and the value that does not fit. Integral numbers written with an exponent (`1e3`) are
    /// accepted and become integers. No probing, so nothing is thrown and swallowed on the way.
    public init(jsonData: Data) throws {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed]) } catch {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Malformed JSON", underlyingError: error))
        }
        self = try JSONValue.convert(object, path: [])
    }

    private struct Key: CodingKey {
        var stringValue: String; var intValue: Int?
        init(stringValue: String) { self.stringValue = stringValue; intValue = nil }
        init(intValue: Int) { self.intValue = intValue; stringValue = String(intValue) }
    }

    static func describeNumber(_ d: Double) -> String { "number \(d)" }

    private static func convert(_ any: Any, path: [CodingKey]) throws -> JSONValue {
        switch any {
        case is NSNull:
            return .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            let type = String(cString: n.objCType)
            if type == "d" || type == "f" {
                let d = n.doubleValue
                if d == d.rounded(), d >= -9.223372036854775808e18, d < 9.223372036854775808e18 { return .int(Int64(d)) }
                throw DecodingError.dataCorrupted(.init(
                    codingPath: path, debugDescription: "\(describeNumber(d)) is not an integer in the Int64 range; the store formats allow integers only"))
            }
            if type == "Q", n.uint64Value > UInt64(Int64.max) {
                throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "integer \(n.uint64Value) is larger than Int64.max"))
            }
            return .int(n.int64Value)
        case let s as String:
            return .string(s)
        case let a as [Any]:
            return .array(try a.enumerated().map { try convert($1, path: path + [Key(intValue: $0)]) })
        case let o as [String: Any]:
            var out: [String: JSONValue] = [:]
            for (k, v) in o { out[k] = try convert(v, path: path + [Key(stringValue: k)]) }
            return .object(out)
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "Unsupported JSON value of type \(type(of: any))"))
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}
