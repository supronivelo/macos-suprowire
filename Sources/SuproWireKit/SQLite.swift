import CSQLite
import Foundation

/// A SQLite value with Python's `sqlite3` type distinctions.
public enum SQLValue: Hashable, Sendable {
    case null
    case int(Int64)
    case real(Double)
    case text(String)
    case blob([UInt8])

    var text: String? {
        if case .text(let s) = self { return s }
        return nil
    }

    var int: Int64? {
        if case .int(let i) = self { return i }
        return nil
    }

    /// Python truthiness.
    var truthy: Bool {
        switch self {
        case .null: return false
        case .int(let i): return i != 0
        case .real(let d): return d != 0
        case .text(let s): return !s.isEmpty
        case .blob(let b): return !b.isEmpty
        }
    }
}

struct SQLiteError: Error {
    let code: Int32
    var cannotOpen: Bool { code & 0xff == SQLITE_CANTOPEN }
}

/// A read-only connection. Nothing in the Kit ever writes the pairing ledger.
final class ReadOnlyDatabase {
    private var handle: OpaquePointer?

    /// `immutable` reads the file without locks or a write-ahead log. The caller
    /// has to check that it did not change meanwhile.
    init(path: String, immutable: Bool = false, timeoutMilliseconds: Int32 = 1000) throws {
        var components = URLComponents()
        components.scheme = "file"
        components.percentEncodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        components.percentEncodedQuery = immutable ? "mode=ro&immutable=1" : "mode=ro"
        let uri = components.string ?? ""
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let opened = sqlite3_open_v2(uri, &handle, flags, nil)
        guard opened == SQLITE_OK else {
            sqlite3_close(handle)
            throw SQLiteError(code: opened)
        }
        sqlite3_busy_timeout(handle, timeoutMilliseconds)
    }

    deinit { sqlite3_close(handle) }

    func execute(_ sql: String) throws {
        let result = sqlite3_exec(handle, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw SQLiteError(code: result) }
    }

    func rows(_ sql: String, _ parameters: [Int64] = []) throws -> [[SQLValue]] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK else { throw SQLiteError(code: prepared) }
        defer { sqlite3_finalize(statement) }
        for (n, p) in parameters.enumerated() { sqlite3_bind_int64(statement, Int32(n + 1), p) }
        var result: [[SQLValue]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw SQLiteError(code: step) }
            var row: [SQLValue] = []
            for column in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER:
                    row.append(.int(sqlite3_column_int64(statement, column)))
                case SQLITE_FLOAT:
                    row.append(.real(sqlite3_column_double(statement, column)))
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    let bytes = sqlite3_column_text(statement, column)
                    let text = bytes.map { String(decoding: UnsafeBufferPointer(start: $0, count: count), as: UTF8.self) }
                    row.append(.text(text ?? ""))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if let raw = sqlite3_column_blob(statement, column) {
                        row.append(.blob(Array(UnsafeRawBufferPointer(start: raw, count: count))))
                    } else {
                        row.append(.blob([]))
                    }
                default:
                    row.append(.null)
                }
            }
            result.append(row)
        }
        return result
    }
}
