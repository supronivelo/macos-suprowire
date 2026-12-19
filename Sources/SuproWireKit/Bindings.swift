import Foundation

let maxRows = 512

/// One paired main chat, located through the client's ledger. Only the CLI
/// opens the profile at `profile`.
public struct Binding: Equatable, Sendable {
    public let agent: String
    public let host: String
    public let namespace: String
    public let agentID: Int64
    public let namespaceID: Int64
    public let profile: String
    public let generation: String
    /// Invalidates the sender if the chat moved or its profile was replaced.
    public let pin: String
}

/// The read-only view of `bindings.db`.
struct Ledger {
    /// Keyed by the raw `agent` column. A nil value means an invalid or
    /// ambiguous pairing that must never be used.
    var mains: [SQLValue: Binding?]
    /// Workspaces used by more than one organization on this computer. The
    /// ledger still calls a workspace a namespace.
    var ambiguous: Set<SQLValue>
    /// Collected only on request.
    var origins: Origins?

    func main(_ agent: String) -> Binding? { mains[.text(agent)] ?? nil }
    func isAmbiguous(_ namespace: String) -> Bool { ambiguous.contains(.text(namespace)) }
    var ambiguousNames: Set<String> { Set(ambiguous.compactMap(\.text)) }
}

/// `namespace → min(origin)` for every account and pairing, kept private.
struct Origins {
    var values: [SQLValue: SQLValue] = [:]
    var count: Int { values.count }

    func get(_ namespace: String) -> SQLValue? { values[.text(namespace)] }
}

enum Bindings {
    /// Only the CLI opens a profile. Obtain its path from the paired chat ledger.
    static func read(_ environment: Environment, withOrigins: Bool = false) throws -> Ledger {
        try query(environment) { try read($0, withOrigins: withOrigins) }
    }

    /// The schema version alone, also of a ledger this app cannot read.
    static func schema(_ environment: Environment) throws -> Int64 {
        try query(environment) { conn in
            guard let version = try conn.rows("PRAGMA user_version").first?.first?.int else { throw WireError("failed") }
            return version
        }
    }

    private static func query<T>(_ environment: Environment, _ body: (ReadOnlyDatabase) throws -> T) throws -> T {
        let path = environment.database
        let parent = (path as NSString).deletingLastPathComponent
        let directory = try lstatInfo(parent)
        let db = try lstatInfo(path)
        try require(isDirectory(directory.st_mode) && directory.st_mode & 0o077 == 0)
        try require(isRegular(db.st_mode) && db.st_mode & 0o022 == 0)
        try require(directory.st_uid == db.st_uid && db.st_uid == getuid())

        // The client keeps its ledger in WAL mode. The SQLite of macOS refuses to
        // open such a file read-only while no process of the client has it open.
        // Without a log the file itself is complete, so read it as it is and
        // check that no checkpoint changed it meanwhile.
        for attempt in 0..<5 {
            do {
                return try body(ReadOnlyDatabase(path: path))
            } catch let error as SQLiteError where error.cannotOpen {
                let before = try lstatInfo(path)
                if access(path + "-wal", F_OK) != 0 {
                    let result = Result { try body(ReadOnlyDatabase(path: path, immutable: true)) }
                    if sameFile(before, try lstatInfo(path)) { return try result.get() }
                }
                // A client opened or closed the ledger just now.
                usleep(20_000 << UInt32(attempt))
            }
        }
        throw WireError("failed")
    }

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
            && mtimeSeconds(a) == mtimeSeconds(b) && ctimeNanoseconds(a) == ctimeNanoseconds(b)
    }

    private static func read(_ conn: ReadOnlyDatabase, withOrigins: Bool) throws -> Ledger {
        try conn.execute("PRAGMA trusted_schema=OFF")
        try conn.execute("BEGIN")
        defer { try? conn.execute("ROLLBACK") }
        let version = try conn.rows("PRAGMA user_version").first?.first?.int
        try require(version.map(Compatibility.current.databaseSchemas.contains) ?? false, "schema")
        // Several organizations can use one workspace name. Match the client's
        // unique_origin check before using an address as a lookup key.
        let servers = "SELECT namespace, origin FROM accounts UNION SELECT namespace, origin FROM bindings"
        let ambiguousRows = try conn.rows(
            "SELECT namespace FROM (\(servers)) GROUP BY namespace HAVING count(*) > 1 LIMIT ?",
            [Int64(maxRows + 1)])
        let ambiguous = Set(ambiguousRows.map { $0[0] })
        try require(ambiguous.count <= maxRows)
        var origins: Origins?
        if withOrigins {
            var collected = Origins()
            // Keep organization pins private. Do not change the columns hashed below.
            for row in try conn.rows("SELECT namespace, min(origin) FROM (\(servers)) GROUP BY namespace LIMIT ?",
                                     [Int64(maxRows + 1)]) {
                collected.values[row[0]] = row[1]
            }
            origins = collected
        }
        let rows = try conn.rows("""
            SELECT agent, host, namespace, agent_id, namespace_id, profile, generation
            FROM bindings WHERE session IS NOT NULL AND state NOT IN ('off','disabled')
            AND generation NOT IN (SELECT generation FROM work_senders) LIMIT ?
            """, [Int64(maxRows + 1)])
        try require(rows.count <= maxRows)
        var mains: [SQLValue: Binding?] = [:]
        for row in rows {
            if ambiguous.contains(row[2]) { continue }
            let agent = row[0]
            if mains[agent] != nil {
                // The address is ambiguous across servers. Never pick the first one.
                mains[agent] = .some(nil)
                continue
            }
            mains[agent] = .some(try binding(row))
        }
        return Ledger(mains: mains, ambiguous: ambiguous, origins: origins)
    }

    static func binding(_ row: [SQLValue]) throws -> Binding? {
        // Python's Path() rejects a non-text profile before any other check.
        guard let profile = row[5].text else { throw WireError("failed") }
        guard let agent = row[0].text, Address.valid(agent),
              let namespace = row[2].text, Address.namespace(agent) == namespace,
              let host = row[1].text, host == "codex" || host == "claude",
              let generation = row[6].text, Address.uuid(generation),
              profile.hasPrefix("/"),
              let agentID = row[3].int, agentID > 0,
              let namespaceID = row[4].int, namespaceID > 0 else { return nil }
        var info = stat()
        guard lstat(profile, &info) == 0 else { return nil }
        guard isRegular(info.st_mode), info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return nil }
        let stamp: JSON = .array([
            .string(agent), .string(host), .string(namespace), .int(agentID), .int(namespaceID),
            .string(profile), .string(generation),
            .int(Int64(truncatingIfNeeded: info.st_dev)), .int(Int64(truncatingIfNeeded: info.st_ino)),
            .int(ctimeNanoseconds(info)),
        ])
        return Binding(agent: agent, host: host, namespace: namespace, agentID: agentID,
                       namespaceID: namespaceID, profile: profile, generation: generation,
                       pin: SHA256.hex(stamp.spaced()))
    }
}

func lstatInfo(_ path: String) throws -> stat {
    var info = stat()
    guard lstat(path, &info) == 0 else { throw WireError("failed") }
    return info
}

func isDirectory(_ mode: mode_t) -> Bool { mode & S_IFMT == S_IFDIR }
func isRegular(_ mode: mode_t) -> Bool { mode & S_IFMT == S_IFREG }

func ctimeNanoseconds(_ info: stat) -> Int64 {
    #if canImport(Darwin)
    return Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
    #else
    return Int64(info.st_ctim.tv_sec) * 1_000_000_000 + Int64(info.st_ctim.tv_nsec)
    #endif
}

func mtimeSeconds(_ info: stat) -> Double {
    #if canImport(Darwin)
    return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    #else
    return Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1e9
    #endif
}
