import Foundation

/// Untrusted JSON from the CLI. Integers, floats and booleans stay distinct,
/// as Python's `type(x) is int` checks require, and objects keep their order.
public enum JSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    /// A float, or an integer that does not fit in 64 bits.
    case double(Double)
    case string(String)
    case array([JSON])
    case object(JSONObject)

    public subscript(key: String) -> JSON? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var object: JSONObject? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var string: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var array: [JSON]? {
        if case .array(let a) = self { return a }
        return nil
    }

    /// Exactly an integer, never a boolean or a float.
    public var int: Int64? {
        if case .int(let i) = self { return i }
        return nil
    }

    /// Exactly a boolean.
    public var bool: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    /// Python truthiness.
    public var truthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .object(let o): return !o.isEmpty
        }
    }
}

/// An ordered JSON object. A duplicate key keeps its first position and its
/// last value, as a Python dict built by `json.loads` does.
public struct JSONObject: Sendable, Equatable {
    public private(set) var keys: [String] = []
    private var values: [String: JSON] = [:]

    public init() {}

    public init(_ pairs: [(String, JSON)]) {
        for (k, v) in pairs { self[k] = v }
    }

    public subscript(key: String) -> JSON? {
        get { values[key] }
        set {
            if let newValue {
                if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public func has(_ key: String) -> Bool { values[key] != nil }
    public var isEmpty: Bool { keys.isEmpty }
    public var count: Int { keys.count }
    public var pairs: [(String, JSON)] { keys.map { ($0, values[$0]!) } }

    public static func == (a: JSONObject, b: JSONObject) -> Bool {
        a.values == b.values
    }
}

public struct JSONError: Error {}

// MARK: - Parsing

extension JSON {
    static let maxDepth = 512

    /// Parse strict RFC 8259 JSON surrounded by optional whitespace.
    public static func parse(_ data: Data) throws -> JSON {
        // Python rejects input that is not valid UTF-8 before parsing.
        guard String(data: data, encoding: .utf8) != nil else { throw JSONError() }
        var parser = Parser(bytes: [UInt8](data))
        parser.skip()
        let value = try parser.value(depth: 0)
        parser.skip()
        guard parser.i == parser.bytes.count else { throw JSONError() }
        return value
    }

    public static func parse(_ text: String) throws -> JSON {
        try parse(Data(text.utf8))
    }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0

        mutating func skip() {
            while i < bytes.count, [0x20, 0x09, 0x0a, 0x0d].contains(bytes[i]) { i += 1 }
        }

        mutating func expect(_ literal: String) throws {
            for b in literal.utf8 {
                guard i < bytes.count, bytes[i] == b else { throw JSONError() }
                i += 1
            }
        }

        mutating func value(depth: Int) throws -> JSON {
            guard depth < JSON.maxDepth, i < bytes.count else { throw JSONError() }
            switch bytes[i] {
            case UInt8(ascii: "{"):
                i += 1
                var object = JSONObject()
                skip()
                if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object(object) }
                while true {
                    skip()
                    guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw JSONError() }
                    let key = try string()
                    skip()
                    try expect(":")
                    skip()
                    object[key] = try value(depth: depth + 1)
                    skip()
                    guard i < bytes.count else { throw JSONError() }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(object) }
                    throw JSONError()
                }
            case UInt8(ascii: "["):
                i += 1
                var array: [JSON] = []
                skip()
                if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array(array) }
                while true {
                    skip()
                    array.append(try value(depth: depth + 1))
                    skip()
                    guard i < bytes.count else { throw JSONError() }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(array) }
                    throw JSONError()
                }
            case UInt8(ascii: "\""):
                return .string(try string())
            case UInt8(ascii: "t"):
                try expect("true"); return .bool(true)
            case UInt8(ascii: "f"):
                try expect("false"); return .bool(false)
            case UInt8(ascii: "n"):
                try expect("null"); return .null
            default:
                return try number()
            }
        }

        mutating func number() throws -> JSON {
            let start = i
            var float = false
            if i < bytes.count, bytes[i] == UInt8(ascii: "-") { i += 1 }
            guard i < bytes.count else { throw JSONError() }
            if bytes[i] == UInt8(ascii: "0") {
                i += 1
            } else if (0x31...0x39).contains(bytes[i]) {
                while i < bytes.count, (0x30...0x39).contains(bytes[i]) { i += 1 }
            } else {
                throw JSONError()
            }
            if i < bytes.count, bytes[i] == UInt8(ascii: ".") {
                float = true
                i += 1
                let digits = i
                while i < bytes.count, (0x30...0x39).contains(bytes[i]) { i += 1 }
                guard i > digits else { throw JSONError() }
            }
            if i < bytes.count, bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
                float = true
                i += 1
                if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
                let digits = i
                while i < bytes.count, (0x30...0x39).contains(bytes[i]) { i += 1 }
                guard i > digits else { throw JSONError() }
            }
            let text = String(decoding: bytes[start..<i], as: UTF8.self)
            if !float, let value = Int64(text) { return .int(value) }
            return .double(Double(text) ?? .infinity)
        }

        mutating func hex4() throws -> UInt32 {
            guard i + 4 <= bytes.count else { throw JSONError() }
            var v: UInt32 = 0
            for _ in 0..<4 {
                let c = bytes[i]
                let d: UInt32
                switch c {
                case 0x30...0x39: d = UInt32(c - 0x30)
                case 0x61...0x66: d = UInt32(c - 0x61 + 10)
                case 0x41...0x46: d = UInt32(c - 0x41 + 10)
                default: throw JSONError()
                }
                v = v * 16 + d
                i += 1
            }
            return v
        }

        mutating func string() throws -> String {
            i += 1  // opening quote
            var scalars = String.UnicodeScalarView()
            var run = i
            func flush(_ end: Int) throws {
                if end > run {
                    scalars.append(contentsOf: String(decoding: bytes[run..<end], as: UTF8.self).unicodeScalars)
                }
            }
            while true {
                guard i < bytes.count else { throw JSONError() }
                let c = bytes[i]
                if c == UInt8(ascii: "\"") {
                    try flush(i)
                    i += 1
                    return String(scalars)
                }
                if c < 0x20 { throw JSONError() }
                if c == UInt8(ascii: "\\") {
                    try flush(i)
                    i += 1
                    guard i < bytes.count else { throw JSONError() }
                    let e = bytes[i]
                    i += 1
                    switch e {
                    case UInt8(ascii: "\""): scalars.append("\"")
                    case UInt8(ascii: "\\"): scalars.append("\\")
                    case UInt8(ascii: "/"): scalars.append("/")
                    case UInt8(ascii: "b"): scalars.append("\u{08}")
                    case UInt8(ascii: "f"): scalars.append("\u{0c}")
                    case UInt8(ascii: "n"): scalars.append("\n")
                    case UInt8(ascii: "r"): scalars.append("\r")
                    case UInt8(ascii: "t"): scalars.append("\t")
                    case UInt8(ascii: "u"):
                        var code = try hex4()
                        if (0xD800...0xDBFF).contains(code), i + 6 <= bytes.count,
                           bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                            let save = i
                            i += 2
                            let low = try hex4()
                            if (0xDC00...0xDFFF).contains(low) {
                                code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                            } else {
                                i = save
                            }
                        }
                        // Lone surrogates cannot live in a Swift string.
                        scalars.append(Unicode.Scalar(code) ?? "\u{FFFD}")
                    default:
                        throw JSONError()
                    }
                    run = i
                    continue
                }
                i += 1
            }
        }
    }
}

// MARK: - Encoding

extension JSON {
    /// Python's `json.dumps(value, separators=(",", ":"))` with `ensure_ascii`.
    public func compact() -> String {
        var out = ""
        encode(into: &out, item: ",", key: ":")
        return out
    }

    /// Python's default `json.dumps(value)` separators.
    public func spaced() -> String {
        var out = ""
        encode(into: &out, item: ", ", key: ": ")
        return out
    }

    /// The length that `len(json.dumps(...))` reports for this value.
    public var compactLength: Int { compact().utf8.count }

    private func encode(into out: inout String, item: String, key: String) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d):
            if d.isNaN { out += "NaN" } else if d.isInfinite { out += d < 0 ? "-Infinity" : "Infinity" }
            else { out += String(d) }
        case .string(let s): JSON.quote(s, into: &out)
        case .array(let a):
            out += "["
            for (n, v) in a.enumerated() {
                if n > 0 { out += item }
                v.encode(into: &out, item: item, key: key)
            }
            out += "]"
        case .object(let o):
            out += "{"
            for (n, (k, v)) in o.pairs.enumerated() {
                if n > 0 { out += item }
                JSON.quote(k, into: &out)
                out += key
                v.encode(into: &out, item: item, key: key)
            }
            out += "}"
        }
    }

    static func quote(_ s: String, into out: inout String) {
        out += "\""
        for unit in s.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5c: out += "\\\\"
            case 0x0a: out += "\\n"
            case 0x0d: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0c: out += "\\f"
            case 0x20...0x7e: out.unicodeScalars.append(Unicode.Scalar(UInt8(unit)))
            default:
                let hex = String(unit, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            }
        }
        out += "\""
    }

    // Convenience builders.
    public static func strings(_ values: [String]) -> JSON { .array(values.map { .string($0) }) }
    public static func dict(_ pairs: [(String, JSON)]) -> JSON { .object(JSONObject(pairs)) }
}
