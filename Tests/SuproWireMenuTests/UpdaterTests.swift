import XCTest
@testable import SuproWireKit
@testable import SuproWireMenu

/// When the app checks, waits and replaces itself. GitHub, the signature and
/// the start of the next version are simulated.
@MainActor
final class UpdaterTests: XCTestCase {
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _latest: String? = "1.2.0"
        private var _facts = BundleFacts(signed: true, team: BundleFacts.team, identifier: BundleFacts.identifier,
                                         notarized: true, version: nil, minimumSystem: "13.0",
                                         compatibility: .current)
        private var _client = InstalledClient(version: ClientVersion(AppVersion(3, 0, 0)), status: .value(3),
                                              database: .value(8))
        private var _log: [String] = []
        private var _release = true, _replaceable = true

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        /// Nil means that GitHub cannot be reached.
        var latest: String? { get { locked { _latest } } set { locked { _latest = newValue } } }
        /// Without a version the bundle has the one of its release.
        var facts: BundleFacts { get { locked { _facts } } set { locked { _facts = newValue } } }
        var client: InstalledClient { get { locked { _client } } set { locked { _client = newValue } } }
        var release: Bool { get { locked { _release } } set { locked { _release = newValue } } }
        var replaceable: Bool { get { locked { _replaceable } } set { locked { _replaceable = newValue } } }
        var log: [String] { locked { _log } }
        func add(_ entry: String) { locked { _log.append(entry) } }
        func count(_ entry: String) -> Int { log.filter { $0 == entry }.count }
    }

    private var world = World()
    private var starts = true
    private var idle = true
    private var free = true
    private var restarting: [Bool] = []
    private var pending: (@MainActor (Bool) -> Void)?
    private var swapFails = false

    override func setUp() async throws {
        SuproWireMenu.Settings.register()
        automatic(true)
    }

    override func tearDown() async throws {
        SuproWireMenu.Settings.defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
    }

    /// Never writes the settings of the installed app.
    private func automatic(_ value: Bool) {
        SuproWireMenu.Settings.defaults.setVolatileDomain(["automaticUpdates": value], forName: UserDefaults.argumentDomain)
    }

    private func updater() -> Updater {
        let world = self.world
        let zip = Data("zip".utf8)
        let pipeline = UpdatePipeline(
            installed: AppVersion(1, 1, 0), system: [15, 0, 0],
            fetch: { url, _ in
                guard let latest = world.latest else { throw UpdateError("network") }
                world.add("fetch " + url.lastPathComponent)
                switch url.lastPathComponent {
                case "latest":
                    return Data("""
                        {"tag_name":"v\(latest)","draft":false,"prerelease":false,"assets":[
                        {"name":"SHA256SUMS","state":"uploaded","size":90},
                        {"name":"SuproWire-\(latest).zip","state":"uploaded","size":\(zip.count)}]}
                        """.utf8)
                case "SHA256SUMS": return Data("\(SHA256.hex(Array(zip)))  SuproWire-\(latest).zip\n".utf8)
                default: return zip
                }
            },
            unpack: { _ in world.add("unpack"); return "/staged/" + (world.latest ?? "") },
            inspect: { path in
                var facts = world.facts
                facts.version = facts.version ?? (path as NSString).lastPathComponent
                return facts
            },
            client: { world.client },
            discard: { world.add("discard " + $0) })
        let updater = Updater(version: AppVersion(1, 1, 0), pipeline: pipeline, actions: Updater.Actions(
            isRelease: { world.release }, isReplaceable: { world.replaceable },
            swap: { [unowned self] path in
                if self.swapFails { throw UpdateError("location") }
                world.add("swap " + path)
            },
            launch: { [unowned self] done in world.add("launch"); self.pending = done },
            quit: { world.add("quit") }))
        updater.isIdle = { [unowned self] in self.idle }
        updater.isFree = { [unowned self] in self.free }
        updater.onRestart = { [unowned self] in self.restarting.append($0) }
        updater.quiet = 0.05
        return updater
    }

    private func wait(_ what: String = "", _ seconds: TimeInterval = 5, until done: () -> Bool,
                      line: UInt = #line) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done(), "timeout " + what, line: line)
    }

    private func pass(_ seconds: TimeInterval = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func settled(_ updater: Updater, line: UInt = #line) {
        wait("settled", until: { updater.phase != .checking && updater.phase != .idle }, line: line)
    }

    // MARK: Installation

    func testAnUpdateInstallsItselfOnlyWhenNothingIsOpenOrInFlight() {
        idle = false
        let updater = updater()
        updater.tick()
        wait(until: { updater.ready == AppVersion(1, 2, 0) })
        XCTAssertEqual(updater.notice?.key, "update.readySoon")
        pass()
        updater.installWhenIdle()
        pass()
        XCTAssertEqual(world.count("launch"), 0)

        // The panel opens again before the quiet time is over.
        updater.quiet = 0.4
        idle = true
        updater.installWhenIdle()
        pass(0.1)
        idle = false
        updater.installWhenIdle()
        pass(0.6)
        XCTAssertEqual(world.count("launch"), 0)

        updater.quiet = 0.05
        idle = true
        updater.installWhenIdle()
        wait(until: { self.pending != nil })
        XCTAssertEqual(restarting, [true])
        XCTAssertEqual(world.count("quit"), 0)
        pending?(true)
        // The previous version is removed only after the next one runs.
        XCTAssertEqual(Array(world.log.suffix(4)), ["swap /staged/1.2.0", "launch", "discard /staged/1.2.0", "quit"])
    }

    func testASendThatStartsDuringTheLastCheckStopsTheInstallation() {
        automatic(false)
        let updater = updater()
        updater.check(asked: true)
        wait(until: { updater.ready != nil })
        updater.installNow()
        XCTAssertEqual(updater.phase, .installing(AppVersion(1, 2, 0)))
        free = false
        wait(until: { updater.ready != nil })
        XCTAssertFalse(world.log.contains { $0.hasPrefix("swap") || $0.hasPrefix("discard") })
        updater.installNow()
        XCTAssertNotNil(updater.ready)
        free = true
        updater.installNow()
        wait(until: { self.pending != nil })
    }

    func testAVersionThatDoesNotStartIsReplacedByThePreviousOne() {
        let updater = updater()
        updater.tick()
        wait(until: { self.pending != nil })
        pending?(false)
        XCTAssertEqual(Array(world.log.suffix(4)), ["swap /staged/1.2.0", "launch", "swap /staged/1.2.0", "discard /staged/1.2.0"])
        XCTAssertEqual(restarting, [true, false])
        XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "launch"))
        XCTAssertEqual(updater.notice?.action, .download(Release(version: AppVersion(1, 2, 0), size: 0).page))

        // Not again by itself, but when the user asks.
        pending = nil
        updater.check(asked: false)
        settled(updater)
        pass()
        XCTAssertNil(pending)
        XCTAssertEqual(world.count("unpack"), 1)
        world.latest = "1.2.1"
        updater.check(asked: false)
        wait(until: { self.pending != nil })
    }

    func testThePreviousVersionIsKeptIfItCannotBePutBack() {
        let updater = updater()
        updater.tick()
        wait(until: { self.pending != nil })
        swapFails = true
        pending?(false)
        XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "launch"))
        XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
    }

    func testADamagedStagedUpdateIsDownloadedAgain() {
        automatic(false)
        let updater = updater()
        updater.check(asked: true)
        wait(until: { updater.ready != nil })
        world.facts.signed = false
        updater.installNow()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "signature") })
        XCTAssertEqual(world.count("unpack"), 2)
        XCTAssertNil(pending)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("swap") })
    }

    func testACheckThatEndsDuringTheInstallationChangesNothing() {
        automatic(false)
        let updater = updater()
        updater.check(asked: true)
        wait(until: { updater.ready != nil })
        for latest in ["1.2.0", "1.1.0", "1.3.0"] {
            world.latest = latest
            updater.check(asked: false)
            updater.installNow()
            wait(until: { self.pending != nil })
            pass()
            XCTAssertEqual(updater.phase, .installing(AppVersion(1, 2, 0)), latest)
            if latest == "1.3.0" { XCTAssertEqual(world.count("discard /staged/1.3.0"), 1) }
            pending?(false)
            pending = nil
            world.latest = "1.2.0"
            updater.check(asked: true)
            wait(until: { updater.ready != nil })
        }
    }

    func testAFailedReplacementLeavesTheAppRunning() {
        swapFails = true
        let updater = updater()
        updater.tick()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "location") })
        XCTAssertNil(pending)
        XCTAssertEqual(restarting, [])
        XCTAssertEqual(world.log.last, "discard /staged/1.2.0")
    }

    func testTheClientIsCheckedAgainBeforeTheInstallation() {
        idle = false
        let updater = updater()
        updater.tick()
        wait(until: { updater.ready != nil })
        world.client = InstalledClient(version: ClientVersion(AppVersion(3, 1, 0)), status: .value(4), database: .value(8))
        idle = true
        updater.installWhenIdle()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "client_new") })
        XCTAssertNil(pending)
        XCTAssertNil(updater.notice)
    }

    // MARK: Checks

    func testNothingHappensByItselfWhenAutomaticUpdatesAreOff() {
        automatic(false)
        let updater = updater()
        updater.tick()
        updater.needed = true
        pass()
        XCTAssertEqual(world.log, [])
        XCTAssertEqual(updater.notice, Updater.Notice(key: "update.needed", version: nil, action: .check, dismissible: false))
        updater.needed = false
        XCTAssertNil(updater.notice)

        updater.check(asked: true)
        wait(until: { updater.ready != nil })
        XCTAssertEqual(updater.notice?.key, "update.ready")
        pass()
        XCTAssertNil(pending)

        // Turning it on installs the update that is ready.
        automatic(true)
        updater.settingsChanged()
        wait(until: { self.pending != nil })
    }

    func testNoCheckStartsWhileTheScreenIsLocked() {
        let updater = updater()
        updater.isPaused = { true }
        updater.tick()
        pass()
        XCTAssertEqual(world.log, [])
    }

    func testADayPassesBetweenAnsweredChecks() {
        world.latest = nil
        let updater = updater()
        updater.tick()
        wait(until: { updater.phase == .blocked(nil, "network") })
        XCTAssertNil(updater.notice)
        // Without an answer the next hourly tick tries again.
        world.latest = "1.1.0"
        updater.tick()
        wait(until: { updater.phase == .current })
        XCTAssertNil(updater.notice)
        updater.tick()
        pass()
        XCTAssertEqual(world.log, ["fetch latest"])
    }

    func testAnAppThatCannotReadTheClientChecksAtOnce() {
        world.latest = "1.1.0"
        let updater = updater()
        updater.tick()
        wait(until: { updater.phase == .current })
        XCTAssertEqual(world.count("fetch latest"), 1)
        // The check a moment ago still counts.
        updater.needed = true
        pass()
        XCTAssertEqual(world.count("fetch latest"), 1)
        XCTAssertEqual(updater.notice?.key, "update.none")
        XCTAssertEqual(updater.notice?.action, .check)

        let fresh = self.updater()
        world.latest = "1.2.0"
        world.client = InstalledClient(version: ClientVersion(AppVersion(3, 1, 0)), status: .value(4), database: .value(8))
        world.facts.compatibility = Compatibility(minimumClient: AppVersion(3, 0, 0), statusSchemas: [3, 4],
                                                  databaseSchemas: [8])
        fresh.needed = true
        wait(until: { self.pending != nil })
    }

    func testAWithdrawnReleaseIsNotInstalled() {
        idle = false
        let updater = updater()
        updater.tick()
        wait(until: { updater.ready != nil })
        // The same release is not downloaded twice.
        updater.check(asked: false)
        wait(until: { self.world.count("fetch latest") == 2 })
        pass()
        XCTAssertEqual(world.count("unpack"), 1)
        world.latest = nil
        updater.check(asked: false)
        pass()
        XCTAssertNotNil(updater.ready)
        world.latest = "1.1.0"
        updater.check(asked: false)
        wait(until: { updater.phase == .current })
        XCTAssertEqual(world.log.last, "discard /staged/1.2.0")
    }

    // MARK: Panel

    func testTheResultOfACheckTheUserAskedFor() {
        world.latest = "1.1.0"
        let updater = updater()
        updater.check(asked: true)
        XCTAssertEqual(updater.notice?.key, "update.checking")
        wait(until: { updater.phase == .current })
        XCTAssertEqual(updater.notice, Updater.Notice(key: "update.current", version: AppVersion(1, 1, 0)))
        updater.dismiss()
        XCTAssertNil(updater.notice)
        updater.check(asked: true)
        // A result that arrives after the panel closed is still shown once.
        updater.panelClosed()
        wait(until: { updater.phase == .current })
        XCTAssertNotNil(updater.notice)
        updater.panelClosed()
        XCTAssertNil(updater.notice)
        world.latest = nil
        updater.check(asked: true)
        wait(until: { updater.phase == .blocked(nil, "network") })
        XCTAssertEqual(updater.notice?.key, "update.error.network")
    }

    func testARefusedUpdateOffersTheDownloadPage() {
        let page = URL(string: "https://github.com/supronivelo/macos-suprowire/releases/tag/v1.2.0")!
        func notice(_ asked: Bool = false, _ change: () -> Void) -> Updater.Notice? {
            world = World()
            change()
            let updater = updater()
            updater.check(asked: asked)
            settled(updater)
            XCTAssertNil(pending)
            return updater.notice
        }
        func warning(_ key: String) -> Updater.Notice {
            Updater.Notice(key: key, version: AppVersion(1, 2, 0), warning: true, action: .download(page))
        }
        XCTAssertEqual(notice { world.facts.signed = false }, warning("update.error.signature"))
        XCTAssertEqual(notice { world.facts.team = "Q6L2SF6YDW" }, warning("update.error.signature"))
        XCTAssertEqual(notice { world.facts.notarized = false }, warning("update.error.signature"))
        XCTAssertEqual(notice { world.facts.version = "1.0.0" }, warning("update.error.unverified"))
        XCTAssertEqual(notice { world.facts.compatibility = nil }, warning("update.error.unverified"))
        XCTAssertEqual(notice { world.release = false }?.key, "update.error.self_built")
        XCTAssertEqual(notice { world.replaceable = false }?.action, .download(page))
        // A held update needs nothing from the user, so it is shown only on request.
        XCTAssertNil(notice { world.facts.minimumSystem = "99.0" })
        XCTAssertEqual(notice(true) { world.facts.minimumSystem = "99.0" }?.key, "update.error.system")
    }

    func testEveryTextExists() {
        for lang in Strings.languages {
            let strings = Strings(language: lang)
            for key in ["checksum", "signature", "unverified", "system", "client_old", "client_new", "client_unknown",
                        "location", "self_built", "launch", "network", "incomplete"] {
                XCTAssertTrue(strings.has("update.error." + key), key)
            }
            for key in ["checking", "current", "needed", "none", "ready", "readySoon", "installing", "install", "check",
                        "download", "dismiss"] {
                XCTAssertTrue(strings.has("update." + key), key)
            }
        }
    }
}

/// The files and signatures that macOS handles, with bundles in a temporary folder.
final class UpdateSystemTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        let path = NSTemporaryDirectory() + "suprowire-update-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let real = try XCTUnwrap(realpath(path, nil))
        root = String(cString: real)
        free(real)
    }

    override func tearDown() {
        chmod(root, 0o700)
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: String...) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// A small app, signed ad hoc.
    private func app(_ path: String, _ version: String) throws {
        try FileManager.default.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": BundleFacts.identifier, "CFBundleExecutable": "SuproWire",
                                   "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: path + "/Contents/MacOS/SuproWire")
        XCTAssertEqual(run("/usr/bin/codesign", "--force", "--sign", "-", path), 0)
    }

    private func version(_ path: String) -> String? {
        NSDictionary(contentsOfFile: path + "/Contents/Info.plist")?["CFBundleShortVersionString"] as? String
    }

    private func installed() throws -> InstalledApp {
        let path = root + "/My SuproWire.app"
        try app(path, "1.1.0")
        return InstalledApp(path: path, version: AppVersion(1, 1, 0))
    }

    private func zip(_ folder: String) throws -> Data {
        XCTAssertEqual(run("/usr/bin/ditto", "-c", "-k", folder, root + "/test.zip"), 0)
        return try Data(contentsOf: URL(fileURLWithPath: root + "/test.zip"))
    }

    func testTheBundlesAreExchangedAndThePreviousOneIsRemoved() throws {
        let old = try installed()
        XCTAssertTrue(old.isReplaceable)
        try app(root + "/new/SuproWire.app", "1.2.0")
        let staged = try UpdateSystem.unpack(zip(root + "/new"), for: old)
        XCTAssertEqual(version(staged), "1.2.0")
        let folder = (((staged as NSString).deletingLastPathComponent) as NSString).deletingLastPathComponent
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["unpacked"])

        try UpdateSystem.swap(staged, old.path)
        XCTAssertEqual(version(old.path), "1.2.0")
        XCTAssertEqual(version(staged), "1.1.0")
        // Once more for a version that does not start.
        try UpdateSystem.swap(staged, old.path)
        XCTAssertEqual(version(old.path), "1.1.0")
        UpdateSystem.discard(staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(version(old.path), "1.1.0")

        XCTAssertThrowsError(try UpdateSystem.swap(staged, old.path)) {
            XCTAssertEqual($0 as? UpdateError, UpdateError("location"))
        }
        // Only a folder made by `unpack` can be removed.
        UpdateSystem.discard(old.path)
        XCTAssertEqual(version(old.path), "1.1.0")
    }

    func testOnlyOneAppIsUnpacked() throws {
        let old = try installed()
        func refused(_ zip: Data, _ name: String) {
            XCTAssertThrowsError(try UpdateSystem.unpack(zip, for: old), name) {
                XCTAssertEqual($0 as? UpdateError, UpdateError("unpack"), name)
            }
        }
        refused(Data("not a zip".utf8), "garbage")
        try app(root + "/two/SuproWire.app", "1.2.0")
        try app(root + "/two/Other.app", "1.2.0")
        refused(try zip(root + "/two"), "two apps")
        try app(root + "/other/Other.app", "1.2.0")
        refused(try zip(root + "/other"), "another name")
        try FileManager.default.createDirectory(atPath: root + "/link", withIntermediateDirectories: true)
        symlink(old.path, root + "/link/SuproWire.app")
        refused(try zip(root + "/link"), "symbolic link")
        XCTAssertEqual(version(old.path), "1.1.0")
    }

    func testAnAppInAReadOnlyFolderIsNotReplaceable() throws {
        let old = try installed()
        chmod(root, 0o500)
        XCTAssertFalse(old.isReplaceable)
        chmod(root, 0o700)
        XCTAssertTrue(old.isReplaceable)
        XCTAssertFalse(InstalledApp(path: "/System/Applications/Calculator.app", version: AppVersion(1, 0, 0)).isReplaceable)
        XCTAssertNil(InstalledApp(bundle: Bundle(for: Self.self)))
    }

    func testOnlyADeveloperIDSignatureCounts() throws {
        try app(root + "/SuproWire.app", "1.2.0")
        XCTAssertFalse(UpdateSystem.inspect(root + "/SuproWire.app").signed)
        // Signed by Apple, but not with a Developer ID.
        XCTAssertFalse(UpdateSystem.inspect("/System/Applications/Calculator.app").signed)
        XCTAssertFalse(UpdateSystem.inspect(root + "/missing.app").signed)
    }

    func testTheFeedRefusesOtherHosts() {
        for url in ["http://github.com/x", "https://example.com/x", "file:///etc/hosts"] {
            XCTAssertThrowsError(try GitHubFeed.fetch(URL(string: url)!, limit: 10)) {
                XCTAssertEqual($0 as? UpdateError, UpdateError("network"))
            }
        }
    }
}

/// Checks a signed and notarized release with the rules of the updater before
/// it is published: `SUPROWIRE_RELEASE_DIR=$PWD/dist swift test --filter ReleaseTests`.
final class ReleaseTests: XCTestCase {
    private var folder: URL!
    private var release: Release!
    private var zip = Data()
    private var sums = Data()
    private var root: URL!

    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["SUPROWIRE_RELEASE_DIR"], !path.isEmpty else {
            throw XCTSkip("SUPROWIRE_RELEASE_DIR is not set")
        }
        folder = URL(fileURLWithPath: path, isDirectory: true)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("VERSION")
        let text = try ProcessInfo.processInfo.environment["SUPROWIRE_RELEASE_VERSION"]
            ?? String(contentsOf: source, encoding: .utf8)
        let version = try XCTUnwrap(AppVersion(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        zip = try Data(contentsOf: folder.appendingPathComponent("SuproWire-\(version).zip"))
        sums = try Data(contentsOf: folder.appendingPathComponent(Release.sumsName))
        release = Release(version: version, size: zip.count)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("suprowire-release-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func pipeline(_ zip: Data, _ sums: Data) -> UpdatePipeline {
        let app = InstalledApp(path: root.path, version: AppVersion(0, 0, 1))
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return UpdatePipeline(installed: app.version, system: [system.majorVersion, system.minorVersion, system.patchVersion],
                              fetch: { url, _ in url.lastPathComponent == Release.sumsName ? sums : zip },
                              unpack: { try UpdateSystem.unpack($0, for: app) }, inspect: { UpdateSystem.inspect($0) },
                              client: { nil }, discard: { UpdateSystem.discard($0) })
    }

    private func result(_ zip: Data, _ sums: Data? = nil) -> String {
        let new = sums ?? Data("\(SHA256.hex(Array(zip)))  \(release.zipName)\n".utf8)
        let pipeline = pipeline(zip, new)
        do {
            pipeline.discard(try pipeline.prepare(Release(version: release.version, size: zip.count)))
            return "ok"
        } catch {
            return UpdateError.code(error)
        }
    }

    func testTheUpdaterAcceptsThisRelease() throws {
        let pipeline = pipeline(zip, sums)
        let path = try pipeline.prepare(release)
        defer { pipeline.discard(path) }
        let facts = UpdateSystem.inspect(path)
        XCTAssertTrue(facts.isRelease && facts.notarized)
        XCTAssertEqual(facts.compatibility, Compatibility.current)
    }

    func testTheUpdaterRefusesAChangedCopy() throws {
        var flipped = zip
        flipped[flipped.count / 2] ^= 1
        XCTAssertEqual(result(flipped, sums), "checksum")

        // Changed and packed again, with a matching checksum.
        let app = root.appendingPathComponent("SuproWire.app")
        func changed(_ change: () throws -> Void) throws -> String {
            try? FileManager.default.removeItem(at: app)
            let source = root.appendingPathComponent("source.zip")
            try zip.write(to: source)
            try tool("/usr/bin/ditto", "-x", "-k", source.path, root.path)
            try change()
            let target = root.appendingPathComponent("changed.zip")
            try tool("/usr/bin/ditto", "-c", "-k", "--keepParent", app.path, target.path)
            return result(try Data(contentsOf: target))
        }
        XCTAssertEqual(try changed {}, "ok")
        XCTAssertEqual(try changed {
            let texts = app.appendingPathComponent("Contents/Resources/i18n/en.json")
            var data = try Data(contentsOf: texts)
            data.append(0x0a)
            try data.write(to: texts)
        }, "signature")
        XCTAssertEqual(try changed {
            try tool("/usr/bin/plutil", "-replace", "CFBundleShortVersionString", "-string", "99.0.0",
                     app.appendingPathComponent("Contents/Info.plist").path)
        }, "signature")
        XCTAssertEqual(try changed { try tool("/usr/bin/codesign", "--force", "--sign", "-", app.path) }, "signature")
    }

    private func tool(_ path: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, path)
    }
}
