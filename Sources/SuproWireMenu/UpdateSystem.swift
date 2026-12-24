import AppKit
import Foundation
import Security
import SuproWireKit

/// The bundle that an update replaces.
struct InstalledApp: Sendable {
    /// The real path. Replacing a symbolic link would leave the old app in use.
    let path: String
    let version: AppVersion

    /// Nil outside an app bundle, for example under `swift run`.
    init?(bundle: Bundle) {
        guard bundle.bundleURL.pathExtension == "app",
              let text = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let version = AppVersion(text), let real = realpath(bundle.bundlePath, nil) else { return nil }
        defer { free(real) }
        self.init(path: String(cString: real), version: version)
    }

    init(path: String, version: AppVersion) {
        self.path = path
        self.version = version
    }

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    /// False on a disk image, for a standard user's `/Applications`, and for an
    /// app that macOS runs from a read-only copy because it is still in Downloads.
    var isReplaceable: Bool {
        let parent = (path as NSString).deletingLastPathComponent
        guard access(parent, W_OK) == 0, access(path, W_OK) == 0 else { return false }
        let values = try? url.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey])
        return values?.volumeSupportsSwapRenaming == true
    }
}

/// Which bundle is at a path. A copy put in its place, even of the same
/// version, has another file. A bundle changed in place has another version or
/// signature.
struct BundleIdentity: Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let version: String?
    /// The hash of the signed code, nil without a signature.
    let code: Data?
}

/// The parts of an update that need macOS.
enum UpdateSystem {
    /// Exchanges the two bundles in one step, so there is always a whole app at
    /// `installed`. Afterwards `staged` holds the previous version.
    static func swap(_ staged: String, _ installed: String) throws {
        guard renamex_np(staged, installed, UInt32(RENAME_SWAP)) == 0 else { throw UpdateError("location") }
    }

    /// Move the source to a fresh name in the private unpacking directory before
    /// checking its identity. A replacement at the old name cannot participate
    /// in the exchange. Never overwrite a file that has since taken that name.
    /// The installed path changes only in the single atomic swap below.
    static func checkedExchange(_ staged: String, _ installed: String,
                                expected: BundleIdentity) throws -> Bool {
        let root = URL(fileURLWithPath: staged).deletingLastPathComponent()
        let slot = root.appendingPathComponent(UUID().uuidString + ".app").path
        let exclusive = UInt32(RENAME_EXCL)
        guard renamex_np(staged, slot, exclusive) == 0 else {
            if errno == ENOENT || errno == EEXIST { return false }
            throw UpdateError("location")
        }
        func restoreName() -> Bool { renamex_np(slot, staged, exclusive) == 0 }
        guard identity(slot) == expected else {
            _ = restoreName()
            return false
        }
        do { try swap(slot, installed) }
        catch {
            guard restoreName() else { return false }
            throw error
        }
        return restoreName()
    }

    /// Nil if there is no folder at `path`. Reads the files every time.
    static func identity(_ path: String) -> BundleIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        var hash: Data?
        var code: SecStaticCode?
        var values: CFDictionary?
        if SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
           SecCodeCopySigningInformation(code, [], &values) == errSecSuccess {
            hash = (values as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        }
        let plist = NSDictionary(contentsOfFile: path + "/Contents/Info.plist")
        return BundleIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                              version: plist?["CFBundleShortVersionString"] as? String, code: hash)
    }

    // MARK: Staging

    private static let unpacked = "unpacked"

    /// Unpacks the zip of a release into a new private folder on the volume of `app`.
    static func unpack(_ zip: Data, for app: InstalledApp) throws -> String {
        let files = FileManager.default
        guard let root = try? files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app.url,
                                        create: true) else { throw UpdateError("location") }
        do {
            let archive = root.appendingPathComponent("update.zip")
            let target = root.appendingPathComponent(unpacked, isDirectory: true)
            try zip.write(to: archive, options: .withoutOverwriting)
            try files.createDirectory(at: target, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            guard run("/usr/bin/ditto", ["-x", "-k", archive.path, target.path], timeout: 120) else {
                throw UpdateError("unpack")
            }
            try files.removeItem(at: archive)
            let bundle = target.appendingPathComponent("SuproWire.app", isDirectory: true)
            var info = stat()
            guard try files.contentsOfDirectory(atPath: target.path) == ["SuproWire.app"],
                  lstat(bundle.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw UpdateError("unpack") }
            return bundle.path
        } catch {
            try? files.removeItem(at: root)
            throw error is UpdateError ? error : UpdateError("unpack")
        }
    }

    /// Removes the folder that `unpack` created for `path`.
    static func discard(_ path: String) {
        let target = URL(fileURLWithPath: path).deletingLastPathComponent()
        guard target.lastPathComponent == unpacked else { return }
        // A collision can leave another copy alongside this one. Remove only
        // this bundle and directories that are now empty.
        guard (path as NSString).lastPathComponent == "SuproWire.app" else { return }
        try? FileManager.default.removeItem(atPath: path)
        _ = rmdir(target.path)
        _ = rmdir(target.deletingLastPathComponent().path)
    }

    private static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            return false
        }
        return process.terminationStatus == 0
    }

    // MARK: Signature

    /// `codesign --verify --deep --strict` for every architecture.
    private static let strict = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
        | kSecCSStrictValidate | kSecCSRestrictSymlinks | kSecCSRestrictToAppLike | kSecCSRestrictSidebandData)

    /// A Developer ID certificate that Apple issued, for any team.
    private static let developerID = """
        anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """

    /// What the Security framework says about the bundle at `path`. The values
    /// come from the signed `Info.plist`, never from the file beside it.
    static func inspect(_ path: String) -> BundleFacts {
        var facts = BundleFacts(signed: false, team: nil, identifier: nil, notarized: false, version: nil,
                                minimumSystem: nil, compatibility: nil)
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
              satisfies(code, developerID) else { return facts }
        var values: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &values) == errSecSuccess,
              let values = values as? [String: Any] else { return facts }
        let info = values[kSecCodeInfoPList as String] as? [String: Any] ?? [:]
        facts.signed = true
        facts.team = values[kSecCodeInfoTeamIdentifier as String] as? String
        facts.identifier = values[kSecCodeInfoIdentifier as String] as? String
        // The name in the signature and in the bundle have to agree.
        if facts.identifier != info["CFBundleIdentifier"] as? String { facts.identifier = nil }
        // True for a stapled ticket, or if Apple confirms the code online.
        facts.notarized = satisfies(code, "notarized")
        facts.version = info["CFBundleShortVersionString"] as? String
        facts.minimumSystem = info["LSMinimumSystemVersion"] as? String
        facts.compatibility = Compatibility(info: info)
        return facts
    }

    private static func satisfies(_ code: SecStaticCode, _ text: String) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return false
        }
        return SecStaticCodeCheckValidity(code, strict, requirement) == errSecSuccess
    }

    // MARK: Start

    /// Starts the app at `path` next to this one. `done` gets true once it has
    /// finished launching and kept running for two seconds.
    @MainActor
    static func launch(_ path: String, _ done: @escaping @MainActor (Bool) -> Void) {
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.activates = false
        options.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path, isDirectory: true), configuration: options) {
            app, _ in
            let pid = app?.processIdentifier
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let pid, let app = NSRunningApplication(processIdentifier: pid) else { return done(false) }
                    watch(app, done)
                }
            }
        }
    }

    @MainActor
    private static func watch(_ app: NSRunningApplication, _ done: @escaping @MainActor (Bool) -> Void,
                              started: TimeInterval = ProcessInfo.processInfo.systemUptime,
                              finished: TimeInterval? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        let finished = finished ?? (app.isFinishedLaunching ? now : nil)
        if app.isTerminated { return done(false) }
        if let finished, now - finished >= 2 { return done(true) }
        if now - started > 20 {
            // Never leave a second instance that did not start properly.
            app.forceTerminate()
            return done(false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            watch(app, done, started: started, finished: finished)
        }
    }
}

/// Reads files from GitHub. Sends no cookies, no identifier and no version.
final class GitHubFeed: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let done = DispatchSemaphore(value: 0)
    // Written by the session's serial queue, read after `done`.
    private var data = Data()
    private var status = 0
    private var failed = false

    private init(limit: Int) { self.limit = limit }

    /// Blocks the calling background thread.
    static func fetch(_ url: URL, limit: Int) throws -> Data {
        guard Release.allows(url) else { throw UpdateError("network") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        configuration.httpAdditionalHeaders = ["User-Agent": "SuproWire-macOS", "Accept-Language": "en"]
        let feed = GitHubFeed(limit: limit)
        let session = URLSession(configuration: configuration, delegate: feed, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: url).resume()
        feed.done.wait()
        guard !feed.failed, feed.status == 200 else { throw UpdateError("network") }
        return feed.data
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Release.allows(request.url) ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(status == 200 && response.expectedContentLength <= Int64(limit) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if self.data.count + data.count > limit {
            failed = true
            dataTask.cancel()
        } else {
            self.data.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { failed = true }
        done.signal()
    }
}
