import Foundation

/// The rules for updating this app from its GitHub releases. Everything here
/// is pure or injected, so the tests run on Linux. `Updater.swift` in the app
/// downloads, reads the signature and replaces the bundle.

/// Only these static codes may reach the UI.
public struct UpdateError: Error, Equatable, Sendable {
    public let code: String
    public init(_ code: String) { self.code = code }

    public static func code(_ error: Error) -> String { (error as? UpdateError)?.code ?? "failed" }
}

/// A stable version `X.Y.Z`. Anything else is not a version of this app.
public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(_ major: Int, _ minor: Int, _ patch: Int) {
        (self.major, self.minor, self.patch) = (major, minor, patch)
    }

    public init?(_ text: String) {
        guard let numbers = AppVersion.numbers(text), numbers.count == 3 else { return nil }
        self.init(numbers[0], numbers[1], numbers[2])
    }

    /// ASCII digits without leading zeros, separated by single dots.
    static func numbers(_ text: String) -> [Int]? {
        var numbers: [Int] = []
        for part in text.utf8.split(separator: 0x2e, omittingEmptySubsequences: false) {
            guard (1...5).contains(part.count), part.allSatisfy({ (0x30...0x39).contains($0) }),
                  part.count == 1 || part.first != 0x30, let number = Int(String(decoding: part, as: UTF8.self))
            else { return nil }
            numbers.append(number)
        }
        return numbers
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }
}

/// The latest stable release. GitHub's answer provides the version and the
/// size only. Every URL is built here from the parsed version.
public struct Release: Equatable, Sendable {
    public static let repository = "supronivelo/macos-suprowire"
    /// GitHub leaves drafts and pre-releases out of this answer.
    public static let latest = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    public static let maxAnswer = 1024 * 1024
    public static let maxSums = 64 * 1024
    public static let maxZip = 64 * 1024 * 1024
    public static let sumsName = "SHA256SUMS"

    public let version: AppVersion
    public let size: Int

    public init(version: AppVersion, size: Int) {
        self.version = version
        self.size = size
    }

    public var zipName: String { "SuproWire-\(version).zip" }
    public var zip: URL { asset(zipName) }
    public var sums: URL { asset(Release.sumsName) }
    /// For a manual download.
    public var page: URL { URL(string: "https://github.com/\(Release.repository)/releases/tag/v\(version)")! }
    public static let page = URL(string: "https://github.com/\(repository)/releases/latest")!

    private func asset(_ name: String) -> URL {
        URL(string: "https://github.com/\(Release.repository)/releases/download/v\(version)/\(name)")!
    }

    public static func parse(_ data: Data) throws -> Release {
        guard let answer = (try? JSON.parse(data))?.object, let tag = answer["tag_name"]?.string else {
            throw UpdateError("network")
        }
        guard answer["draft"] == .bool(false), answer["prerelease"] == .bool(false), tag.hasPrefix("v"),
              let version = AppVersion(String(tag.dropFirst())) else { throw UpdateError("incomplete") }
        let wanted = Release(version: version, size: 0)
        func sizes(_ name: String) -> [Int64] {
            (answer["assets"]?.array ?? []).compactMap(\.object)
                .filter { $0["name"]?.string == name && $0["state"]?.string == "uploaded" }
                .compactMap { $0["size"]?.int }
        }
        let zips = sizes(wanted.zipName)
        guard zips.count == 1, sizes(sumsName).count == 1, (1...Int64(maxZip)).contains(zips[0]) else {
            throw UpdateError("incomplete")
        }
        return Release(version: version, size: Int(zips[0]))
    }

    /// The updater talks to GitHub only. Release files redirect to its storage.
    public static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host == "api.github.com" || host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }
}

/// The `SHA256SUMS` file that `scripts/bundle.sh` writes with `shasum -a 256`.
public enum Checksums {
    /// The only hash for `name`. Throws if it is missing or listed twice.
    public static func find(_ name: String, in data: Data) throws -> String {
        guard let text = String(data: data, encoding: .utf8) else { throw UpdateError("checksum") }
        var found: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let hash = line.prefix(64)
            guard hash.utf8.count == 64, hash.utf8.allSatisfy({
                (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
            }) else { continue }
            let rest = line.dropFirst(64)
            if rest == "  " + name || rest == " *" + name { found.append(String(hash)) }
        }
        guard found.count == 1 else { throw UpdateError("checksum") }
        return found[0]
    }

    public static func matches(_ data: Data, _ hash: String) -> Bool {
        SHA256.hex(Array(data)) == hash
    }
}

// MARK: Compatibility with the client

/// What a version of this app can read from the client. Each release declares
/// it in its signed `Info.plist`, so no separate file can be missing or differ.
public struct Compatibility: Equatable, Sendable {
    public let minimumClient: AppVersion
    /// `schema` of `suprowire status --json`.
    public let statusSchemas: [Int64]
    /// `user_version` of the pairing database.
    public let databaseSchemas: [Int64]

    public init(minimumClient: AppVersion, statusSchemas: [Int64], databaseSchemas: [Int64]) {
        self.minimumClient = minimumClient
        self.statusSchemas = statusSchemas
        self.databaseSchemas = databaseSchemas
    }

    /// What this build reads. `UpdateTests` compares it with `Packaging/Info.plist`.
    public static let current = Compatibility(minimumClient: AppVersion(3, 0, 0), statusSchemas: [3],
                                              databaseSchemas: [8])

    public static let keys = (client: "SuproWireMinimumClient", status: "SuproWireStatusSchemas",
                              database: "SuproWireDatabaseSchemas")

    /// Nil if the bundle does not declare all three values.
    public init?(info: [String: Any]) {
        guard let client = (info[Compatibility.keys.client] as? String).flatMap({ AppVersion($0) }),
              let status = Compatibility.schemas(info[Compatibility.keys.status]),
              let database = Compatibility.schemas(info[Compatibility.keys.database]) else { return nil }
        self.init(minimumClient: client, statusSchemas: status, databaseSchemas: database)
    }

    private static func schemas(_ value: Any?) -> [Int64]? {
        guard let list = value as? [Any], (1...64).contains(list.count) else { return nil }
        let numbers = list.compactMap { ($0 as? NSNumber)?.int64Value }
        return numbers.count == list.count ? numbers : nil
    }

    /// Throws unless an app with these limits reads `client`.
    public func check(_ client: InstalledClient?) throws {
        // Without a client there is nothing to lose. The app asks to install one.
        guard let client else { return }
        guard client.version.atLeast(minimumClient) else { throw UpdateError("client_old") }
        for (schema, known) in [(client.status, statusSchemas), (client.database, databaseSchemas)] {
            switch schema {
            case .absent: break
            case .unreadable: throw UpdateError("client_unknown")
            case .value(let value): if !known.contains(value) { throw UpdateError("client_new") }
            }
        }
    }
}

/// The formats of the installed client, read without interpreting the rest.
public struct InstalledClient: Equatable, Sendable {
    public enum Schema: Equatable, Sendable {
        /// Nothing to read, for example before the first chat connects.
        case absent
        case unreadable
        case value(Int64)
    }

    public let version: ClientVersion
    public let status: Schema
    public let database: Schema

    public init(version: ClientVersion, status: Schema, database: Schema) {
        self.version = version
        self.status = status
        self.database = database
    }
}

extension Wire {
    /// Nil without a client. An older client is asked for its version only.
    public func installedClient() throws -> InstalledClient? {
        let version: ClientVersion
        do {
            version = try client.version()
        } catch let error as WireError where error.code == "missing" {
            return nil
        } catch {
            throw UpdateError("client_unknown")
        }
        guard version.atLeast(Client.minimumVersion) else {
            return InstalledClient(version: version, status: .unreadable, database: .unreadable)
        }
        guard databaseExists else { return InstalledClient(version: version, status: .absent, database: .absent) }
        let status = (try? client.client(["status", "--json"]))?["schema"]?.int
        let database = try? Bindings.schema(environment)
        return InstalledClient(version: version, status: status.map { .value($0) } ?? .unreadable,
                               database: database.map { .value($0) } ?? .unreadable)
    }
}

// MARK: Verification

/// What the signature of an unpacked app says. The app reads it with the
/// Security framework.
public struct BundleFacts: Equatable, Sendable {
    /// The whole bundle is intact and signed with a Developer ID from Apple.
    public var signed: Bool
    public var team: String?
    public var identifier: String?
    /// Apple notarized exactly this code.
    public var notarized: Bool
    public var version: String?
    public var minimumSystem: String?
    public var compatibility: Compatibility?

    public init(signed: Bool, team: String?, identifier: String?, notarized: Bool, version: String?,
                minimumSystem: String?, compatibility: Compatibility?) {
        self.signed = signed
        self.team = team
        self.identifier = identifier
        self.notarized = notarized
        self.version = version
        self.minimumSystem = minimumSystem
        self.compatibility = compatibility
    }

    public static let team = "A2A543D72R"
    public static let identifier = "com.supronivelo.suprowire.menu"

    /// A release build of this app. Only such a copy replaces itself.
    public var isRelease: Bool {
        signed && team == BundleFacts.team && identifier == BundleFacts.identifier
    }
}

/// Finds, verifies and prepares one update. Nothing is installed here.
public struct UpdatePipeline: Sendable {
    public let installed: AppVersion
    /// The running macOS, for example `[15, 3, 1]`.
    public let system: [Int]
    /// Reads at most `limit` bytes from a URL that `Release.allows`.
    public let fetch: @Sendable (_ url: URL, _ limit: Int) throws -> Data
    /// Unpacks a verified zip into a new private folder and returns the app's path.
    public let unpack: @Sendable (Data) throws -> String
    public let inspect: @Sendable (_ path: String) throws -> BundleFacts
    public let client: @Sendable () throws -> InstalledClient?
    /// Removes what `unpack` created.
    public let discard: @Sendable (_ path: String) -> Void

    public init(installed: AppVersion, system: [Int],
                fetch: @escaping @Sendable (URL, Int) throws -> Data,
                unpack: @escaping @Sendable (Data) throws -> String,
                inspect: @escaping @Sendable (String) throws -> BundleFacts,
                client: @escaping @Sendable () throws -> InstalledClient?,
                discard: @escaping @Sendable (String) -> Void) {
        self.installed = installed
        self.system = system
        self.fetch = fetch
        self.unpack = unpack
        self.inspect = inspect
        self.client = client
        self.discard = discard
    }

    /// The latest release if it is newer than this app. Never an older one.
    public func newer() throws -> Release? {
        let release = try Release.parse(fetch(Release.latest, Release.maxAnswer))
        return release.version > installed ? release : nil
    }

    /// Downloads and verifies a release. Returns the path of the unpacked app.
    public func prepare(_ release: Release) throws -> String {
        let expected = try Checksums.find(release.zipName, in: fetch(release.sums, Release.maxSums))
        let zip = try fetch(release.zip, release.size)
        guard zip.count == release.size, Checksums.matches(zip, expected) else { throw UpdateError("checksum") }
        let path = try unpack(zip)
        do {
            try verify(path, release)
        } catch {
            discard(path)
            throw error
        }
        return path
    }

    /// Runs again right before the installation, because the client may have
    /// changed since the download.
    public func verify(_ path: String, _ release: Release) throws {
        let facts = try inspect(path)
        guard facts.signed else { throw UpdateError("signature") }
        guard facts.team == BundleFacts.team else { throw UpdateError("team") }
        guard facts.identifier == BundleFacts.identifier else { throw UpdateError("identifier") }
        guard facts.notarized else { throw UpdateError("notarization") }
        // The signed version counts, not the name of the release or the zip.
        guard let version = facts.version.flatMap({ AppVersion($0) }), version == release.version,
              version > installed else { throw UpdateError("version") }
        guard let minimum = facts.minimumSystem.flatMap({ AppVersion.numbers($0) }) else {
            throw UpdateError("system")
        }
        guard !system.lexicographicallyPrecedes(minimum) else { throw UpdateError("system") }
        guard let compatibility = facts.compatibility else { throw UpdateError("undeclared") }
        try compatibility.check(client())
    }
}
