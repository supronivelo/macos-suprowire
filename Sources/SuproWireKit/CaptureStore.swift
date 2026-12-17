import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct CaptureError: Error, Equatable, Sendable {
    public let code: String
    public init(_ code: String) { self.code = code }
}

/// Private storage for one user-requested screen region. The UI and the send
/// only ever pass the opaque 32-hex token, never a path.
/// A port of the token handling in `capture.py`, rooted in
/// `$TMPDIR/suprowire-macos/<token>/region.png`.
public final class CaptureStore: @unchecked Sendable {
    public static let maxText = 16_000
    public static let maxPNG = 4 * 1024 * 1024
    public static let png: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
    public static let maxAge: TimeInterval = 3600

    let environment: Environment

    public init(environment: Environment = .current) {
        self.environment = environment
    }

    @discardableResult
    static func checkPrivate(_ path: String, directory: Bool) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw CaptureError("invalid_capture") }
        let kind = directory ? isDirectory(info.st_mode) : isRegular(info.st_mode)
        guard kind, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw CaptureError("invalid_capture") }
        if !directory, info.st_nlink != 1 { throw CaptureError("invalid_capture") }
        return info
    }

    /// The private capture root. `$TMPDIR` is per user on macOS, but `/var`
    /// is a symlink, so check the resolved directory itself.
    public func root() throws -> String {
        let temporary = environment.temporary
        guard temporary.hasPrefix("/"), let resolved = realpath(temporary, nil) else {
            throw CaptureError("invalid_capture")
        }
        let runtime = String(cString: resolved)
        free(resolved)
        try CaptureStore.checkPrivate(runtime, directory: true)
        let base = runtime + "/suprowire-macos"
        if mkdir(base, 0o700) != 0 && errno != EEXIST { throw CaptureError("invalid_capture") }
        try CaptureStore.checkPrivate(base, directory: true)
        return base
    }

    public func directory(_ token: String) throws -> String {
        guard Address.token(token) else { throw CaptureError("invalid_capture") }
        let path = try root() + "/" + token
        try CaptureStore.checkPrivate(path, directory: true)
        return path
    }

    /// Only permit a private capture by opaque token, never a path from the UI.
    public func screenshotPath(_ token: String) throws -> String {
        let path = try directory(token) + "/region.png"
        let info = try CaptureStore.checkPrivate(path, directory: false)
        guard (24...Int64(CaptureStore.maxPNG)).contains(Int64(info.st_size)),
              let handle = FileHandle(forReadingAtPath: path) else { throw CaptureError("invalid_capture") }
        defer { try? handle.close() }
        guard Array(handle.readData(ofLength: CaptureStore.png.count)) == CaptureStore.png else {
            throw CaptureError("invalid_capture")
        }
        return path
    }

    /// Create an empty private folder for a new capture, after pruning leftovers.
    public func reserve() throws -> (token: String, directory: String) {
        let base = try root()
        prune(base)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let folder = base + "/" + token
        guard mkdir(folder, 0o700) == 0 else { throw CaptureError("capture_failed") }
        return (token, folder)
    }

    /// Store a finished PNG as `region.png` in a reserved folder.
    public func store(_ data: Data, token: String) throws {
        guard data.count >= 24, Array(data.prefix(8)) == CaptureStore.png else {
            discard(token)
            throw CaptureError("capture_failed")
        }
        guard data.count <= CaptureStore.maxPNG else {
            discard(token)
            throw CaptureError("too_large")
        }
        let path = try directory(token) + "/region.png"
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            discard(token)
            throw CaptureError("capture_failed")
        }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard written == data.count else {
            discard(token)
            throw CaptureError("capture_failed")
        }
    }

    /// Remove a capture and its folder. Invalid tokens raise `invalid_capture`.
    public func discard(_ token: String) {
        try? discardChecked(token)
    }

    public func discardChecked(_ token: String) throws {
        guard Address.token(token) else { throw CaptureError("invalid_capture") }
        let base = try root()
        let folder = base + "/" + token
        var info = stat()
        guard lstat(folder, &info) == 0 else { return }
        try CaptureStore.checkPrivate(folder, directory: true)
        // Remove everything a capture tool may have left in the private folder.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: folder) {
            for name in names { unlink(folder + "/" + name) }
        }
        rmdir(folder)
    }

    /// Recover abandoned captures after a crash or an interrupted session.
    public func prune(_ base: String, now: Date = Date()) {
        let cutoff = now.timeIntervalSince1970 - CaptureStore.maxAge
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: base) else { return }
        for name in names where Address.token(name) {
            var info = stat()
            guard lstat(base + "/" + name, &info) == 0 else { continue }
            if mtimeSeconds(info) < cutoff { try? discardChecked(name) }
        }
    }

    /// Validate captured text as `capture.py` does: non-blank, no NUL and at
    /// most 16,000 UTF-16 code units.
    public static func checkText(_ text: String?) throws -> String {
        guard let text else { throw CaptureError("no_text") }
        if text.utf16.count > maxText { throw CaptureError("too_large") }
        guard !PyText.strip(text).isEmpty, !text.contains("\0") else { throw CaptureError("no_text") }
        return text
    }
}
