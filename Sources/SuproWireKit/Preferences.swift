import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Private preferences for the directory and successful sender pairings.
/// A port of `preferences.py`, stored in `~/Library/Application Support/SuproWire`.
public final class Preferences: @unchecked Sendable {
    /// The last one is from releases before 0.9. Files that hold it stay valid.
    public static let prefixes = ["", "local/", "other/", "team/", "automatic/"]
    public static let maxBytes = 256 * 1024

    public let directory: String
    public var maxFolds = 512 * prefixes.count
    /// Test seam for a failed atomic replace.
    var renameHook: ((String, String) -> Int32)?

    public init(environment: Environment = .current) {
        directory = environment.preferences
    }

    public init(directory: String) {
        self.directory = directory
    }

    public static func fingerprint(_ text: String) -> String { SHA256.hex(text) }

    public func location(_ namespace: String) -> String {
        directory + "/" + Preferences.fingerprint(namespace)
    }

    public var foldsPath: String { directory + "/folds.json" }

    static func isPrivate(_ folder: String) throws -> Bool {
        let info = try lstatInfo(folder)
        return isDirectory(info.st_mode) && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    /// True if the last successful sender for this namespace is `reference`.
    public func matches(_ namespace: String, _ reference: String) -> Bool {
        let path = location(namespace)
        guard (try? Preferences.isPrivate(directory)) == true,
              let info = try? lstatInfo(path), isRegular(info.st_mode),
              let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: 65)
        return data == Data(Preferences.fingerprint(reference).utf8)
    }

    func writePrivate(_ path: String, _ data: Data) throws {
        try makeDirectory()
        guard try Preferences.isPrivate(directory) else { throw CocoaError(.fileWriteNoPermission) }
        var template = Array((directory + "/.tmpXXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let tmp = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        let renamed = written == data.count ? (renameHook ?? { rename($0, $1) })(tmp, path) : -1
        if renamed != 0 {
            unlink(tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func makeDirectory() throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory, isDirectory: &isDir) { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Always leave the send receipt intact, even on a read-only system.
    public func remember(_ namespace: String, _ reference: String) {
        try? writePrivate(location(namespace), Data(Preferences.fingerprint(reference).utf8))
    }

    static func readJSON(_ handle: FileHandle) throws -> JSON {
        let data = handle.readData(ofLength: maxBytes + 1)
        guard data.count <= maxBytes else { throw JSONError() }
        return try JSON.parse(data)
    }

    func readFolds() throws -> JSONObject {
        do {
            guard try Preferences.isPrivate(directory) else { throw CocoaError(.fileReadNoPermission) }
        } catch let error as WireError where error.code == "failed" && !exists(directory) {
            return JSONObject()
        }
        guard exists(foldsPath) || isSymlink(foldsPath) else { return JSONObject() }
        let info = try lstatInfo(foldsPath)
        guard isRegular(info.st_mode), info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_nlink == 1 else { throw CocoaError(.fileReadNoPermission) }
        guard let handle = FileHandle(forReadingAtPath: foldsPath) else { throw CocoaError(.fileReadUnknown) }
        defer { try? handle.close() }
        guard let data = try Preferences.readJSON(handle).object, data.count <= maxFolds else { throw JSONError() }
        for (key, value) in data.pairs {
            guard isDigest(key), value.bool != nil else { throw JSONError() }
        }
        return data
    }

    /// Resolve opaque preferences only for namespaces in the current directory.
    public func loadFolds<S: Sequence>(_ namespaces: S) -> [String: Bool] where S.Element == String {
        guard let saved = try? readFolds(), !saved.isEmpty else { return [:] }
        var folded: [String: Bool] = [:]
        for ns in namespaces {
            guard Address.isName(ns) else { continue }
            for prefix in Preferences.prefixes {
                let key = prefix + ns
                if let value = saved[Preferences.fingerprint(key)]?.bool { folded[key] = value }
            }
            if folded.count == saved.count { break }
        }
        return folded
    }

    /// Merge explicit choices without forgetting groups missing from this directory.
    public func saveFolds(_ changes: [(String, Bool)]) throws {
        guard changes.count <= maxFolds else { throw JSONError() }
        for (key, _) in changes {
            let slash = key.lastIndex(of: "/")
            let prefix = slash.map { String(key[...$0]) } ?? ""
            let ns = slash.map { String(key[key.index(after: $0)...]) } ?? key
            guard Preferences.prefixes.contains(prefix), Address.isName(ns) else { throw JSONError() }
        }
        try makeDirectory()
        // Independent windows can update different namespaces at the same time.
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        var saved = try readFolds()
        for (key, value) in changes {
            let digest = Preferences.fingerprint(key)
            saved[digest] = nil
            saved[digest] = .bool(value)
        }
        let recent = JSONObject(Array(saved.pairs.suffix(maxFolds)))
        try writePrivate(foldsPath, Data(JSON.object(recent).compact().utf8))
    }

    /// Validate an untrusted change set as `preferences.py save` does.
    public func saveFolds(json: Data) throws {
        guard json.count <= Preferences.maxBytes, let object = try JSON.parse(json).object else { throw JSONError() }
        var changes: [(String, Bool)] = []
        for (key, value) in object.pairs {
            guard let flag = value.bool else { throw JSONError() }
            changes.append((key, flag))
        }
        try saveFolds(changes)
    }

    private func isDigest(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        return bytes.count == 64 && bytes.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    private func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    private func isSymlink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }
}
