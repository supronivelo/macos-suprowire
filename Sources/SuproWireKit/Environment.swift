import Foundation

/// The process environment the Kit reads, so tests can use a private HOME,
/// PATH and state directory without touching the real ones.
public struct Environment: Sendable {
    public var variables: [String: String]
    /// Absolute directories searched after PATH and `~/.local/bin`. A macOS
    /// app started from Finder has only the system PATH.
    public var extraSearchPaths: [String]
    /// Overrides `~/Library/Application Support/SuproWire`.
    public var preferencesDirectory: String?
    /// Overrides the per-user temporary directory for captures.
    public var temporaryDirectory: String?

    public init(variables: [String: String], extraSearchPaths: [String] = [],
                preferencesDirectory: String? = nil, temporaryDirectory: String? = nil) {
        self.variables = variables
        self.extraSearchPaths = extraSearchPaths
        self.preferencesDirectory = preferencesDirectory
        self.temporaryDirectory = temporaryDirectory
    }

    public static var current: Environment {
        Environment(variables: ProcessInfo.processInfo.environment)
    }

    func value(_ name: String) -> String? {
        guard let v = variables[name], !v.isEmpty else { return nil }
        return v
    }

    /// `Path.home()`.
    public var home: String { value("HOME") ?? NSHomeDirectory() }

    /// `shutil.which(name)`.
    func which(_ name: String) -> String? {
        if name.contains("/") { return executable(name) ? name : nil }
        let path = variables["PATH"] ?? "/bin:/usr/bin"
        for dir in path.split(separator: ":", omittingEmptySubsequences: false) {
            let candidate = (dir.isEmpty ? "." : String(dir)) + "/" + name
            if executable(candidate) { return candidate }
        }
        return nil
    }

    private func executable(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFDIR else { return false }
        return access(path, X_OK) == 0
    }

    /// The SuproWire client: PATH, then `~/.local/bin`, then extra locations.
    func suprowire() -> String? {
        if let found = which("suprowire") ?? which(home + "/.local/bin/suprowire") { return found }
        for dir in extraSearchPaths where dir.hasPrefix("/") {
            if let found = which(dir + "/suprowire") { return found }
        }
        return nil
    }

    /// `$SUPROWIRE_STATE_DIR`, else `$XDG_STATE_HOME/suprowire`, else
    /// `~/.local/state/suprowire`. The client uses the same path on macOS.
    public var stateDirectory: String {
        let base = value("XDG_STATE_HOME") ?? home + "/.local/state"
        let state = value("SUPROWIRE_STATE_DIR") ?? base + "/suprowire"
        return Self.absolute(state)
    }

    public var database: String { stateDirectory + "/bindings.db" }

    public var preferences: String {
        preferencesDirectory ?? home + "/Library/Application Support/SuproWire"
    }

    public var temporary: String {
        temporaryDirectory ?? value("TMPDIR") ?? NSTemporaryDirectory()
    }

    static func absolute(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        return FileManager.default.currentDirectoryPath + "/" + path
    }
}
