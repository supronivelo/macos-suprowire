import Foundation

/// Only these static error codes may reach the UI.
public struct WireError: Error, Equatable, CustomStringConvertible, Sendable {
    public let code: String
    /// The CLI confirmed that it did not submit this message.
    public let rejected: Bool

    public init(_ code: String = "failed", rejected: Bool = false) {
        self.code = code
        self.rejected = rejected
    }

    public var description: String { code }

    /// Map any failure to a static code, as the bridge's top level does.
    public static func code(_ error: Error) -> String {
        (error as? WireError)?.code ?? "failed"
    }
}

/// The answer of `suprowire --version`.
public struct ClientVersion: Equatable, Sendable {
    public let release: AppVersion
    public let prerelease: Bool

    public init(_ release: AppVersion, prerelease: Bool = false) {
        self.release = release
        self.prerelease = prerelease
    }

    /// A pre-release precedes its release: 3.0.0-rc.1 is older than 3.0.0.
    public func atLeast(_ minimum: AppVersion) -> Bool {
        release > minimum || (release == minimum && !prerelease)
    }
}

@inline(__always)
func require(_ condition: Bool, _ code: String = "failed") throws {
    if !condition { throw WireError(code) }
}

public let maxJSON = 1024 * 1024

/// Only desktop send reserves these exit codes for definitive rejections.
public let desktopRejections: [Int32: String] = [
    20: "sender_unavailable", 21: "quota", 22: "read_only", 23: "permission",
    24: "recipient", 25: "rejected", 26: "check_failed", 27: "receiver_upgrade",
]

/// Runs the installed `suprowire` binary. A port of `output()` and `client()`.
public final class Client: @unchecked Sendable {
    /// The first release with the interface this app reads. An older client is
    /// asked for its version and for nothing else.
    public static let minimumVersion = Compatibility.current.minimumClient

    public typealias Output = @Sendable (_ args: [String], _ body: [UInt8], _ timeout: Double) throws -> Data

    public let environment: Environment
    /// Test seam that replaces the child process, like `patch.object(wire, "output")`.
    public var outputHook: Output?
    /// Test seam that replaces `client()`, like `patch.object(wire, "client")`.
    public var clientHook: (@Sendable (_ args: [String], _ body: [UInt8], _ timeout: Double) throws -> JSONObject)?

    /// How long an older client is believed before its version is read again.
    var recheckSeconds: Double = 60
    private struct Checked {
        let binary: String
        let supported: Bool
        let at: TimeInterval
    }
    /// Held while the version is read, so concurrent requests share one answer.
    private let checking = NSLock()
    /// Guards the two values below. Never held while a process runs, because
    /// `forgetVersion` is called on the main thread and by the check itself.
    private let gate = NSLock()
    private var checked: Checked?
    private var forgotten = 0

    public init(environment: Environment = .current) {
        self.environment = environment
    }

    public func binary() throws -> String {
        guard let exe = environment.suprowire() else { throw WireError("missing") }
        return exe
    }

    /// Every command passes the version check first.
    public func output(_ args: [String], body: [UInt8] = [], timeout: Double = 12) throws -> Data {
        try requireSupported()
        return try run(args, body: body, timeout: timeout)
    }

    /// Budget each child independently, including pipe I/O in directory workers.
    private func run(_ args: [String], body: [UInt8] = [], timeout: Double) throws -> Data {
        if let outputHook { return try outputHook(args, body, timeout) }
        let exe = try binary()
        let result: (output: Data, status: Int32, unwritten: Int)
        do {
            result = try spawn(exe, args, environment: environment.variables, body: body,
                               timeout: timeout, limit: maxJSON)
        } catch SpawnError.timeout {
            throw WireError("timeout")
        } catch {
            throw WireError("failed")
        }
        // The client rejects an unknown command or option with exit 2. Read the
        // version again before the next command, in case a wrapper on PATH now
        // starts a different client.
        if result.status == 2 { forgetVersion() }
        if let code = desktopRejections[result.status], args.count >= 3,
           args[0] == "desktop", args[2] == "send" {
            throw WireError(code, rejected: true)
        }
        try require(result.unwritten == 0 && result.status == 0)
        return result.output
    }

    public func client(_ args: [String], body: [UInt8] = [], timeout: Double = 12) throws -> JSONObject {
        if let clientHook { return try clientHook(args, body, timeout) }
        let data = try output(args, body: body, timeout: timeout)
        guard let object = (try? JSON.parse(data))?.object else { throw WireError("failed") }
        return object
    }

    /// Throws `update_required` for an older client and `version_check` if the
    /// version cannot be read. A supported version holds until the binary
    /// changes, so a poll normally starts one process.
    func requireSupported() throws {
        if clientHook != nil { return }
        checking.lock()
        defer { checking.unlock() }
        let binary = binaryStamp()
        let now = ProcessInfo.processInfo.systemUptime
        gate.lock()
        let known = checked, round = forgotten
        gate.unlock()
        if let known, known.binary == binary, known.supported || now - known.at < recheckSeconds {
            if known.supported { return }
            throw WireError("update_required")
        }
        let supported = try version().atLeast(Client.minimumVersion)
        gate.lock()
        // An answer read before `forgetVersion` counts for this request only.
        if round == forgotten { checked = Checked(binary: binary, supported: supported, at: now) }
        gate.unlock()
        try require(supported, "update_required")
    }

    /// Asks for the version and nothing else, so any client can answer.
    func version() throws -> ClientVersion {
        let answer: Data
        do {
            answer = try run(["--version"], timeout: 3)
        } catch let error as WireError where error.code == "missing" {
            throw error
        } catch {
            throw WireError("version_check")
        }
        guard let version = Client.parseVersion(answer) else { throw WireError("version_check") }
        return version
    }

    /// Read the version again before the next command. Never waits for a check.
    public func forgetVersion() {
        gate.lock()
        checked = nil
        forgotten += 1
        gate.unlock()
    }

    /// Identifies the file behind the command, so an update is noticed at once.
    private func binaryStamp() -> String {
        var info = stat()
        guard let exe = environment.suprowire(), stat(exe, &info) == 0 else { return "" }
        return "\(exe)|\(info.st_dev)|\(info.st_ino)|\(info.st_size)|\(ctimeNanoseconds(info))"
    }

    static func versionAtLeast(_ data: Data, _ minimum: AppVersion) -> Bool? {
        parseVersion(data)?.atLeast(minimum)
    }

    static func parseVersion(_ data: Data) -> ClientVersion? {
        var bytes = Array(data)
        let space: Set<UInt8> = [0x20, 0x09, 0x0a, 0x0d, 0x0b, 0x0c]
        while let f = bytes.first, space.contains(f) { bytes.removeFirst() }
        while let l = bytes.last, space.contains(l) { bytes.removeLast() }
        let prefix = Array("suprowire ".utf8)
        guard bytes.count > prefix.count, Array(bytes[..<prefix.count]) == prefix else { return nil }
        var rest = bytes[prefix.count...]
        var numbers: [Int] = []
        for n in 0..<3 {
            let digits = rest.prefix { (0x30...0x39).contains($0) }
            guard (1...5).contains(digits.count) else { return nil }
            numbers.append(Int(String(decoding: digits, as: UTF8.self))!)
            rest = rest.dropFirst(digits.count)
            if n < 2 {
                guard rest.first == 0x2e else { return nil }
                rest = rest.dropFirst()
            }
        }
        let prerelease = !rest.isEmpty
        if prerelease {
            guard rest.first == 0x2d, (2...65).contains(rest.count),
                  rest.dropFirst().allSatisfy({
                      (0x30...0x39).contains($0) || (0x41...0x5a).contains($0)
                          || (0x61...0x7a).contains($0) || $0 == 0x2e || $0 == 0x2d
                  }) else { return nil }
        }
        return ClientVersion(AppVersion(numbers[0], numbers[1], numbers[2]), prerelease: prerelease)
    }
}
