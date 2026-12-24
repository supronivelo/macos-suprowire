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
        private var _unsigned: Set<String> = []
        private var _files = [World.installed: BundleIdentity(device: 1, inode: 1, version: "1.1.0", code: nil)]
        private var _inode: UInt64 = 1
        private var _held: Set<String> = [], _arrived: Set<String> = []

        static let installed = "/Applications/SuproWire.app"

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        /// Nil means that GitHub cannot be reached.
        var latest: String? { get { locked { _latest } } set { locked { _latest = newValue } } }
        /// Without a version the bundle has the one of its release.
        var facts: BundleFacts { get { locked { _facts } } set { locked { _facts = newValue } } }
        var client: InstalledClient { get { locked { _client } } set { locked { _client = newValue } } }
        var release: Bool { get { locked { _release } } set { locked { _release = newValue } } }
        var replaceable: Bool { get { locked { _replaceable } } set { locked { _replaceable = newValue } } }
        /// Versions whose download is not signed properly.
        var unsigned: Set<String> { get { locked { _unsigned } } set { locked { _unsigned = newValue } } }
        var log: [String] { locked { _log } }
        func add(_ entry: String) { locked { _log.append(entry) } }
        func count(_ entry: String) -> Int { log.filter { $0 == entry }.count }

        /// The bundles on the disk.
        var files: [String: BundleIdentity] { locked { _files } }
        @discardableResult
        func put(_ version: String, at path: String = World.installed) -> BundleIdentity {
            locked {
                _inode += 1
                let bundle = BundleIdentity(device: 1, inode: _inode, version: version, code: nil)
                _files[path] = bundle
                return bundle
            }
        }
        func exchange(_ staged: String) {
            locked { (_files[staged], _files[World.installed]) = (_files[World.installed], _files[staged]) }
        }
        func remove(_ path: String) { locked { _files[path] = nil } }
        /// Runs right before or after the next swap.
        var beforeSwap: (() -> Void)?
        var afterSwap: (() -> Void)?

        /// Stops at `name` until `release`.
        func hold(_ name: String) { locked { _held.insert(name); _arrived.remove(name) } }
        func release(_ name: String) { locked { _ = _held.remove(name) } }
        func arrived(_ name: String) -> Bool { locked { _arrived.contains(name) } }
        func pass(_ name: String) {
            locked { _ = _arrived.insert(name) }
            while locked({ _held.contains(name) }) { Thread.sleep(forTimeInterval: 0.005) }
        }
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
                world.pass(url.lastPathComponent)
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
            unpack: { _ in
                world.add("unpack")
                let path = "/staged/" + (world.latest ?? "")
                world.put(world.latest ?? "", at: path)
                return path
            },
            inspect: { path in
                world.pass("inspect")
                var facts = world.facts
                facts.version = facts.version ?? (path as NSString).lastPathComponent
                if world.unsigned.contains((path as NSString).lastPathComponent) { facts.signed = false }
                return facts
            },
            client: { world.client },
            discard: { world.add("discard " + $0); world.remove($0) })
        let updater = Updater(version: AppVersion(1, 1, 0), pipeline: pipeline, actions: Updater.Actions(
            isRelease: { world.release }, isReplaceable: { world.replaceable },
            installed: World.installed, identity: { world.files[$0] },
            swap: { [unowned self] path, expected in
                if let change = world.beforeSwap {
                    world.beforeSwap = nil
                    change()
                }
                guard world.files[path] == expected else { return false }
                if self.swapFails { throw UpdateError("location") }
                world.add("swap " + path)
                world.exchange(path)
                if let change = world.afterSwap {
                    world.afterSwap = nil
                    change()
                }
                return true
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

    /// A click waits for a check that runs, and installs only the version it showed.
    func testAClickDuringACheckWaitsForItsResult() {
        automatic(false)
        for latest in ["1.2.0", "1.1.0", "1.3.0", "1.2.1"] {
            world = World()
            pending = nil
            let updater = updater()
            updater.check(asked: true)
            wait(until: { updater.ready != nil })
            world.latest = latest
            world.unsigned = ["1.2.1"]
            world.hold("latest")
            updater.check(asked: false)
            wait(until: { self.world.arrived("latest") })
            updater.installNow()
            XCTAssertEqual(updater.notice?.key, "update.checking", latest)
            pass(0.1)
            XCTAssertNil(pending, latest)
            world.release("latest")
            switch latest {
            case "1.2.0":
                wait(latest, until: { self.pending != nil })
            case "1.1.0":
                wait(latest, until: { updater.phase == .current })
                XCTAssertEqual(world.count("discard /staged/1.2.0"), 1)
            case "1.3.0":
                wait(latest, until: { updater.ready == AppVersion(1, 3, 0) })
                XCTAssertEqual(updater.notice?.key, "update.ready")
            default:
                wait(latest, until: { updater.phase == .blocked(AppVersion(1, 2, 1), "signature") })
                XCTAssertEqual(world.count("discard /staged/1.2.0"), 1)
            }
            pass()
            if latest != "1.2.0" {
                XCTAssertNil(pending, latest)
                XCTAssertFalse(world.log.contains { $0.hasPrefix("swap") }, latest)
            }
        }
    }

    func testARefusedNewerReleaseStopsTheOneThatIsReady() {
        let page = URL(string: "https://github.com/supronivelo/macos-suprowire/releases/tag/v1.2.1")!
        idle = false
        let updater = updater()
        updater.tick()
        wait(until: { updater.ready == AppVersion(1, 2, 0) })
        world.latest = "1.2.1"
        world.unsigned = ["1.2.1"]
        updater.check(asked: true)
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 1), "signature") })
        XCTAssertEqual(updater.notice, Updater.Notice(key: "update.error.signature", version: AppVersion(1, 2, 1),
                                                      warning: true, action: .download(page)))
        XCTAssertEqual(world.count("discard /staged/1.2.0"), 1)
        idle = true
        updater.installWhenIdle()
        pass()
        XCTAssertNil(pending)

        // GitHub cannot be read, or the newer release waits for a newer macOS:
        // the verified update stays.
        for offline in [true, false] {
            world = World()
            idle = false
            let updater = self.updater()
            updater.tick()
            wait(until: { updater.ready == AppVersion(1, 2, 0) })
            world.latest = offline ? nil : "1.2.1"
            if !offline { world.facts.minimumSystem = "99.0" }
            world.hold("latest")
            world.release("latest")
            updater.check(asked: true)
            if offline {
                wait(until: { self.world.arrived("latest") })
            } else {
                wait(until: { self.world.count("discard /staged/1.2.1") == 1 })
            }
            pass()
            XCTAssertEqual(updater.ready, AppVersion(1, 2, 0))
            XCTAssertEqual(world.count("discard /staged/1.2.0"), 0)
        }
    }

    // MARK: Another copy

    func testAnotherCopyPutInPlaceIsNeitherReplacedNorRemoved() {
        idle = false
        let updater = updater()
        updater.tick()
        wait(until: { updater.ready == AppVersion(1, 2, 0) })
        // Someone installs another version by hand while this one runs.
        let other = world.put("1.2.5")
        idle = true
        updater.installWhenIdle()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "changed") })
        XCTAssertNil(pending)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("swap") })
        XCTAssertEqual(world.files[World.installed], other)
        XCTAssertEqual(updater.notice, Updater.Notice(key: "update.error.changed", version: AppVersion(1, 2, 0)))

        // Later checks download nothing.
        updater.check(asked: false)
        settled(updater)
        pass()
        XCTAssertEqual(world.count("unpack"), 1)
        XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "changed"))
    }

    func testACopyPutInPlaceDuringTheSwapGetsItsPlaceBack() {
        let updater = updater()
        var other: BundleIdentity?
        world.beforeSwap = { other = self.world.put("1.2.5") }
        updater.tick()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "changed") })
        XCTAssertNil(pending)
        XCTAssertEqual(restarting, [])
        XCTAssertEqual(world.files[World.installed], other)
        XCTAssertEqual(Array(world.log.suffix(3)), ["swap /staged/1.2.0", "swap /staged/1.2.0", "discard /staged/1.2.0"])
    }

    func testAFailedStartDoesNotPutThePreviousVersionOverAnotherCopy() {
        let updater = updater()
        updater.tick()
        wait(until: { self.pending != nil })
        let previous = world.files["/staged/1.2.0"]
        XCTAssertEqual(previous?.version, "1.1.0")
        let other = world.put("1.2.5")
        pending?(false)
        XCTAssertEqual(world.count("swap /staged/1.2.0"), 1)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
        XCTAssertEqual(world.files[World.installed], other)
        XCTAssertEqual(world.files["/staged/1.2.0"], previous)
        XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "changed"))
    }

    func testACopyPutInPlaceDuringTheRollbackKeepsItsPlace() {
        let updater = updater()
        updater.tick()
        wait(until: { self.pending != nil })
        let previous = world.files["/staged/1.2.0"]
        var other: BundleIdentity?
        world.beforeSwap = { other = self.world.put("1.2.5") }
        pending?(false)
        XCTAssertNotNil(other)
        XCTAssertEqual(world.files[World.installed], other)
        XCTAssertEqual(world.files["/staged/1.2.0"], previous)
        XCTAssertEqual(world.count("swap /staged/1.2.0"), 3)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
        XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "changed"))
    }

    func testAReplacedBackupIsNeitherPutBackNorRemoved() {
        for started in [false, true] {
            world = World()
            pending = nil
            let updater = updater()
            updater.tick()
            wait(until: { self.pending != nil })
            let installed = world.files[World.installed]
            let other = world.put("1.2.5", at: "/staged/1.2.0")
            pending?(started)
            XCTAssertEqual(world.files[World.installed], installed)
            XCTAssertEqual(world.files["/staged/1.2.0"], other)
            XCTAssertEqual(world.count("swap /staged/1.2.0"), 1)
            XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
            if started {
                XCTAssertEqual(world.log.last, "quit")
            } else {
                XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "changed"))
            }
        }
    }

    func testABackupReplacedDuringTheRollbackIsNotPutInPlace() {
        let updater = updater()
        updater.tick()
        wait(until: { self.pending != nil })
        let installed = world.files[World.installed]
        var other: BundleIdentity?
        // After the last check, right before the swap back.
        world.beforeSwap = { other = self.world.put("1.2.5", at: "/staged/1.2.0") }
        pending?(false)
        XCTAssertNotNil(other)
        XCTAssertEqual(world.files[World.installed], installed)
        XCTAssertEqual(world.files["/staged/1.2.0"], other)
        // The changed backup was rejected before the second exchange.
        XCTAssertEqual(world.count("swap /staged/1.2.0"), 1)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
        XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "changed"))
    }

    func testACopyPutInPlaceRightAfterTheSwapIsNotStarted() {
        let updater = updater()
        var other: BundleIdentity?
        world.afterSwap = { other = self.world.put("1.2.5") }
        updater.tick()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "changed") })
        XCTAssertNotNil(other)
        XCTAssertEqual(world.files[World.installed], other)
        XCTAssertEqual(world.files["/staged/1.2.0"]?.version, "1.1.0")
        XCTAssertNil(pending)
        XCTAssertEqual(restarting, [])
        XCTAssertEqual(world.count("swap /staged/1.2.0"), 1)
        XCTAssertFalse(world.log.contains { $0 == "launch" || $0.hasPrefix("discard") })
        XCTAssertEqual(updater.notice?.key, "update.error.changed")
    }

    func testACopyInstalledRightAfterRollbackStaysInstalled() {
        let updater = updater()
        updater.tick()
        wait(until: { self.pending != nil })
        var other: BundleIdentity?
        world.afterSwap = { other = self.world.put("1.2.5") }
        pending?(false)
        XCTAssertNotNil(other)
        XCTAssertEqual(world.files[World.installed], other)
        XCTAssertEqual(world.count("swap /staged/1.2.0"), 2)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
        XCTAssertEqual(updater.phase, .blocked(AppVersion(1, 2, 0), "changed"))
    }

    func testAReplacedDownloadNeverBecomesTheInstalledApp() {
        for duringCheck in [false, true] {
            world = World()
            let updater = updater()
            idle = false
            updater.tick()
            wait(until: { updater.ready != nil })
            let original = world.files[World.installed]
            let path = "/staged/1.2.0"
            var other: BundleIdentity?
            if duringCheck {
                world.hold("inspect")
                updater.installNow()
                wait(until: { self.world.arrived("inspect") })
                other = world.put("1.2.5", at: path)
                world.release("inspect")
            } else {
                world.beforeSwap = { other = self.world.put("1.2.5", at: path) }
                updater.installNow()
            }
            wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "changed") })
            XCTAssertNotNil(other)
            XCTAssertEqual(world.files[World.installed], original)
            XCTAssertEqual(world.files[path], other)
            XCTAssertNil(pending)
            XCTAssertFalse(world.log.contains { $0.hasPrefix("swap") || $0.hasPrefix("discard") })
        }
    }

    func testTheSwapThatGivesACopyItsPlaceBackChecksBothSides() {
        // The new version is replaced right after the first swap: nothing is
        // swapped back, and the copy at the installed path stays.
        var updater = self.updater()
        var first: BundleIdentity?, second: BundleIdentity?
        world.beforeSwap = { first = self.world.put("1.2.5") }
        world.afterSwap = { second = self.world.put("1.2.6") }
        updater.tick()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "changed") })
        XCTAssertEqual(world.files[World.installed], second)
        XCTAssertEqual(world.files["/staged/1.2.0"], first)
        XCTAssertEqual(world.count("swap /staged/1.2.0"), 1)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
        XCTAssertNil(pending)

        // Another copy arrives during the swap that gives the first one its
        // place back. The last one stays installed.
        world = World()
        updater = self.updater()
        world.beforeSwap = {
            first = self.world.put("1.2.5")
            self.world.beforeSwap = { second = self.world.put("1.2.6") }
        }
        updater.tick()
        wait(until: { updater.phase == .blocked(AppVersion(1, 2, 0), "changed") })
        XCTAssertEqual(world.files[World.installed], second)
        XCTAssertEqual(world.files["/staged/1.2.0"], first)
        XCTAssertEqual(world.count("swap /staged/1.2.0"), 3)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("discard") })
        XCTAssertNil(pending)
    }

    // MARK: Turning it off

    func testTurningAutomaticUpdatesOffStopsAnInstallationThatHasStarted() {
        idle = false
        let updater = updater()
        updater.tick()
        wait(until: { updater.ready != nil })
        world.hold("inspect")
        idle = true
        updater.installWhenIdle()
        wait(until: { self.world.arrived("inspect") })
        XCTAssertEqual(updater.phase, .installing(AppVersion(1, 2, 0)))
        automatic(false)
        updater.settingsChanged()
        world.release("inspect")
        wait(until: { updater.ready != nil })
        pass()
        XCTAssertNil(pending)
        XCTAssertFalse(world.log.contains { $0.hasPrefix("swap") })
        XCTAssertEqual(updater.notice?.key, "update.ready")
    }

    func testTurningAutomaticUpdatesOffStopsTheNextDownloadOfADamagedUpdate() {
        idle = false
        let updater = updater()
        updater.tick()
        wait(until: { updater.ready != nil })
        world.hold("inspect")
        idle = true
        updater.installWhenIdle()
        wait(until: { self.world.arrived("inspect") })
        world.unsigned = ["1.2.0"]
        automatic(false)
        updater.settingsChanged()
        world.release("inspect")
        wait(until: { self.world.count("discard /staged/1.2.0") == 1 })
        pass()
        XCTAssertEqual(world.count("unpack"), 1)
        XCTAssertEqual(world.count("fetch latest"), 1)
        XCTAssertEqual(updater.phase, .idle)
        XCTAssertNil(pending)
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
                        "location", "self_built", "launch", "network", "incomplete", "changed"] {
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

    func testTheCheckedExchangeUsesOnlyTheExpectedCopy() throws {
        let old = try installed()
        let previous = try XCTUnwrap(UpdateSystem.identity(old.path))
        let staged = root + "/new/SuproWire.app"
        try app(staged, "1.2.0")
        let download = try XCTUnwrap(UpdateSystem.identity(staged))
        try FileManager.default.moveItem(atPath: staged, toPath: root + "/saved.app")
        try app(staged, "1.2.0")
        let other = try XCTUnwrap(UpdateSystem.identity(staged))
        XCTAssertNotEqual(download, other)
        XCTAssertFalse(try UpdateSystem.checkedExchange(staged, old.path, expected: download))
        XCTAssertEqual(UpdateSystem.identity(old.path), previous)
        XCTAssertEqual(UpdateSystem.identity(staged), other)
        XCTAssertTrue(try UpdateSystem.checkedExchange(staged, old.path, expected: other))
        XCTAssertEqual(UpdateSystem.identity(old.path), other)
        XCTAssertEqual(UpdateSystem.identity(staged), previous)
        XCTAssertTrue(try UpdateSystem.checkedExchange(staged, old.path, expected: previous))
        XCTAssertEqual(UpdateSystem.identity(old.path), previous)
        XCTAssertEqual(UpdateSystem.identity(staged), other)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root + "/new"), ["SuproWire.app"])
    }

    func testDiscardLeavesAnotherBundleInTheFolderAlone() throws {
        let staged = root + "/unpacked/SuproWire.app"
        let other = root + "/unpacked/Another.app"
        try app(staged, "1.2.0")
        try app(other, "1.2.1")
        let identity = try XCTUnwrap(UpdateSystem.identity(other))
        UpdateSystem.discard(staged)
        XCTAssertNil(UpdateSystem.identity(staged))
        XCTAssertEqual(UpdateSystem.identity(other), identity)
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

    func testTheIdentityOfABundleFollowsItsFile() throws {
        let old = try installed()
        let first = try XCTUnwrap(UpdateSystem.identity(old.path))
        XCTAssertEqual(first.version, "1.1.0")
        XCTAssertNotNil(first.code)
        XCTAssertEqual(UpdateSystem.identity(old.path), first)

        // A copy of the same version, put in its place.
        let copy = root + "/copy/SuproWire.app"
        try app(copy, "1.1.0")
        let other = try XCTUnwrap(UpdateSystem.identity(copy))
        XCTAssertNotEqual(other, first)
        try UpdateSystem.swap(copy, old.path)
        XCTAssertEqual(UpdateSystem.identity(old.path), other)
        XCTAssertEqual(UpdateSystem.identity(copy), first)

        // Changed in place, and signed again.
        let info: [String: Any] = ["CFBundleIdentifier": BundleFacts.identifier, "CFBundleExecutable": "SuproWire",
                                   "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.1.1"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: copy + "/Contents/Info.plist"))
        let changed = try XCTUnwrap(UpdateSystem.identity(copy))
        XCTAssertEqual(changed.version, "1.1.1")
        XCTAssertEqual(changed.code, first.code)
        XCTAssertEqual(run("/usr/bin/codesign", "--force", "--sign", "-", copy), 0)
        XCTAssertNotEqual(UpdateSystem.identity(copy)?.code, first.code)
        XCTAssertNil(UpdateSystem.identity(root + "/missing.app"))
        XCTAssertNil(UpdateSystem.identity(copy + "/Contents/Info.plist"))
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
