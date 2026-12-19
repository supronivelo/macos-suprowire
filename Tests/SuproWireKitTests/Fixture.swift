import CSQLite
import Foundation
import XCTest
@testable import SuproWireKit

/// A private temporary directory, removed after the test.
final class TempDir: @unchecked Sendable {
    let path: String

    init() {
        var template = Array((NSTemporaryDirectory() + "/swtest.XXXXXX").utf8CString)
        path = String(cString: mkdtemp(&template)!)
        // Resolve /var → /private/var so paths compare as the Kit sees them.
        if let real = realpath(path, nil) {
            let resolved = String(cString: real)
            free(real)
            _path = resolved
        } else {
            _path = path
        }
    }

    private let _path: String
    var real: String { _path }

    deinit {
        chmod(_path, 0o700)
        try? FileManager.default.removeItem(atPath: _path)
    }

    func touch(_ name: String, mode: mode_t = 0o600, contents: Data = Data()) -> String {
        let file = real + "/" + name
        FileManager.default.createFile(atPath: file, contents: contents)
        chmod(file, mode)
        return file
    }
}

/// A writable test database in the format of the client's `bindings.db`.
final class TestDatabase: @unchecked Sendable {
    private var handle: OpaquePointer?

    init(_ path: String) {
        sqlite3_open(path, &handle)
    }

    deinit { sqlite3_close(handle) }

    func exec(_ sql: String) {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &error) != SQLITE_OK {
            XCTFail("SQL failed: \(String(cString: error!)) in \(sql)")
        }
    }

    func run(_ sql: String, _ values: [Any?]) {
        var statement: OpaquePointer?
        sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (n, value) in values.enumerated() {
            let i = Int32(n + 1)
            switch value {
            case let v as Int: sqlite3_bind_int64(statement, i, Int64(v))
            case let v as String: sqlite3_bind_text(statement, i, v, -1, transient)
            default: sqlite3_bind_null(statement, i)
            }
        }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    /// Like the client, remove the log with the last connection. The SQLite of
    /// macOS keeps it by default.
    func useClientJournal() {
        exec("PRAGMA busy_timeout=3000; PRAGMA journal_mode=WAL")
        var keep: Int32 = 0
        sqlite3_file_control(handle, nil, SQLITE_FCNTL_PERSIST_WAL, &keep)
    }

    func userVersion() -> Int {
        var statement: OpaquePointer?
        sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        sqlite3_step(statement)
        return Int(sqlite3_column_int(statement, 0))
    }
}

/// Records calls from worker threads.
final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [[String]] = []
    private var timeouts: [Double] = []
    private var bodies: [[UInt8]] = []

    func add(_ args: [String], _ timeout: Double = 0, _ body: [UInt8] = []) {
        lock.lock(); list.append(args); timeouts.append(timeout); bodies.append(body); lock.unlock()
    }

    var all: [[String]] { lock.lock(); defer { lock.unlock() }; return list }
    var count: Int { all.count }
    var last: [String]? { all.last }
    var lastTimeout: Double? { lock.lock(); defer { lock.unlock() }; return timeouts.last }
    var lastBody: [UInt8]? { lock.lock(); defer { lock.unlock() }; return bodies.last }
}

/// Returns successive values from a list, like `side_effect=[...]`.
final class Responses<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T]
    init(_ items: [T]) { self.items = items }
    func next() -> T {
        lock.lock(); defer { lock.unlock() }
        return items.removeFirst()
    }
}

func uuid4() -> String { UUID().uuidString.lowercased() }

/// The absolute path of a Python interpreter for simulated CLIs.
let python: String? = {
    let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    for dir in dirs + ["/usr/bin"] {
        let candidate = dir + "/python3"
        if access(candidate, X_OK) == 0 { return candidate }
    }
    return nil
}()

func json(_ text: String) -> JSONObject {
    (try! JSON.parse(text)).object!
}

/// `json.dumps(value)` for test payloads.
func dumps(_ value: Any) -> String {
    String(data: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), encoding: .utf8)!
}

/// The error code of a failing call, or "ok".
func code<T>(_ body: () throws -> T) -> String {
    do {
        _ = try body()
        return "ok"
    } catch {
        return WireError.code(error)
    }
}
