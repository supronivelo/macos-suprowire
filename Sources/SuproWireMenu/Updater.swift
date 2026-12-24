import AppKit
import Combine
import Foundation
import SuproWireKit

/// Finds, prepares and installs new versions of this app. The rules are in
/// `Update.swift` of the Kit and the macOS parts in `UpdateSystem.swift`.
@MainActor
final class Updater: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case current
        /// Verified and unpacked at the path.
        case ready(Release, String)
        case installing(AppVersion)
        /// Nothing was installed. The version is nil if none was found.
        case blocked(AppVersion?, String)
    }

    /// What the panel shows, if anything.
    struct Notice: Equatable {
        enum Action: Equatable {
            case none, check, install
            case download(URL)
        }
        let key: String
        let version: AppVersion?
        var warning = false
        var action = Action.none
        var dismissible = true
    }

    /// Everything outside this class, so the tests replace it.
    struct Actions {
        /// Only a release build replaces itself.
        var isRelease: @Sendable () -> Bool
        var isReplaceable: @Sendable () -> Bool
        /// The path of this app.
        var installed: String
        /// Which bundle is at a path now, nil if none.
        var identity: @Sendable (_ path: String) -> BundleIdentity?
        /// Returns false on an identity or staging conflict.
        var swap: (_ staged: String, _ expected: BundleIdentity) throws -> Bool
        var launch: (_ done: @escaping @MainActor (Bool) -> Void) -> Void
        var quit: () -> Void
    }

    let version: AppVersion
    private let pipeline: UpdatePipeline
    private let actions: Actions
    /// The bundle that this process started from. Only it is replaced.
    private let original: BundleIdentity?

    @Published private(set) var phase = Phase.idle
    /// The user asked, so show every result.
    @Published private(set) var asked = false
    /// The app cannot read the installed client. Only a newer app helps.
    @Published var needed = false { didSet { if needed && !oldValue { clientChanged() } } }
    @Published private var dismissed: Notice?
    /// A click on Install while a check runs. It counts for this version only.
    @Published private var queued: AppVersion?

    /// A restart loses nothing now, and the user is not looking.
    var isIdle: @MainActor () -> Bool = { false }
    /// The user clicked the button. Only work in progress stops the installation.
    var isFree: @MainActor () -> Bool = { false }
    /// The screen is locked. No check starts by itself.
    var isPaused: @MainActor () -> Bool = { false }
    /// Stops the panel from opening while the next version starts.
    var onRestart: (Bool) -> Void = { _ in }
    /// The panel has to stay closed for this long before an automatic restart.
    var quiet: TimeInterval = 30

    private var lastAttempt: TimeInterval?
    private var lastAnswer: TimeInterval?
    private var rejected: Set<AppVersion> = []
    private var searching = false
    private var wasAutomatic = Settings.automaticUpdates
    private var hourly: Timer?
    private var waiting: Timer?

    private static let hour: TimeInterval = 3600
    /// Results that need nothing from the user. Shown only when asked.
    private static let silent: Set<String> = ["network", "incomplete", "system", "client_old", "client_new"]
    /// Several checks share one text. What failed exactly does not help the user.
    private static let texts = [
        "team": "signature", "identifier": "signature", "notarization": "signature", "version": "unverified",
        "undeclared": "unverified", "unpack": "unverified", "failed": "unverified",
    ]
    /// Failures that a later try can repair.
    private static let temporary: Set<String> = ["network", "incomplete", "client_unknown"]
    /// Failures of a newer release that say nothing against the one that is ready.
    private static let keeps = temporary.union(["system", "client_old", "client_new"])

    init(version: AppVersion, pipeline: UpdatePipeline, actions: Actions) {
        self.version = version
        self.pipeline = pipeline
        self.actions = actions
        original = actions.identity(actions.installed)
    }

    /// Nil outside an app bundle.
    convenience init?(bundle: Bundle, wire: Wire) {
        guard let app = InstalledApp(bundle: bundle) else { return nil }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        self.init(
            version: app.version,
            pipeline: UpdatePipeline(
                installed: app.version, system: [system.majorVersion, system.minorVersion, system.patchVersion],
                fetch: { try GitHubFeed.fetch($0, limit: $1) },
                unpack: { try UpdateSystem.unpack($0, for: app) },
                inspect: { UpdateSystem.inspect($0) },
                client: { try wire.installedClient() },
                discard: { UpdateSystem.discard($0) }),
            actions: Actions(
                isRelease: { UpdateSystem.inspect(app.path).isRelease },
                isReplaceable: { app.isReplaceable },
                installed: app.path,
                identity: { UpdateSystem.identity($0) },
                swap: { try UpdateSystem.checkedExchange($0, app.path, expected: $1) },
                launch: { UpdateSystem.launch(app.path, $0) },
                quit: { NSApp.terminate(nil) }))
    }

    var automatic: Bool { Settings.automaticUpdates }

    // MARK: Schedule

    /// Checks soon after the launch and then about once a day. An hourly timer
    /// notices that a day has passed even if the Mac slept.
    func start() {
        hourly = Timer.scheduledTimer(withTimeInterval: Updater.hour, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.tick() }
    }

    func tick() {
        guard automatic, !isPaused() else { return }
        let period = (needed ? 1 : 24) * Updater.hour - 60
        let due = lastAnswer.map { abs(now - $0) >= period } ?? true
        if due { check(asked: false) } else { installWhenIdle() }
    }

    func settingsChanged() {
        if automatic == wasAutomatic { return }
        wasAutomatic = automatic
        objectWillChange.send()
        if automatic { tick() } else { installWhenIdle() }
    }

    /// Wall-clock time, because the system uptime stops during sleep.
    private var now: TimeInterval { Date().timeIntervalSinceReferenceDate }

    private func clientChanged() {
        guard automatic, lastAttempt.map({ abs(now - $0) > 600 }) ?? true else { return }
        check(asked: false)
    }

    // MARK: Check

    private enum Found: Sendable {
        case current
        case unchanged
        case ready(Release, String)
        case blocked(AppVersion?, String)
    }

    func check(asked: Bool) {
        if asked {
            self.asked = true
            dismissed = nil
        }
        if searching { return }
        if case .installing = phase { return }
        var have: AppVersion?
        if case .ready(let release, _) = phase { have = release.version } else { phase = .checking }
        searching = true
        lastAttempt = now
        let pipeline = self.pipeline, actions = (self.actions.isRelease, self.actions.isReplaceable)
        let installed = self.actions.installed, identity = self.actions.identity, original = self.original
        let rejected = asked ? [] : self.rejected
        Task.detached { [have] in
            let found = Updater.find(pipeline, isRelease: actions.0, isReplaceable: actions.1,
                                     isOriginal: { original != nil && identity(installed) == original },
                                     have: have, rejected: rejected)
            await MainActor.run { self.apply(found) }
        }
    }

    nonisolated private static func find(_ pipeline: UpdatePipeline, isRelease: () -> Bool, isReplaceable: () -> Bool,
                                         isOriginal: () -> Bool, have: AppVersion?,
                                         rejected: Set<AppVersion>) -> Found {
        var version: AppVersion?
        do {
            guard let release = try pipeline.newer() else { return .current }
            version = release.version
            if version == have { return .unchanged }
            if rejected.contains(release.version) { return .blocked(version, "launch") }
            // Another copy was put in place of this one. It is not replaced.
            guard isOriginal() else { return .blocked(version, "changed") }
            guard isRelease() else { return .blocked(version, "self_built") }
            guard isReplaceable() else { return .blocked(version, "location") }
            return .ready(release, try pipeline.prepare(release))
        } catch {
            return .blocked(version, UpdateError.code(error))
        }
    }

    private func apply(_ found: Found) {
        searching = false
        if case .installing = phase {
            // The check was overtaken. The next one starts from the result.
            if case .ready(_, let path) = found { pipeline.discard(path) }
            return
        }
        if case .blocked(_, let code) = found, Updater.temporary.contains(code) {} else { lastAnswer = now }
        if case .ready(_, let old) = phase {
            switch found {
            // Keep the verified update while GitHub cannot be read, or while the
            // newer release only waits for something.
            case .unchanged: return settled()
            case .blocked(let version, let code) where version == nil || Updater.keeps.contains(code): return settled()
            // `current` means that the release was withdrawn. A refused newer
            // release stops the older one too.
            case .ready, .current, .blocked: pipeline.discard(old)
            }
        }
        switch found {
        case .current, .unchanged: phase = .current
        case .ready(let release, let path): phase = .ready(release, path)
        case .blocked(let version, let code): phase = .blocked(version, code)
        }
        settled()
    }

    /// After a check. A click during the check installs only what it showed.
    private func settled() {
        let click = queued
        queued = nil
        if let click, click == ready { installNow() } else { installWhenIdle() }
    }

    // MARK: Install

    /// Called whenever something changed that may allow the restart.
    func installWhenIdle() {
        guard automatic, case .ready = phase, isIdle() else {
            waiting?.invalidate()
            waiting = nil
            return
        }
        if waiting != nil { return }
        waiting = Timer.scheduledTimer(withTimeInterval: quiet, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.waiting = nil
                self.install(manual: false)
            }
        }
    }

    /// The button in the panel.
    func installNow() { install(manual: true) }

    /// Rechecked right before the swap. Turning automatic updates off stops an
    /// installation that started by itself.
    private func allowed(_ manual: Bool) -> Bool { manual ? isFree() : automatic && isIdle() }

    private func install(manual: Bool) {
        guard case .ready(let release, let path) = phase, allowed(manual) else { return }
        if searching {
            // The check may refuse this version, so its result comes first.
            if manual { queued = release.version }
            return
        }
        phase = .installing(release.version)
        let pipeline = self.pipeline, staged = actions.identity(path)
        Task.detached {
            // The client may have changed since the download.
            let failure: String?
            do {
                try pipeline.verify(path, release)
                failure = nil
            } catch {
                failure = UpdateError.code(error)
            }
            await MainActor.run { self.replace(release, path, staged: staged, failure: failure, manual: manual) }
        }
    }

    private func replace(_ release: Release, _ path: String, staged: BundleIdentity?,
                         failure: String?, manual: Bool) {
        // Verification and the client check ran off the main thread. Their
        // result belongs to that copy, including when verification failed.
        if let current = actions.identity(path), current != staged {
            return phase = .blocked(release.version, "changed")
        }
        if failure == "signature" {
            // macOS cleans old temporary files. Download the update again, but
            // not after automatic updates were turned off.
            pipeline.discard(path)
            phase = .idle
            if manual || automatic { check(asked: false) }
            return
        }
        if let failure { return refuse(release, path, failure) }
        // A send may have started during the check. Nothing can start after this
        // point, because the swap follows on the main thread.
        guard allowed(manual) else {
            phase = .ready(release, path)
            return installWhenIdle()
        }
        guard let original, let new = staged else { return refuse(release, path, "unpack") }
        // Someone may have put another copy in place since this one started. It stays.
        let installed: Bool
        do { installed = try exchange(path, original, for: new) } catch {
            if holds(path, new) { pipeline.discard(path) }
            return phase = .blocked(release.version, UpdateError.code(error))
        }
        guard installed else {
            if holds(path, new) { pipeline.discard(path) }
            return phase = .blocked(release.version, "changed")
        }
        onRestart(true)
        actions.launch { [self] started in
            if started {
                // Only the previous version is removed, never a copy put in its place.
                if holds(path, original) { pipeline.discard(path) }
                actions.quit()
                return
            }
            rejected.insert(release.version)
            onRestart(false)
            // Put the previous version back. It is still running. A copy that
            // someone put on either side stays where it is. If the swap fails,
            // `path` has the only copy of the previous version.
            do {
                guard try exchange(path, new, for: original) else {
                    return phase = .blocked(release.version, "changed")
                }
            } catch {
                return phase = .blocked(release.version, "launch")
            }
            if holds(path, new) { pipeline.discard(path) }
            phase = .blocked(release.version, "launch")
        }
    }

    /// Exchanges the bundle at `path` with the installed one, but only while the
    /// installed path holds `outgoing` and `path` holds `incoming`. Afterwards
    /// both sides are checked. A copy that arrived at the installed path just
    /// before the swap gets its place back. If another copy is found at
    /// the installed path after the swap, leave it there and stop.
    /// - Returns: Whether `incoming` is installed now and `outgoing` is at `path`.
    private func exchange(_ path: String, _ outgoing: BundleIdentity, for incoming: BundleIdentity,
                          tries: Int = 3) throws -> Bool {
        guard holds(actions.installed, outgoing), holds(path, incoming) else { return false }
        guard try actions.swap(path, incoming) else { return false }
        let installed = actions.identity(actions.installed), moved = actions.identity(path)
        if installed == incoming && moved == outgoing { return true }
        guard tries > 1 else { return false }
        if installed == incoming, let moved {
            _ = try? exchange(path, incoming, for: moved, tries: tries - 1)
        }
        return false
    }

    private func holds(_ path: String, _ bundle: BundleIdentity?) -> Bool {
        bundle != nil && actions.identity(path) == bundle
    }

    private func refuse(_ release: Release, _ path: String, _ code: String) {
        pipeline.discard(path)
        phase = .blocked(release.version, code)
    }

    // MARK: Panel

    /// The version that waits for a click or for the panel to close.
    var ready: AppVersion? {
        if case .ready(let release, _) = phase { return release.version }
        return nil
    }

    var notice: Notice? {
        guard let notice = currentNotice, notice != dismissed else { return nil }
        return notice
    }

    private var currentNotice: Notice? {
        let loud = asked || needed
        switch phase {
        case .idle:
            return needed ? Notice(key: "update.needed", version: nil, action: .check, dismissible: false) : nil
        case .checking:
            return loud ? Notice(key: "update.checking", version: nil, dismissible: false) : nil
        case .current:
            if needed { return Notice(key: "update.none", version: nil, action: .check) }
            return asked ? Notice(key: "update.current", version: version) : nil
        case .ready(let release, _):
            if queued == release.version { return Notice(key: "update.checking", version: nil, dismissible: false) }
            return Notice(key: automatic ? "update.readySoon" : "update.ready", version: release.version, action: .install)
        case .installing(let version):
            return Notice(key: "update.installing", version: version, dismissible: false)
        case .blocked(let version, let code):
            if !loud && Updater.silent.contains(code) { return nil }
            guard let version else {
                return Notice(key: "update.error." + (code == "incomplete" ? code : "network"), version: nil,
                              warning: true, action: .check)
            }
            // Quitting starts the copy that is in place now.
            if code == "changed" { return Notice(key: "update.error.changed", version: version) }
            // Until the client or macOS changes, a manual download does not help.
            let waits = ["client_old", "client_new", "system"].contains(code)
            let page = Release(version: version, size: 0).page
            return Notice(key: "update.error." + (Updater.texts[code] ?? code), version: version,
                          warning: !waits && code != "location" && code != "self_built",
                          action: waits || code == "network" ? .check : .download(page))
        }
    }

    /// The panel closed. A result that needs nothing is not shown again.
    func panelClosed() {
        if !searching { asked = false }
    }

    func dismiss() {
        dismissed = currentNotice
        asked = false
    }
}
