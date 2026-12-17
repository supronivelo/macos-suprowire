import Foundation
import XCTest
@testable import SuproWireKit

/// A port of the plugin's `tests/model.mjs`. Checks that only inspected QML
/// sources have equivalents in `AppStateTests` or are covered by the app.
final class ModelTests: XCTestCase {
    func row(_ agent: String = "alice/shop/code", local: Bool = false, state: String? = nil, route: String? = nil,
             activity: String? = nil, reason: String? = nil, team: Bool = false, remote: Bool = false) -> AgentRow {
        AgentRow(agent: agent, state: state, route: route, local: local, team: team, remote: remote,
                 activity: activity, activityReason: reason)
    }

    func local(_ agent: String) -> AgentRow {
        AgentRow(agent: agent, state: "online", route: "queue_ready", local: true, sender: true,
                 pin: String(repeating: "a", count: 64))
    }

    func ref(_ row: AgentRow) -> String { Model.senderKey(row) }

    func addresses(_ rows: [ListingItem]) -> [String] { rows.compactMap(\.agent) }

    func routes(_ map: [String: [String]]) -> [String: [String?]] { map.mapValues { $0.map(Optional.some) } }

    lazy var code = local("alice/shop/code")
    lazy var qa = local("alice/shop/qa")
    let peer = "bob/shop/api"

    func testOnlineIncludesVerifiedUnverifiedAndRepliesOnlyConnections() {
        for route in ["queue_ready", "desktop_ready"] {
            let r = row(local: true, state: "online", route: route)
            XCTAssertEqual(Model.status(r), "online")
            XCTAssertEqual(Model.statusDetail(r), "ready")
            XCTAssertEqual(Model.status(row(state: "paused", route: route)), "paused")
        }
        for route in ["monitor_unverified", "queue_unverified", "unverified"] {
            let r = row(local: true, state: "online", route: route)
            XCTAssertEqual(Model.status(r), "online")
            XCTAssertEqual(Model.statusDetail(r), "unverified")
        }
        let blocked = row(local: true, state: "online", route: "desktop_blocked")
        XCTAssertEqual(Model.status(blocked), "online")
        XCTAssertEqual(Model.statusDetail(blocked), "desktop_blocked")
        var idle = blocked
        idle.activity = "idle"
        XCTAssertEqual(Model.statusDetail(idle), "")
        XCTAssertEqual(Model.statusDetail(row(state: "online")), "")
        XCTAssertEqual(Model.status(row(state: "replies_only")), "online")
        XCTAssertEqual(Model.statusDetail(row(state: "replies_only")), "replies_only")
        XCTAssertTrue(Model.connected(row(state: "replies_only")))
    }

    func testSimplifiedLabelsRetainDiagnosticDetailsAndNeverEchoUntrustedState() {
        for state in ["off", "disabled", "registered", "missing_codex", "codex_unavailable", "offline"] {
            XCTAssertEqual(Model.status(row(state: state)), "offline")
            XCTAssertEqual(Model.statusDetail(row(state: state)), state == "offline" ? "" : state)
        }
        for state in ["connecting", "reconnecting", "waiting"] {
            XCTAssertEqual(Model.status(row(state: state)), "connecting")
            XCTAssertEqual(Model.statusDetail(row(state: state)), state == "connecting" ? "" : state)
        }
        XCTAssertEqual(Model.status(row(state: "uncertain")), "unknown")
        XCTAssertEqual(Model.statusDetail(row(state: "uncertain")), "uncertain")
        for state in [nil, "<img src=x>", "constructor", "__proto__"] {
            XCTAssertEqual(Model.status(row(state: state)), "unknown")
            XCTAssertEqual(Model.statusDetail(row(state: state)), "")
        }
    }

    func testActivityAndReasonsAreSeparateFromTransportAndReadiness() {
        let catalogs = Strings.languages.map(Strings.catalog)
        for (signal, reason) in [("working", ""), ("idle", ""), ("waiting", "input"), ("waiting", "approval"),
                                 ("problem", "thread_unavailable"), ("problem", "model_error"),
                                 ("problem", "host_unavailable"), ("unknown", "not_loaded")] {
            let r = row(local: true, state: "online", route: "queue_ready", activity: signal, reason: reason)
            XCTAssertEqual(Model.activity(r), signal)
            XCTAssertEqual(Model.activityReason(r), reason)
            XCTAssertEqual(Model.status(r), "online")
            XCTAssertEqual(Model.statusDetail(r), ["thread_unavailable", "host_unavailable"].contains(reason) ? "" : "ready")
            for labels in catalogs {
                XCTAssertNotNil(labels["activity." + signal])
                if !reason.isEmpty { XCTAssertNotNil(labels["reason." + reason]) }
            }
        }
        for state in ["paused", "registered", "off", "offline", "connecting", "waiting", "missing_codex", "unknown"] {
            let r = row(local: true, state: state, activity: "problem", reason: "thread_unavailable")
            XCTAssertEqual(Model.activity(r), "")
            XCTAssertEqual(Model.activityReason(r), "")
            XCTAssertEqual(Model.status(r), Model.status(row(state: state)))
        }
    }

    func testSleepingStaysOnlineExpiresAndGivesWayToIdleWithoutReconnecting() {
        let base = AgentRow(agent: "alice/shop/code", state: "online", route: "queue_ready", local: true, pin: "p")
        let asleep = Model.withActivity(base, ["p": ActivityReport(activity: "sleeping", activityReason: "not_loaded")])
        XCTAssertEqual(Model.status(asleep), "online")
        XCTAssertEqual(Model.activityKey(asleep), "activity.sleeping")
        XCTAssertEqual(Model.activityReason(asleep), "")
        XCTAssertEqual(Model.activity(Model.withActivity(asleep, ["p": ActivityReport(activity: "idle", activityReason: "")])), "idle")
        for (lang, word) in [("en", "Sleeping"), ("cs", "Spí")] {
            let labels = Strings.catalog(lang)
            XCTAssertEqual(labels[Model.activityKey(asleep)], word)
            XCTAssertTrue(labels["activity.sleepingHint"]!.contains("Codex"))
        }
        for (team, remote) in [(true, false), (false, true)] {
            var r = asleep
            r.local = false; r.team = team; r.remote = remote
            var offline = r
            offline.state = "offline"
            XCTAssertEqual(Model.activity(offline), "")
            XCTAssertEqual(Model.activity(Model.withActivity(r, [:], [r.agent: 50], 49)), "sleeping")
            XCTAssertEqual(Model.activity(Model.withActivity(r, [:], [r.agent: 50], 50)), "unknown")
        }
    }

    func testUnknownActivityNeverImpliesAFreeAgentOrAFailedChat() {
        for signal in [nil, "unknown", "constructor", "<img src=x>"] {
            let sample = row(local: true, state: "online", route: "desktop_blocked", activity: signal, reason: "model_error")
            XCTAssertEqual(Model.activity(sample), "unknown")
            XCTAssertEqual(Model.activityReason(sample), "")
            XCTAssertEqual(Model.statusDetail(sample), "desktop_blocked")
        }
        for (activity, reason) in [("problem", "approval"), ("working", "model_error"), ("waiting", "thread_unavailable"),
                                   ("idle", "input"), ("problem", "__proto__"), ("waiting", nil)] as [(String, String?)] {
            XCTAssertEqual(Model.activityReason(row(local: true, state: "online", activity: activity, reason: reason)), "")
        }
        XCTAssertEqual(Model.activityReason(row(local: true, state: "online", activity: "unknown", reason: "host_unavailable")),
                       "signal_unavailable")
        XCTAssertEqual(Model.activity(row(state: "online", team: true)), "unknown")
        XCTAssertEqual(Model.activity(row(state: "online", remote: true)), "unknown")
    }

    func testLiveReportsFollowALocalPairingPin() {
        let base = AgentRow(agent: "alice/shop/code", state: "online", local: true, sender: true, pin: "12345678",
                            activity: "problem", activityReason: "model_error")
        let update = ActivityReport(activity: "working", activityReason: "")
        for reports in [nil, [:], ["other": update]] as [[String: ActivityReport]?] {
            XCTAssertEqual(Model.withActivity(base, reports), base)
        }
        var notLocal = base; notLocal.local = false
        var noPin = base; noPin.pin = ""
        var otherPin = base; otherPin.pin = "constructor"
        for invalid in [notLocal, noPin, otherPin] {
            XCTAssertEqual(Model.withActivity(invalid, ["12345678": update]), invalid)
        }
        let next = Model.withActivity(base, ["12345678": update])
        XCTAssertEqual(Model.activity(next), "working")
        XCTAssertNil(next.activityReason)
        XCTAssertEqual(Model.senderKey(next), Model.senderKey(base))
        XCTAssertEqual(Model.status(next), "online")
        XCTAssertEqual(Model.activity(base), "problem")
        let busy = Model.withActivity(base, ["12345678": ActivityReport(activity: "waiting", activityReason: "approval")])
        XCTAssertEqual(Model.activityReason(busy), "approval")
    }

    func testOrdinaryContactsCannotAddressThemselvesOrCrossNamespaces() {
        let sender = "alice/shop/code"
        let review = "alice/shop/review"
        let contacts = Model.allowed([sender, peer, review, "alice/test/qa", "alice/qa", "<img src=x>", "bob", nil], sender)
        XCTAssertEqual(contacts, [peer, review])
        XCTAssertFalse(Model.address("alice/default/code"))
        XCTAssertEqual(Model.namespaceOf("alice/qa"), "default")
        XCTAssertEqual(Model.senderKey(AgentRow(agent: sender, sender: true, pin: "x")), "")
        XCTAssertNotNil(Model.requestId().range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$",
                                                options: .regularExpression))
    }

    func testSharedActivityDecoratesExistingOnlineContactsAndNeverOverridesALocalPairing() {
        var source = code
        source.activity = "working"
        let mac = AgentRow(agent: "alice/shop/mac", state: "online")
        let lab = "alice/lab/code"
        let absent = "unknown/shop/device"
        let r = [ref(source): [mac.agent, peer]]
        let presence = [mac.agent: "online", peer: "online", lab: "online", absent: "online"]
        let remote = [ref(source): [lab]]
        let activities = [source.agent: "problem", mac.agent: "working", peer: "idle", lab: "waiting", absent: "idle"]
        let book = Model.directory([source, mac], routes(r), presence, routes(remote), activities)
        XCTAssertEqual(book.entries[source.agent]!.row, source)
        XCTAssertEqual(Model.activity(source), "working")
        XCTAssertEqual(Model.activity(book.entries[mac.agent]!.row), "working")
        XCTAssertEqual(Model.activity(book.entries[peer]!.row), "idle")
        XCTAssertEqual(Model.activity(book.entries[lab]!.row), "waiting")
        XCTAssertNil(book.entries[lab]!.row.activityReason)
        XCTAssertNil(book.entries[absent])
        XCTAssertNil(mac.activity)
        XCTAssertEqual([book.online, book.total, book.localOnline], [4, 4, 1])
        let old = Model.directory([source, mac], routes(r), presence, routes(remote))
        XCTAssertEqual(book.choices, old.choices)
        XCTAssertEqual(Model.activity(old.entries[mac.agent]!.row), "unknown")
    }

    func testRemoteWaitingIsNeutralAndActivityDetailsStayLocal() {
        let sample = row(state: "online", activity: "waiting", reason: "approval")
        var localSample = sample
        localSample.local = true
        let localKey = Model.activityKey(localSample)
        for (team, remote) in [(false, false), (false, true), (true, false)] {
            var r = sample
            r.team = team; r.remote = remote
            let remoteKey = Model.activityKey(r)
            XCTAssertEqual(Model.activityReason(r), "")
            var problem = r
            problem.activity = "problem"; problem.activityReason = "model_error"
            XCTAssertEqual(Model.activityReason(problem), "")
            for (lang, word) in [("en", "Waiting"), ("cs", "Čeká")] {
                let labels = Strings.catalog(lang)
                XCTAssertEqual(labels[remoteKey], word)
                XCTAssertNotEqual(labels[remoteKey], labels[localKey])
            }
        }
    }

    func testMissingStaleOrInvalidSharedActivityFallsBackToTransportOnly() {
        func lookup(_ state: String?, _ activities: [String: String]?) -> AgentRow {
            Model.directory([code], routes([ref(code): [peer]]), state.map { [peer: $0] } ?? [:], nil, activities)
                .entries[peer]!.row
        }
        for state in ["offline", "unknown", nil] {
            XCTAssertEqual(Model.activity(lookup(state, [peer: "working"])), "")
        }
        for report in [nil, [:], [peer: "unknown"], [peer: "constructor"]] as [[String: String]?] {
            XCTAssertEqual(Model.activity(lookup("online", report)), "unknown")
        }
        let prior = AgentRow(agent: peer, state: "online", activity: "problem", activityReason: "model_error")
        let cleared = Model.directory([prior]).entries[peer]!.row
        XCTAssertEqual(Model.activity(cleared), "unknown")
        XCTAssertNil(cleared.activityReason)
        XCTAssertEqual(prior.activity, "problem")
    }

    func testThePanelAndTooltipShareTheDirectory() {
        let contacts = ["alice/shop/mac", "alice/shop/home", "alice/shop/test", "alice/shop/build"]
        func data(_ agents: [AgentRow], _ presence: [String: String]) -> DirectoryResult {
            let status = agents.map {
                StatusRow(agent: $0.agent, client: "codex", state: $0.state ?? "unknown", route: $0.route ?? "unverified",
                          local: $0.local, sender: $0.sender, pin: $0.pin ?? "")
            }
            return DirectoryResult(agents: status, unavailable: 0, ambiguous: [],
                                   routes: [ref(code): [qa.agent] + contacts, ref(qa): [code.agent] + contacts],
                                   presence: presence, remembered: [:], partial: false)
        }
        func counts(_ book: Book) -> [Int] { [book.online, book.total, book.localOnline, book.localTotal] }
        var presence = Dictionary(uniqueKeysWithValues: contacts.map { ($0, "online") })
        let first = Model.readDirectory(data([code, qa], presence))
        XCTAssertEqual(counts(first), [6, 6, 2, 2])
        XCTAssertEqual([first.groups[0].online, first.groups[0].total], [6, 6])
        presence[contacts[0]] = "offline"
        XCTAssertEqual(counts(Model.readDirectory(data([code, qa], presence))), [5, 6, 2, 2])
        var paused = qa
        paused.state = "paused"
        XCTAssertEqual(counts(Model.readDirectory(data([code, paused], presence))), [4, 6, 1, 2])
        XCTAssertEqual(counts(Model.readDirectory(nil)), [0, 0, 0, 0])
    }

    func testALocalReceiverNeedNotBeASenderAndAListedAddressNeedNotBeLocal() {
        var reply = qa
        reply.sender = false; reply.state = "replies_only"; reply.creationType = "automatic"
        let elsewhere = AgentRow(agent: "alice/shop/mac", state: "online")
        let target = "alice/lab/home"
        var bad = qa
        bad.agent = "<img>"
        let book = Model.directory([code, reply, elsewhere, code, bad], routes([ref(code): [elsewhere.agent, peer]]),
                                   [target: "offline", peer: "unknown"], routes([ref(code): [target]]))
        XCTAssertEqual([book.online, book.total, book.localOnline, book.localTotal], [3, 4, 2, 2])
        XCTAssertEqual(book.entries[target]!.sources, [code.agent])
        XCTAssertEqual(book.groups.map { "\($0.ns) \($0.online) \($0.total)" }, ["shop 3 3", "lab 0 1"])
    }

    func testIconsDistinguishThisComputerOtherAddressesOfTheSameOwnerAndTeammates() {
        let elsewhere = "alice/shop/mac"
        let remote = "alice/lab/home"
        let other = "alice2/shop/mac"
        var offlineQA = qa
        offlineQA.sender = false; offlineQA.state = "offline"
        let agents = [code, offlineQA, AgentRow(agent: "alice/shop/listed")]
        let book = Model.directory(agents, routes([ref(code): [elsewhere, other, qa.agent]]), [:], routes([ref(code): [remote]]))
        func kind(_ address: String) -> String { Model.agentKind(book.entries[address]!) }
        XCTAssertEqual(kind(code.agent), "local")
        XCTAssertEqual(kind(qa.agent), "local")
        XCTAssertEqual(kind(elsewhere), "other")
        XCTAssertEqual(kind(remote), "other")
        XCTAssertEqual(kind("alice/shop/listed"), "other")
        XCTAssertEqual(kind(other), "team")
        let bobLocal = local(peer)
        let multi = Model.directory([bobLocal, code], routes([ref(bobLocal): [elsewhere], ref(code): [elsewhere]]))
        XCTAssertEqual(Model.agentKind(multi.entries[elsewhere]!), "other")
    }

    func testEachNamespaceGroupsAddressesByRoleWithAutomaticOriginsCountedOnce() {
        let mac = "alice/shop/mac"
        var reply = local("alice/shop/return")
        reply.creationType = "automatic"; reply.state = "replies_only"; reply.sender = false
        let book = Model.directory([reply, code, qa], routes([ref(code): [peer, mac, qa.agent, reply.agent]]),
                                   [peer: "online", mac: "offline"])
        let rows = Model.listing(book.groups, "", [:])
        let shape: [String] = rows.dropFirst().map {
            switch $0 {
            case .section(let section, let ns, let foldKey, let total, let collapsed):
                return "\(ns) \(section) \(foldKey) \(total) \(collapsed)"
            case .person(let entry): return entry.agent
            default: return "?"
            }
        }
        XCTAssertEqual(shape, ["shop local local/shop 2 false", code.agent, qa.agent,
                               "shop other other/shop 1 false", mac, "shop team team/shop 1 false", peer,
                               "shop automatic automatic/shop 1 true"])
        if case .namespace(_, let online, let total, _) = rows[0] { XCTAssertEqual([online, total], [4, 5]) } else { XCTFail() }
        XCTAssertEqual(Model.agentKind(book.entries[reply.agent]!), "local")
        let folded = ["local/shop": true, "other/shop": true, "automatic/shop": false]
        XCTAssertEqual(addresses(Model.listing(book.groups, "", folded)), [peer, reply.agent])
        XCTAssertEqual(addresses(Model.listing(book.groups, "", folded.merging(["team/shop": true]) { $1 })), [reply.agent])
    }

    func testSectionFoldsAreScopedToANamespaceAndSearchRevealsOfflineTeammates() {
        let dev = local("alice/constructor/code")
        let api = "bob/constructor/api"
        let web = "bob/constructor/web"
        let book = Model.directory([code, dev], routes([ref(code): [peer], ref(dev): [api, web]]),
                                   [peer: "online", api: "offline", web: "online"])
        let normal = Model.listing(book.groups, "", [:])
        let keys: [String] = normal.compactMap { if case .section(_, _, let key, _, _) = $0 { return key }; return nil }
        XCTAssertEqual(keys, ["local/shop", "team/shop", "local/constructor", "team/constructor"])
        let folded = ["team/constructor": true, "local/shop": true]
        XCTAssertEqual(addresses(Model.listing(book.groups, "", folded)), [peer, dev.agent])
        let hidden = folded.merging(["shop": true, "team/shop": true]) { $1 }
        let matches = Model.listing(book.groups, " BOB/api ", hidden)
        XCTAssertEqual(addresses(matches), [peer, api])
        let headers: [String] = matches.compactMap {
            switch $0 {
            case .namespace(let ns, let online, let total, let collapsed):
                XCTAssertFalse(collapsed)
                return "\(ns) \(online) \(total)"
            case .section(_, _, let key, let total, let collapsed):
                XCTAssertFalse(collapsed)
                return "\(key) \(total)"
            default: return nil
            }
        }
        XCTAssertEqual(headers, ["shop 2 2", "team/shop 1", "constructor 2 3", "team/constructor 1"])
        XCTAssertEqual(addresses(Model.listing(book.groups, "", hidden)), [dev.agent])
        XCTAssertEqual(addresses(Model.listing(book.groups, "", folded.merging(["constructor": true]) { $1 })), [peer])
    }

    func testLocalizedSectionNamesRevealAllMatchingAgentsIncludingAutomaticSenders() {
        let mac = "alice/shop/mac"
        var reply = qa
        reply.creationType = "automatic"
        let book = Model.directory([code, reply], routes([ref(code): [peer, mac]]))
        let labels = ["local": "Na tomto počítači", "other": "Moje další zařízení", "team": "Tým",
                      "automatic": "Automatičtí odesílatelé"]
        func search(_ q: String) -> [String] { addresses(Model.listing(book.groups, q, ["shop": true], labels)) }
        XCTAssertEqual(search("POČÍTAČ"), [code.agent])
        XCTAssertEqual(search("další"), [mac])
        XCTAssertEqual(search("tým"), [peer])
        XCTAssertEqual(search("odesílatelé"), [reply.agent])
        XCTAssertEqual(search("bob/api"), [peer])
    }

    func testTooltipTemplatesHaveBothCounts() {
        for lang in Strings.languages {
            let tooltip = Strings.catalog(lang)["tooltip"]!
            XCTAssertTrue(tooltip.contains("%1") && tooltip.contains("%2"))
            XCTAssertTrue(tooltip.contains("⌥"))
        }
    }

    func testACloudContactAppearsBesideCollapsedAutomaticAddressesAndNeedsNoPairing() {
        let target = "alice/lab/code"
        let reply = AgentRow(agent: "alice/lab/code-1234567890", state: "replies_only", creationType: "automatic")
        let agents = [code, qa, reply]
        let remote = routes([ref(code): [target, target, reply.agent], ref(qa): [target]])
        let book = Model.directory(agents, [:], [target: "online"], remote)
        XCTAssertEqual(book.choices, [target])
        XCTAssertTrue(book.entries[target]!.row.remote)
        XCTAssertFalse(book.entries[target]!.row.team)
        XCTAssertEqual(book.entries[target]!.row.state, "online")
        XCTAssertEqual(book.entries[target]!.sources, [code.agent, qa.agent])
        XCTAssertEqual(Model.suggest(agents, book.entries[target]!.sources, ref(qa), ""), qa.agent)
        let rows = Model.listing(book.groups, "", [:]).filter {
            switch $0 {
            case .namespace(let ns, _, _, _), .section(_, let ns, _, _, _), .connect(let ns): return ns == "lab"
            case .person(let entry): return entry.ns == "lab"
            }
        }
        XCTAssertEqual(rows.count, 4)
        if case .namespace(_, let online, let total, _) = rows[0] { XCTAssertEqual([online, total], [2, 2]) } else { XCTFail() }
        if case .section(let section, _, _, _, _) = rows[1] { XCTAssertEqual(section, "other") } else { XCTFail() }
        XCTAssertEqual(rows[2].agent, target)
        if case .section(let section, _, _, _, let collapsed) = rows[3] {
            XCTAssertEqual(section, "automatic"); XCTAssertTrue(collapsed)
        } else { XCTFail() }
        XCTAssertEqual(addresses(Model.listing(book.groups, target, ["lab": true])), [target, reply.agent])
        let offline = Model.directory([code], [:], [target: "offline"], routes([ref(code): [target]]))
        XCTAssertEqual(Model.listing(offline.groups, "", [:]).last?.agent, target)
        XCTAssertNil(Model.directory(agents, [:], [target: "online"]).entries[target])
    }

    func testOnlyExplicitRemoteContactsForTheSameOwnerAndExactSourcePinCanCrossWorkspaces() {
        let target = "alice/lab/code"
        var automatic = local("alice/tools/return")
        automatic.creationType = "automatic"
        var unpaired = local("alice/test/api")
        unpaired.local = false
        var otherPin = code
        otherPin.pin = String(repeating: "b", count: 64)
        let list: [String?] = [qa.agent, code.agent, "alice2/lab/code", "bob/code", "alice/default/code",
                               "alice/lab/<img>", nil, "alice/code"] + Array(repeating: nil, count: 512) + ["alice/ignored"]
        let remote: [String: [String?]] = [ref(code): list, ref(otherPin): [target], ref(automatic): [target],
                                           Model.senderKey(unpaired): [target]]
        let book = Model.directory([code, qa, automatic, unpaired], routes([ref(code): [target]]), [:], remote)
        XCTAssertEqual(book.choices, ["alice/code"])
        XCTAssertNil(book.entries[target])
        XCTAssertEqual(book.entries["alice/code"]!.sources, [code.agent])
    }

    func testAnOrdinaryVerifiedRouteTakesPriorityOverAPermittedRemoteSenderInAnyOrder() {
        let target = "alice/lab/code"
        let direct = local("alice/lab/qa")
        for agents in [[code, direct], [direct, code]] {
            let book = Model.directory(agents, routes([ref(direct): [target]]), [:], routes([ref(code): [target]]))
            XCTAssertEqual(book.entries[target]!.sources, [direct.agent])
            XCTAssertEqual(Model.suggest(agents, book.entries[target]!.sources, ref(code), ""), direct.agent)
            XCTAssertEqual(book.choices, [target])
        }
    }

    func testDeliveryUsesTheFullTargetOnlyForAnotherWorkspaceAndTheSameOwner() {
        let mid = Model.requestId()
        for target in [qa.agent, peer, "bob/lab/code", nil] {
            XCTAssertNil(Model.deliveryArgs(ref(code), mid, target).remote)
        }
        for target in ["alice/lab/code", "alice/code"] {
            XCTAssertEqual(Model.deliveryArgs(ref(code), mid, target).remote, target)
        }
    }

    func testContactsCountOncePerAddressWithLocalStatusPreferredAndNoNewRoutesFromPresence() {
        let other = local("alice/test/code")
        var stalePin = other
        stalePin.pin = String(repeating: "b", count: 64)
        let book = Model.directory([code, qa, other], routes([
            ref(code): [peer, peer, code.agent, qa.agent, other.agent],
            ref(qa): [peer, code.agent],
            ref(stalePin): ["bob/test/api"],
        ]), [peer: "online", qa.agent: "offline", "bob/test/api": "online", "bob/shop/secret": "online"])
        XCTAssertEqual(book.entries[peer]!.sources, [code.agent, qa.agent])
        XCTAssertEqual(book.entries[qa.agent]!.sources, [code.agent])
        XCTAssertEqual(Model.status(book.entries[peer]!.row), "online")
        XCTAssertEqual(Model.statusDetail(book.entries[peer]!.row), "")
        XCTAssertEqual(book.entries[qa.agent]!.row, qa)
        XCTAssertEqual(addresses(Model.listing(book.groups, "bob/api", [:])), [peer])
        XCTAssertNil(book.entries["bob/test/api"])
        XCTAssertNil(book.entries["bob/shop/secret"])
        XCTAssertEqual(book.choices, [code.agent, qa.agent, peer])
        XCTAssertEqual([book.groups[0].online, book.groups[0].total], [3, 3])
        XCTAssertEqual([book.online, book.total], [4, 4])
        XCTAssertEqual(book.groups[0].people.count, 3)
    }

    func testOfflineAndUnknownContactsStaySelectableAndARefreshClearsOldPresence() {
        for (presence, expected) in [([peer: "online"], "online"), ([peer: "offline"], "offline"), (nil, "unknown"),
                                     ([:], "unknown"), ([peer: "replies_only"], "unknown"),
                                     ([peer: "<img src=x>"], "unknown")] as [([String: String]?, String)] {
            let book = Model.directory([code], routes([ref(code): [peer]]), presence)
            let contact = book.entries[peer]!.row
            XCTAssertEqual(Model.status(contact), expected)
            XCTAssertEqual(Model.statusDetail(contact), expected == "unknown" ? "unavailable" : "")
            XCTAssertEqual(book.choices, [peer])
            let counts = [expected == "online" ? 2 : 1, expected == "unknown" ? 1 : 2]
            XCTAssertEqual([book.online, book.total], counts)
            XCTAssertEqual([book.groups[0].online, book.groups[0].total], counts)
            XCTAssertEqual(book.groups[0].senders, 1)
        }
    }

    func testUnknownTeamStatusDoesNotReduceTheConnectedRatioOnOlderServers() {
        let r = routes([ref(code): [qa.agent, peer, "bob/shop/ios", "bob/shop/web"]])
        let book = Model.directory([code, qa], r)
        XCTAssertEqual(book.groups[0].people.count, 5)
        XCTAssertEqual([book.online, book.total], [2, 2])
        if case .namespace(_, let online, let total, _) = Model.listing(book.groups, "", [:])[0] {
            XCTAssertEqual([online, total], [2, 2])
        }
        let mixed = Model.directory([code, qa], r, [peer: "online", "bob/shop/ios": "offline"])
        XCTAssertEqual([mixed.online, mixed.total], [3, 4])
    }

    func testLastValidPairingThenPreferredReadySenderTiesRequireAChoice() {
        let list = [code, qa]
        let both = [code.agent, qa.agent]
        XCTAssertEqual(Model.suggest(list, both, ref(qa), code.agent), qa.agent)
        XCTAssertEqual(Model.suggest(list, both, "stale", code.agent), code.agent)
        XCTAssertEqual(Model.suggest(list, both, "stale", ""), "")
        XCTAssertEqual(Model.suggest(list, [qa.agent], ref(code), code.agent), qa.agent)
        XCTAssertEqual(Model.suggest(list, [], ref(code), code.agent), "")
        var waiting = code
        waiting.state = "waiting"
        XCTAssertEqual(Model.suggest([waiting, qa], both, "", code.agent), qa.agent)
        var unverified = code
        unverified.route = "unverified"
        XCTAssertEqual(Model.suggest([unverified, qa], both, "", code.agent), qa.agent)
    }

    func testSearchRevealsCollapsedGroupsAndSetupIsOfferedOnlyWithoutASender() {
        var market = code
        market.project = "Marketplace"
        let agents = [AgentRow(agent: "alice/cloud/test", state: "online"), AgentRow(agent: "alice/other", state: "offline"),
                      market, AgentRow(agent: "alice/constructor/qa", state: "online")]
        let book = Model.directory(agents, [:])
        let rows = Model.listing(book.groups, "", ["shop": true])
        if case .namespace(let ns, _, _, _) = rows[0] { XCTAssertEqual(ns, "shop") } else { XCTFail() }
        XCTAssertFalse(rows.contains { $0.agent == code.agent })
        let defaultCollapsed = rows.contains {
            if case .namespace("default", _, _, true) = $0 { return true }
            return false
        }
        XCTAssertTrue(defaultCollapsed)
        let connects: [String] = rows.compactMap { if case .connect(let ns) = $0 { return ns }; return nil }
        XCTAssertEqual(connects, ["cloud", "constructor"])
        XCTAssertEqual(addresses(Model.listing(book.groups, " MARKET ", ["shop": true])), [code.agent])
        XCTAssertEqual(addresses(Model.listing(book.groups, "default", [:])), ["alice/other"])
        XCTAssertTrue(Model.listing(book.groups, "missing", [:]).isEmpty)
    }

    func testTheDirectoryShowsTheFullAddressEvenWithASingleOwnerAndRepeatedNames() {
        let rows = Model.listing(Model.directory([local("alice/shop/code"), local("alice/lab/code")], [:]).groups, "code", [:])
        XCTAssertEqual(addresses(rows), ["alice/shop/code", "alice/lab/code"])
    }

    func testOnlyAutomaticOriginsFoldByDefaultIndependentlyPerNamespaceAndSearchRevealsThem() {
        let hidden = AgentRow(agent: "alice/shop/renamed", state: "online", creationType: "automatic")
        let other = AgentRow(agent: "alice/renamed", state: "replies_only", creationType: "automatic")
        let named = AgentRow(agent: "alice/shop/codex-0123456789", state: "replies_only", creationType: "generated")
        var manual = code
        manual.creationType = "manual"
        let book = Model.directory([hidden, named, manual, other], routes([ref(code): [hidden.agent]]))
        let rows = Model.listing(book.groups, "", [:])
        XCTAssertEqual(addresses(rows), [code.agent, named.agent])
        if case .namespace(_, let online, let total, _) = rows[0] { XCTAssertEqual([online, total], [3, 3]) }
        let header = rows.first {
            if case .section("automatic", _, _, _, _) = $0 { return true }
            return false
        }
        guard case .section(_, _, let foldKey, let total, _) = header! else { return XCTFail() }
        XCTAssertEqual(total, 1)
        let unfolded = [foldKey: false]
        let open = Model.listing(book.groups, "", unfolded)
        let entry = open.compactMap { if case .person(let e) = $0, e.agent == hidden.agent { return e }; return nil }.first!
        XCTAssertEqual(entry.sources, [code.agent])
        XCTAssertFalse(open.contains { $0.agent == other.agent })
        XCTAssertFalse(Model.listing(book.groups, "", unfolded.merging(["shop": true]) { $1 }).contains { $0.agent != nil })
        XCTAssertEqual(Model.listing(book.groups, "renamed", ["shop": true]).filter { $0.agent != nil }.count, 2)
        XCTAssertFalse(Model.listing(book.groups, "", ["shop": true]).contains { $0.agent != nil })
    }

    func testThePanelListsABoundedSetOfValidHiddenNamespaces() {
        XCTAssertEqual(Model.hiddenNames(nil), "")
        XCTAssertEqual(Model.hiddenNames([]), "")
        XCTAssertEqual(Model.hiddenNames(["shop", "studio"]), "shop, studio")
        XCTAssertEqual(Model.hiddenNames(["<img src=x>", "https://one.test", "default"]), "default")
        XCTAssertEqual(Model.hiddenNames(["a", "b", "c", "d"]), "a, b, c, …")
    }

    func testUntrustedTextIsPlain() {
        XCTAssertEqual(Model.clean("<img src=x>\u{202e}"), "img src=x")
        XCTAssertEqual(Model.clean(String(repeating: "x", count: 150)).count, 100)
        XCTAssertEqual(Model.clean(nil), "")
        XCTAssertEqual(Model.clean(String(repeating: "😀", count: 60)).utf16.count, 100)
    }

    func testARefusalWhileThePanelIsClosedKeepsItsLocalizedReason() {
        let labels = Strings.catalog("en")
        for code in ["sender_unavailable", "quota", "read_only", "permission", "recipient", "rejected", "check_failed",
                     "receiver_upgrade", "version_check", "version_required"] {
            let key = Model.failedReceipt(code)
            XCTAssertEqual(key, "error." + code)
            XCTAssertNotNil(labels[key])
        }
        for code in ["uncertain", "failed", "timeout", "<img>", "saved", nil] {
            XCTAssertEqual(Model.failedReceipt(code), "uncertain")
        }
    }

    func testRemoteActivityExpiresWhileTheDirectoryRemainsOpen() {
        let r = AgentRow(agent: "bob/shop/api", state: "online", team: true, activity: "working")
        let until = Model.deadlines([r.agent: 3000, "invalid": 50, "bob/shop/qa": 46000], now: 1000)
        XCTAssertEqual(Array(until.keys), [r.agent])
        XCTAssertEqual(Model.withActivity(r, [:], until, 3999).activity, "working")
        for now in [4000.0, 90000, -50000] {
            let result = Model.withActivity(r, [:], until, now)
            XCTAssertEqual(result.activity, "unknown")
            XCTAssertEqual(result.state, "online")
        }
        XCTAssertEqual(Model.withActivity(r, [:], [:], 2000).activity, "unknown")
    }
}
