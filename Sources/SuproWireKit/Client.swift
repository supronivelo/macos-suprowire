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
    public typealias Output = @Sendable (_ args: [String], _ body: [UInt8], _ timeout: Double) throws -> Data

    public let environment: Environment
    /// Test seam that replaces the child process, like `patch.object(wire, "output")`.
    public var outputHook: Output?
    /// Test seam that replaces `client()`, like `patch.object(wire, "client")`.
    public var clientHook: (@Sendable (_ args: [String], _ body: [UInt8], _ timeout: Double) throws -> JSONObject)?

    public init(environment: Environment = .current) {
        self.environment = environment
    }

    public func binary() throws -> String {
        guard let exe = environment.suprowire() else { throw WireError("missing") }
        return exe
    }

    /// Budget each child independently, including pipe I/O in directory workers.
    public func output(_ args: [String], body: [UInt8] = [], timeout: Double = 12) throws -> Data {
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
        // Clap rejects this fixed, argument-free subcommand with exit 2 on
        // older clients. Runtime failures must keep polling.
        if result.status == 2 && args == ["activity"] {
            throw WireError("activity_unsupported")
        }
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

    /// False for a known older client, nil if the probe failed.
    public func supports(_ minimum: (Int, Int, Int), timeout: Double = 1) -> Bool? {
        guard let data = try? output(["--version"], timeout: timeout) else { return nil }
        return Client.versionAtLeast(data, minimum)
    }

    public func desktopSupported(timeout: Double = 1) -> Bool? {
        supports((1, 7, 0), timeout: timeout)
    }

    static func versionAtLeast(_ data: Data, _ minimum: (Int, Int, Int)) -> Bool? {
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
        if !rest.isEmpty {
            // A pre-release suffix is never treated as a supported release.
            guard rest.first == 0x2d, (2...65).contains(rest.count),
                  rest.dropFirst().allSatisfy({
                      (0x30...0x39).contains($0) || (0x41...0x5a).contains($0)
                          || (0x61...0x7a).contains($0) || $0 == 0x2e || $0 == 0x2d
                  }) else { return nil }
            return false
        }
        let have = (numbers[0], numbers[1], numbers[2])
        return have >= minimum
    }
}
