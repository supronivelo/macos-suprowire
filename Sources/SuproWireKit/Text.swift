import Foundation

/// Python string semantics used by the plugin's bridge, by code point.
enum PyText {
    /// `str.isspace()` for one code point.
    static func isSpace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a,
             0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
            return true
        default:
            return false
        }
    }

    /// `str.isprintable()` for one code point: no control, format, surrogate,
    /// private-use, unassigned or separator characters other than ASCII space.
    static func isPrintable(_ s: Unicode.Scalar) -> Bool {
        if s.value == 0x20 { return true }
        switch s.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned,
             .lineSeparator, .paragraphSeparator, .spaceSeparator:
            return false
        default:
            return true
        }
    }

    /// `str.strip()`.
    static func strip(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var start = 0, end = scalars.count
        while start < end, isSpace(scalars[start]) { start += 1 }
        while end > start, isSpace(scalars[end - 1]) { end -= 1 }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    /// `text[:n]` by code point.
    static func prefix(_ text: String, _ n: Int) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: text.unicodeScalars.prefix(n))
        return String(view)
    }

    static func count(_ text: String) -> Int { text.unicodeScalars.count }

    static func filter(_ text: String, _ keep: (Unicode.Scalar) -> Bool) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: text.unicodeScalars.filter(keep))
        return String(view)
    }

    /// `" ".join(text.split())`.
    static func collapse(_ text: String) -> String {
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for s in text.unicodeScalars {
            if isSpace(s) {
                if !current.isEmpty { words.append(String(current)); current = .init() }
            } else {
                current.append(s)
            }
        }
        if !current.isEmpty { words.append(String(current)) }
        return words.joined(separator: " ")
    }

    /// `PurePosixPath(text).name`.
    static func baseName(_ text: String) -> String {
        text.split(separator: "/", omittingEmptySubsequences: true)
            .filter { $0 != "." }.last.map(String.init) ?? ""
    }
}

/// The name of a computer, cleaned as the client does in `src/computer.rs`.
/// `Tests/SuproWireKitTests/Fixtures/computer_names.json` has the shared cases.
enum ComputerName {
    static let limit = 64

    /// Controls and invisible marks that can reorder or hide text. The joiners
    /// U+200C and U+200D stay, because emoji and some scripts need them.
    private static func isHidden(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x061c, 0x200b, 0x200e, 0x200f, 0x202a...0x202e, 0x2060, 0x2066...0x2069, 0xfeff: return true
        default: return s.properties.generalCategory == .control
        }
    }

    /// One line of at most 64 code points, or an empty string if nothing is left.
    static func clean(_ value: String?) -> String {
        guard let value else { return "" }
        var name = String.UnicodeScalarView()
        var count = 0
        var space = false
        for s in value.unicodeScalars {
            // Line breaks are white space first and controls second.
            if s.properties.isWhitespace {
                space = count > 0
            } else if !isHidden(s) {
                // A space that would end the name is left out.
                guard count + (space ? 2 : 1) <= limit else { break }
                if space { name.append(" "); count += 1; space = false }
                name.append(s)
                count += 1
            }
        }
        return String(name)
    }
}

/// Address and identifier checks shared by the bridge and the model.
public enum Address {
    /// `[a-z][a-z0-9_-]{0,31}` with ASCII letters only.
    public static func isName(_ value: Substring) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...32).contains(bytes.count), (0x61...0x7a).contains(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy {
            (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5f || $0 == 0x2d
        }
    }

    public static func isName(_ value: String) -> Bool { isName(Substring(value)) }

    /// `owner/name` or `owner/namespace/name`, where the namespace is never `default`.
    public static func valid(_ value: String) -> Bool {
        guard value.utf8.count <= 98 else { return false }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3, parts.allSatisfy(isName) else { return false }
        return parts.count == 2 || parts[1] != "default"
    }

    public static func valid(_ value: JSON?) -> Bool {
        guard let s = value?.string else { return false }
        return valid(s)
    }

    public static func namespace(_ agent: String) -> String {
        let parts = agent.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 3 ? String(parts[1]) : "default"
    }

    public static func owner(_ agent: String) -> String {
        String(agent.split(separator: "/", omittingEmptySubsequences: false).first ?? "")
    }

    /// The canonical lowercase form that `str(UUID(value)) == value` accepts.
    public static func uuid(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for (n, b) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(n) {
                if b != 0x2d { return false }
            } else if !((0x30...0x39).contains(b) || (0x61...0x66).contains(b)) {
                return false
            }
        }
        return true
    }

    public static func uuid(_ value: JSON?) -> Bool {
        guard let s = value?.string else { return false }
        return uuid(s)
    }

    /// A 32-character lowercase hex capture token.
    public static func token(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 32 && bytes.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}
