import Foundation

/// The plugin's translation catalogs, with `%1` and `%2` substitution.
public final class Strings: @unchecked Sendable {
    public static let languages = ["en", "cs"]

    public let language: String
    private let table: [String: String]
    private let fallback: [String: String]

    public init(language: String? = nil) {
        let chosen = language ?? Strings.preferredLanguage()
        self.language = Strings.languages.contains(chosen) ? chosen : "en"
        table = Strings.catalog(self.language)
        fallback = self.language == "en" ? table : Strings.catalog("en")
    }

    /// The first supported language among the user's preferred languages.
    public static func preferredLanguage(_ preferred: [String] = Locale.preferredLanguages) -> String {
        for identifier in preferred {
            let code = String(identifier.prefix { $0 != "-" && $0 != "_" }).lowercased()
            if languages.contains(code) { return code }
        }
        return "en"
    }

    public static func catalog(_ language: String) -> [String: String] {
        guard let url = resource(language), let data = try? Data(contentsOf: url),
              let object = (try? JSON.parse(data))?.object else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in object.pairs {
            if let text = value.string { result[key] = text }
        }
        return result
    }

    /// An app bundle carries the catalogs in `Contents/Resources/i18n`. Look
    /// there first, because SwiftPM's `Bundle.module` stops the process when
    /// its resource bundle is not next to the executable.
    static func resource(_ language: String) -> URL? {
        if let url = Bundle.main.url(forResource: language, withExtension: "json", subdirectory: "i18n") {
            return url
        }
        #if SWIFT_PACKAGE
        return Bundle.module.url(forResource: language, withExtension: "json", subdirectory: "i18n")
        #else
        return nil
        #endif
    }

    public var keys: Set<String> { Set(table.keys) }

    public func has(_ key: String) -> Bool { table[key] != nil }

    /// The text for `key`, then the English text, then `fallback`, then the key.
    public func t(_ key: String, fallback other: String? = nil) -> String {
        table[key] ?? fallback[key] ?? other ?? key
    }

    /// `strings.t(key).arg(a).arg(b)`: each argument replaces the lowest-numbered marker.
    public func t(_ key: String, _ args: String...) -> String {
        Strings.substitute(t(key), args)
    }

    public static func substitute(_ template: String, _ args: [String]) -> String {
        var text = template
        for arg in args {
            var lowest: Int?
            var scan = text[...]
            while let range = scan.range(of: "%") {
                let digits = scan[range.upperBound...].prefix { $0.isASCII && $0.isNumber }.prefix(2)
                if let n = Int(digits), n > 0 { lowest = min(lowest ?? n, n) }
                scan = scan[range.upperBound...]
            }
            guard let lowest else { break }
            text = text.replacingOccurrences(of: "%\(lowest)", with: arg)
        }
        return text
    }

    public func number(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: language)
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}
