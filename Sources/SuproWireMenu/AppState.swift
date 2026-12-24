import AppKit
import Combine
import Foundation
import SuproWireKit

/// Where keyboard focus should go next.
enum FocusTarget: Equatable {
    case search, editor, fromPicker, copy
}

/// The panel and menu bar state. A port of `BarWidget.qml` together with the
/// state of `Questions.qml`, `Directory.qml` and `Composer.qml`. Every result
/// from a background job carries a session or epoch number, so a stale
/// result is never applied.
@MainActor
final class AppState: ObservableObject {
    let wire: Wire
    let strings: Strings
    let captures: CaptureStore

    // MARK: Panel
    @Published var opened = false
    @Published var composing = false
    @Published var snipping = false
    @Published var pairing = ""
    @Published private(set) var locked = false
    /// The next version of the app is starting. The panel stays closed.
    var restarting = false
    @Published var focus: (target: FocusTarget, serial: Int) = (.search, 0)

    var overview: Bool { !composing && pairing.isEmpty }
    var loading: Bool { statusRunning && opened && overview }
    var observing: Bool { opened && overview && !locked && !outdated }

    // MARK: Directory
    private var session = 0
    @Published private(set) var loaded = false
    @Published private(set) var unavailable = false
    @Published private(set) var hiddenNamespaces = ""
    @Published private(set) var problem = ""
    /// The client is older than this app supports. Only its version is read.
    @Published private(set) var outdated = false
    @Published private(set) var book = Model.directory([])
    @Published private(set) var remembered: [String: String] = [:]
    @Published private(set) var statusRunning = false

    // MARK: Activity
    @Published private(set) var activityByPin: [String: ActivityReport] = [:]
    @Published private(set) var remoteUntil: [String: Double] = [:]
    @Published private(set) var activityClock: Double = 0
    private var activitySession = 0
    private var activityRunning = false
    private var forgetLocal: Timer?

    // MARK: Directory view
    @Published var query = "" { didSet { if query != oldValue { relist() } } }
    @Published private(set) var folded: [String: Bool] = [:]
    private var edits: [String: Bool] = [:]
    private var pendingFolds: [String: Bool] = [:]
    private var savingFolds = false
    @Published private(set) var listing: [ListingItem] = []
    @Published var currentIndex: Int?
    @Published var scrollSerial = 0

    // MARK: Attention
    @Published private(set) var attentionCount = 0
    @Published private(set) var questions: [Question] = []
    @Published private(set) var attentionUnavailable = false
    @Published private(set) var openFailed = false
    @Published private(set) var manualId = ""
    @Published private(set) var openRunning = false
    private var attentionEpoch = 0
    private var listRunning = false

    // MARK: Draft
    @Published var sender = ""
    @Published var recipient = ""
    @Published var message = ""
    @Published private(set) var token = ""
    @Published var errorCode = ""
    @Published private(set) var sendRunning = false
    @Published private(set) var grabRunning = false
    private var serial = 0
    private var requestKey = ""
    private var previous = ""

    // MARK: Receipt
    @Published var receipt = ""
    @Published private(set) var lastTarget = ""
    @Published private(set) var lastId = ""
    private var lastFrom = ""
    private var checks = 0
    /// Keep the receipt of a recent send. The next version does not know it.
    private var sentAt = Date.distantPast
    @Published private(set) var deliveryRunning = false

    /// Hides and shows the panel around a region capture.
    var onSnip: ((Bool) -> Void)?
    var onClose: (() -> Void)?

    private var timers: [String: Timer] = [:]
    private var intervals: [String: TimeInterval] = [:]
    private var lastObserving = false
    private var lastShowing = false
    private var cancellables: Set<AnyCancellable> = []

    init(wire: Wire, strings: Strings) {
        self.wire = wire
        self.strings = strings
        self.captures = wire.captures
        objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        relist()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.period > 0 { self.refreshDirectory() }
            self.sync()
        }
    }

    // MARK: Derived values

    var agents: [AgentRow] { book.agents }
    var choices: [String] { book.choices }
    var sources: [String] { book.entries[recipient]?.sources ?? [] }
    var senderRef: String { sources.contains(sender) ? Model.senderKey(Model.find(agents, sender)) : "" }
    var ratio: String { formatRatio(book.online, book.total) }
    var localRatio: String { formatRatio(book.localOnline, book.localTotal) }
    var period: Int { Settings.refreshSeconds }
    var attentionPeriod: Int { Settings.attentionSeconds }
    var busy: Bool { sendRunning || grabRunning || snipping }
    /// A restart would lose nothing that the user has not seen or saved.
    var idle: Bool {
        free && !opened && !locked && !receiptWarning && !openRunning && !savingFolds && pendingFolds.isEmpty
            && (receipt.isEmpty || abs(sentAt.timeIntervalSinceNow) > 3600)
    }
    /// No draft is open and nothing is being sent.
    var free: Bool { !composing && !busy && !restarting }
    var recipientRow: AgentRow? { book.entries[recipient]?.row }
    var receiptError: Bool { receipt.hasPrefix("error.") }
    var receiptWarning: Bool { receiptError || receipt == "uncertain" }
    var showingAttention: Bool { observing }
    var attentionTitle: String { strings.t("pending", strings.number(attentionCount)) }
    var hasAttentionContent: Bool { !questions.isEmpty || attentionUnavailable || openFailed }
    var warning: Bool { !locked && (!problem.isEmpty || unavailable || receiptWarning || attentionUnavailable) }
    var waitingKey: String { Model.waitingKey(recipientRow) }

    var canSend: Bool {
        composing && opened && !locked && !busy && !senderRef.isEmpty && choices.contains(recipient)
            && (!PyTrim.isBlank(message) || !token.isEmpty) && message.utf16.count <= 16000
    }

    var labels: [String: String] {
        ["local": strings.t("agent.local"), "other": strings.t("group.other"),
         "team": strings.t("group.team")]
    }

    func formatRatio(_ online: Int, _ total: Int) -> String {
        strings.number(online) + "/" + strings.number(total)
    }

    func workspaceCount(_ ns: String, _ online: Int, _ total: Int) -> String {
        let ownOnly = book.groups.first { $0.ns == ns }?.needsSharedChat == true
        return strings.t(ownOnly ? "count.own" : "count.online", formatRatio(online, total))
    }

    var tooltip: String {
        if outdated { return "SuproWire\n" + strings.t("error.update_required") }
        let ready = loaded && problem.isEmpty
        var text = strings.t("tooltip", ready ? ratio : "—", ready ? localRatio : "—")
        if attentionCount > 0 { text += "\n" + attentionTitle }
        if attentionUnavailable { text += "\n" + strings.t("error.questions") }
        return text
    }

    // MARK: Panel actions

    func open() {
        if locked || opened || restarting { return }
        opened = true
        if !composing {
            resetDirectory()
            refresh()
        }
        requestFocus(composing ? (sender.isEmpty ? .fromPicker : .editor) : .search)
    }

    func close() {
        opened = false
        pairing = ""
        if !sendRunning { clearDraft() }
        resetDirectory()
        onClose?()
    }

    func toggle() { opened ? close() : open() }

    /// The keyboard shortcut and right click land in the same recipient search.
    func compose() {
        open()
        if opened && overview { focusSearch() }
    }

    func begin(_ target: String) {
        if busy || !opened || !choices.contains(target) { return }
        recipient = target
        let ns = Model.namespaceOf(target)
        sender = Model.suggest(agents, sources, remembered[ns], Settings.defaultSender)
        errorCode = ""
        composing = true
        requestFocus(sender.isEmpty ? .fromPicker : .editor)
    }

    func chooseSender(_ address: String) {
        if busy || !sources.contains(address) { return }
        sender = address
        errorCode = ""
        requestFocus(.editor)
    }

    func showPairing(_ ns: String) {
        if busy || !overview || !Address.isName(ns) { return }
        pairing = ns
        requestFocus(.copy)
    }

    func clearDraft() {
        composing = false
        recipient = ""
        sender = ""
        clearEditor()
    }

    func back() {
        if busy { return }
        if overview { close(); return }
        if !pairing.isEmpty { pairing = "" } else { clearDraft() }
        focusSearch()
        refresh()
    }

    func refresh() {
        // The user may have just updated the client.
        if outdated { wire.client.forgetVersion() }
        refreshAttention()
        refreshDirectory()
    }

    func requestFocus(_ target: FocusTarget) {
        focus = (target, focus.serial + 1)
    }

    // MARK: Directory

    func refreshDirectory() {
        if locked || !overview || statusRunning { return }
        statusRunning = true
        let started = session
        let wire = self.wire
        Task.detached {
            let result = Outcome { try wire.directory() }
            await MainActor.run { self.applyDirectory(result, session: started) }
        }
    }

    private func applyDirectory(_ result: Outcome<DirectoryResult>, session started: Int) {
        statusRunning = false
        // Share a lookup across open/close, but never across a lock or a successful send.
        if !overview || locked { return }
        if started != session {
            if opened || period > 0 { DispatchQueue.main.async { self.refreshDirectory() } }
            return
        }
        let data = result.value
        if case .failure(let code) = result { problem = code } else { problem = "" }
        setOutdated(problem == "update_required")
        unavailable = (data?.unavailable ?? 0) > 0 || (data?.partial ?? false)
        hiddenNamespaces = Model.hiddenNames(data?.ambiguous)
        if let folded = data?.folded { restoreFolds(folded) }
        activityClock = Date().timeIntervalSince1970 * 1000
        remoteUntil = Model.deadlines(data?.validForMs, now: activityClock)
        book = Model.readDirectory(data)
        remembered = data?.remembered ?? [:]
        loaded = true
        relist()
    }

    private func setOutdated(_ value: Bool) {
        if value == outdated { return }
        outdated = value
        // A request from before the change is stale. It is sent again.
        clearAttention()
        if !value { refreshAttention() }
    }

    func refreshActivity() {
        if !observing || activityRunning { return }
        activityRunning = true
        let started = activitySession
        let wire = self.wire
        Task.detached {
            let result = Outcome { try wire.activity() }
            await MainActor.run { self.applyActivity(result, session: started) }
        }
    }

    private func applyActivity(_ result: Outcome<[String: ActivityReport]>, session started: Int) {
        activityRunning = false
        if !observing { return }
        if started != activitySession {
            DispatchQueue.main.async { self.refreshActivity() }
            return
        }
        activityByPin = result.value ?? [:]
        forgetLocal?.invalidate()
        forgetLocal = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.activityByPin = [:] }
        }
    }

    func resetDirectory() {
        query = ""
        currentIndex = nil
        scrollSerial += 1
        if locked {
            folded = [:]
            edits = [:]
        }
    }

    func focusSearch() { requestFocus(.search) }

    func relist() {
        listing = Model.listing(book.groups, query, folded, labels)
        currentIndex = nil
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { highlightMatch() }
    }

    func fold(_ item: ListingItem) {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        let key: String, collapsed: Bool
        switch item {
        case .namespace(let ns, _, _, let c): key = ns; collapsed = c
        case .section(_, _, let foldKey, _, let c): key = foldKey; collapsed = c
        default: return
        }
        edits[key] = !collapsed
        pendingFolds[key] = !collapsed
        folded.merge(edits) { $1 }
        let index = currentIndex
        relist()
        currentIndex = index
        flushFolds()
        focusSearch()
    }

    private func flushFolds() {
        if savingFolds || pendingFolds.isEmpty { return }
        let changes = pendingFolds.map { ($0.key, $0.value) }
        pendingFolds = [:]
        savingFolds = true
        let preferences = wire.preferences
        Task.detached {
            try? preferences.saveFolds(changes)
            await MainActor.run {
                self.savingFolds = false
                self.flushFolds()
            }
        }
    }

    /// A directory refresh can start before a click and finish after its save.
    /// Keep the new setting until it is reflected in a later snapshot.
    private func restoreFolds(_ saved: [String: Bool]) {
        for (key, value) in edits where saved[key] == value { edits[key] = nil }
        folded = saved.merging(edits) { $1 }
    }

    func move(_ direction: Int) {
        let n = listing.count
        if n == 0 { return }
        var i = currentIndex ?? -1
        if i < 0 && direction < 0 { i = 0 }
        for _ in 0..<n {
            i = (i + direction + n) % n
            if listing[i].selectable {
                currentIndex = i
                return
            }
        }
    }

    func pick() {
        if currentIndex.map({ !listing.indices.contains($0) || !listing[$0].selectable }) ?? true { highlightMatch() }
        guard let index = currentIndex, listing.indices.contains(index), listing[index].selectable else { return }
        activate(listing[index])
    }

    func activate(_ item: ListingItem) {
        switch item {
        case .connect(let ns): showPairing(ns)
        case .person(let entry): begin(entry.agent)
        case .namespace, .section: fold(item)
        }
    }

    private func highlightMatch() {
        // A setup link in an earlier workspace must not take Return away from a recipient.
        currentIndex = listing.firstIndex { $0.selectable && $0.agent != nil }
            ?? listing.firstIndex { $0.selectable }
    }

    // MARK: Questions

    func refreshAttention() {
        if locked || listRunning { return }
        listRunning = true
        let epoch = attentionEpoch
        let details = showingAttention
        let wire = self.wire
        Task.detached {
            let result = Outcome { try wire.attention(details: details) }
            await MainActor.run { self.applyAttention(result, epoch: epoch) }
        }
    }

    private func applyAttention(_ result: Outcome<AttentionResult>, epoch: Int) {
        listRunning = false
        if locked { return }
        if epoch != attentionEpoch {
            // A count-only request may still be in flight when the user opens the panel.
            if showingAttention || attentionPeriod > 0 { DispatchQueue.main.async { self.refreshAttention() } }
            return
        }
        if case .failure("update_required") = result {
            // The directory shows the update notice.
            if !outdated {
                setOutdated(true)
                refreshDirectory()
            }
            return
        }
        if outdated {
            // The client was updated since the last directory.
            refreshDirectory()
            return
        }
        guard case .success(let data) = result else {
            attentionUnavailable = true
            return
        }
        attentionUnavailable = false
        attentionCount = data.count
        if showingAttention && data.questions != questions {
            questions = data.questions
            if !questions.contains(where: { $0.id == manualId }) { manualId = "" }
        }
    }

    func openChat(_ id: String) {
        if !showingAttention || openRunning || !questions.contains(where: { $0.id == id }) { return }
        openFailed = false
        manualId = ""
        openRunning = true
        let epoch = attentionEpoch
        let wire = self.wire
        Task.detached {
            let result = Outcome { try wire.openQuestion(id) }
            await MainActor.run {
                self.openRunning = false
                if !self.showingAttention || epoch != self.attentionEpoch { return }
                if case .success(true) = result {
                    self.close()
                    return
                }
                self.openFailed = result.value == nil
                if case .success(false) = result { self.manualId = id }
                self.refreshAttention()
            }
        }
    }

    private func clearAttention() {
        attentionEpoch += 1
        attentionCount = 0
        attentionUnavailable = false
        questions = []
        manualId = ""
        openFailed = false
    }

    // MARK: Draft

    private func clearEditor() {
        serial += 1
        message = ""
        dropImage()
        previous = ""
        requestKey = ""
        errorCode = ""
    }

    func dropImage() {
        if !token.isEmpty { discard(token) }
        token = ""
    }

    func discard(_ token: String) {
        guard Address.token(token) else { return }
        let captures = self.captures
        DispatchQueue.global(qos: .utility).async { captures.discard(token) }
    }

    /// One idempotency key per logical send. Retrying an unchanged draft reuses it.
    private func keyFor(_ sender: String, _ recipient: String, _ text: String) -> String {
        let payload = JSON.strings([sender, recipient, text, token]).compact()
        if previous != payload {
            previous = payload
            requestKey = Model.requestId()
        }
        return requestKey
    }

    func send() {
        if !canSend { return }
        let text = PyTrim.isBlank(message) ? "" : message
        let reference = senderRef
        let target = recipient
        let key = keyFor(reference, target, text)
        let image = token.isEmpty ? nil : token
        errorCode = ""
        sendRunning = true
        let wire = self.wire
        Task.detached {
            let result = Outcome {
                try wire.send(reference, to: target, key: key, body: Array(text.utf8), screenshot: image)
            }
            await MainActor.run { self.applySend(result, from: reference, to: target) }
        }
    }

    private func applySend(_ result: Outcome<String>, from reference: String, to target: String) {
        sendRunning = false
        switch result {
        case .success(let id):
            lastTarget = target
            lastFrom = reference
            lastId = id
            receipt = "saved"
            sentAt = Date()
            checks = 0
            clearDraft()
            if !locked {
                // A lookup started before this send may still have the previous sender.
                if statusRunning { session += 1 }
                remembered[Model.namespaceOf(target)] = reference
            }
            if opened {
                resetDirectory()
                focusSearch()
            }
        case .failure(let code):
            errorCode = code
            if !opened {
                lastId = ""
                lastTarget = target
                receipt = Model.failedReceipt(code)
                clearDraft()
            }
        }
    }

    func capture(_ kind: String) {
        if busy || !composing || !opened { return }
        errorCode = ""
        let expected = serial
        if kind == "region" {
            snipping = true
            onSnip?(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                if self.opened && self.snipping {
                    self.grab(kind, serial: expected)
                } else {
                    self.snipping = false
                    self.onSnip?(false)
                }
            }
        } else {
            grab(kind, serial: expected)
        }
    }

    private func grab(_ kind: String, serial expected: Int) {
        grabRunning = true
        let captures = self.captures
        let done: @Sendable (Result<Capture.Output, CaptureError>) -> Void = { result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.applyGrab(kind, result, serial: expected) }
            }
        }
        switch kind {
        case "clipboard": done(Capture.clipboard())
        case "selection": Capture.selection(done)
        default: Capture.region(captures, done)
        }
    }

    private func applyGrab(_ kind: String, _ result: Result<Capture.Output, CaptureError>, serial expected: Int) {
        grabRunning = false
        if snipping {
            snipping = false
            onSnip?(false)
        }
        if !opened || !composing || expected != serial || locked {
            if case .success(.image(let token)) = result { discard(token) }
            return
        }
        switch result {
        case .failure(let error):
            errorCode = error.code == "cancelled" ? "" : error.code
        case .success(.image(let new)):
            guard Address.token(new) else { errorCode = "invalid_capture"; return }
            dropImage()
            token = new
        case .success(.text(let text)):
            let separator = message.isEmpty ? "" : "\n\n"
            if text.utf16.count + message.utf16.count + separator.utf16.count <= 16000 {
                message += separator + text
            } else {
                errorCode = "too_large"
            }
        }
        requestFocus(.editor)
    }

    // MARK: Receipt

    func checkDelivery() {
        if lastId.isEmpty || deliveryRunning || locked { return }
        deliveryRunning = true
        let args = Model.deliveryArgs(lastFrom, lastId, lastTarget)
        let wire = self.wire
        Task.detached {
            let result = try? wire.delivery(args.ref, message: args.mid, remote: args.remote)
            await MainActor.run {
                self.deliveryRunning = false
                let stages = ["saved", "delivered", "read", "replied"]
                if let stage = result, args.mid == self.lastId,
                   (stages.firstIndex(of: stage) ?? -1) > (stages.firstIndex(of: self.receipt) ?? -1) {
                    self.receipt = stage
                }
            }
        }
    }

    func dismissReceipt() {
        receipt = ""
        lastId = ""
    }

    // MARK: Lock

    func setLocked(_ value: Bool) {
        if value == locked { return }
        locked = value
        if value {
            session += 1
            close()
            clearAttention()
            book = Model.directory([])
            remoteUntil = [:]
            remembered = [:]
            loaded = false
            problem = ""
            outdated = false
            unavailable = false
            hiddenNamespaces = ""
            folded = [:]
            edits = [:]
            relist()
        } else if period > 0 {
            DispatchQueue.main.async { self.refreshDirectory() }
        }
        sync()
    }

    // MARK: Timers

    /// Apply the plugin's timer bindings after every state change.
    func sync() {
        if observing != lastObserving {
            lastObserving = observing
            activitySession += 1
            activityClock = Date().timeIntervalSince1970 * 1000
            activityByPin = [:]
            if observing { DispatchQueue.main.async { self.refreshActivity() } }
        }
        if showingAttention != lastShowing {
            lastShowing = showingAttention
            attentionEpoch += 1
            if showingAttention {
                refreshAttention()
            } else {
                questions = []
                manualId = ""
                openFailed = false
            }
        }
        // Local reads use one CLI call for all chats. They never change the list or selection.
        schedule("activity", observing && period > 0, 5) { $0.refreshActivity() }
        schedule("clock", observing && !remoteUntil.isEmpty, 1) {
            $0.activityClock = Date().timeIntervalSince1970 * 1000
        }
        let fast = observing && !remoteUntil.isEmpty
        schedule("directory", period > 0 && !locked && overview, TimeInterval(fast ? 15 : max(15, period))) {
            $0.refreshDirectory()
        }
        schedule("attention", !locked && attentionPeriod > 0, TimeInterval(max(5, attentionPeriod)), now: true) {
            $0.refreshAttention()
        }
        schedule("receipt", opened && !composing && !outdated && !deliveryRunning && !lastId.isEmpty
                    && receipt != "replied" && checks < 15, 4) {
            $0.checks += 1
            $0.checkDelivery()
        }
    }

    private func schedule(_ name: String, _ running: Bool, _ interval: TimeInterval, now: Bool = false,
                          _ action: @escaping @MainActor (AppState) -> Void) {
        if !running {
            timers.removeValue(forKey: name)?.invalidate()
            return
        }
        if timers[name] != nil && intervals[name] == interval { return }
        timers[name]?.invalidate()
        intervals[name] = interval
        timers[name] = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self)
            }
        }
        if now { action(self) }
    }
}

/// Python's `str.strip()` emptiness, which the plugin uses through JS `trim()`.
enum PyTrim {
    static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { s in
            switch s.value {
            case 0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f,
                 0x3000, 0xfeff:
                return true
            default:
                return false
            }
        }
    }
}

/// A CLI result with its stable error code. Errors from the CLI are codes, never text.
enum Outcome<Value: Sendable>: Sendable {
    case success(Value)
    case failure(String)

    init(_ body: () throws -> Value) {
        do { self = .success(try body()) } catch { self = .failure(WireError.code(error)) }
    }

    var value: Value? {
        if case .success(let value) = self { return value }
        return nil
    }
}
