import Foundation
import XCTest
@testable import SuproWireKit

let ME = "alice/shop/code"
let PEER = "bob/shop/api"
let TARGET = "alice/studio/code"
nonisolated(unsafe) let IDENTITY: [String: Any] = ["agent": ME, "namespace": "shop", "agent_id": 11, "namespace_id": 22,
                               "contacts": [["agent": PEER]]]
nonisolated(unsafe) let REMOTE: [String: Any] = IDENTITY.merging(["contacts": [["agent": TARGET, "state": "online"]],
                                              "truncated": false]) { $1 }

func with(_ base: [String: Any], _ changes: [String: Any]) -> [String: Any] {
    base.merging(changes) { $1 }
}

/// A Python string literal for a JSON payload.
func py(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        .replacingOccurrences(of: "\n", with: "\\n") + "'"
}

/// Private temporary bindings and a simulated CLI. Never runs the installed client.
final class WireTests: XCTestCase {
    var temp: TempDir!
    var root: String { temp.real }
    var environment: Environment!
    var wire: Wire!
    var db: TestDatabase!
    var profile: String!
    var ref: String!

    override func setUpWithError() throws {
        temp = TempDir()
        environment = Environment(
            variables: ["HOME": root, "PATH": root, "SUPROWIRE_STATE_DIR": root, "XDG_STATE_HOME": root],
            preferencesDirectory: root + "/preferences", temporaryDirectory: root)
        wire = Wire(environment: environment)
        profile = temp.touch("private")
        db = TestDatabase(environment.database)
        db.exec("""
            PRAGMA user_version=6;
            CREATE TABLE bindings(agent, host, namespace, agent_id, namespace_id,
                                  profile, generation, session, state, origin);
            CREATE TABLE accounts(namespace, origin);
            CREATE TABLE work_senders(generation);
            """)
        db.run("INSERT INTO bindings VALUES (?,?,?,?,?,?,?,?,?,?)",
               [ME, "codex", "shop", 11, 22, profile, uuid4(), uuid4(), "waiting", "https://one.test"])
        ref = ME + "@" + (try wire.sender(ME)).pin
    }

    override func tearDown() {
        db = nil
        temp = nil
    }

    func fake(_ script: String) throws {
        guard let python else { throw XCTSkip("python3 is required for the simulated CLI") }
        let path = root + "/suprowire"
        try "#!\(python)\nimport sys\n\(script)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
    }

    func respond(_ payloads: [[String: Any]]) {
        let queue = Responses(payloads.map(dumps))
        let calls = Calls()
        wire.client.clientHook = { args, body, timeout in
            calls.add(args, timeout, body)
            return json(queue.next())
        }
    }

    func always(_ payload: [String: Any]) -> Calls {
        let text = dumps(payload)
        let calls = Calls()
        wire.client.clientHook = { args, body, timeout in
            calls.add(args, timeout, body)
            return json(text)
        }
        return calls
    }

    func mainBinding(_ agent: String = ME) throws -> Binding { try wire.sender(agent) }

    // MARK: Attention

    func testAttentionOnlyReadsLocalQuestionsAndClosesToACount() throws {
        let first: [String: Any] = ["id": uuid4(), "agent": ME, "client": "codex", "project": "demo",
                                    "question": "Can we ship if latency < 5 ms?", "created_at": 1797429470000]
        let second: [String: Any] = ["id": uuid4(), "agent": "alice/review", "client": "claude", "project": "docs",
                                     "question": "Show <b>literal</b>?", "created_at": 1797429470001]
        let rows = [with(second, ["project": "/private/repos/docs", "question": " Show \n<b>literal</b>?\u{202e}",
                                  "link": "https://private.test", "session": "private-id", "command": "sh"]), first]
        try fake("""
            if sys.argv[1:] == ["--version"]:
                print("suprowire 2.1.0")
            else:
                assert sys.argv[1:] == ["attention", "list"]
                print(\(py(dumps(["questions": rows]))))
            """)
        // A local read works even if the directory database is unreadable.
        db.exec("PRAGMA user_version=9")
        XCTAssertEqual(try wire.attention(details: false), AttentionResult(count: 2, questions: []))
        let listed = try wire.attention(details: true)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed.questions.map(\.id), [first["id"] as! String, second["id"] as! String])
        XCTAssertEqual(listed.questions[1].project, "docs")
        XCTAssertEqual(listed.questions[1].question, "Show <b>literal</b>?")
        XCTAssertEqual(listed.questions[0].question, "Can we ship if latency < 5 ms?")
    }

    func testAttentionWithoutSupportedCLIIsQuietOnlyOnKnownOlderVersions() throws {
        for version in ["1.7.0", "2.0.1"] {
            try fake("assert sys.argv[1:] == ['--version']; print('suprowire \(version)')")
            XCTAssertEqual(try wire.attention(details: true), AttentionResult(count: 0, questions: []))
        }
        for version in ["2.1.0", "2.2.0", "unexpected"] {
            try fake("assert sys.argv[1:] == ['--version']; print('suprowire \(version)')")
            XCTAssertEqual(code { try wire.attention(details: false) }, "failed")
        }
    }

    func testAttentionDetectsUpgradeAndUsesOneProcessPerSuccessfulPoll() throws {
        let question: [String: Any] = ["id": uuid4(), "agent": ME, "client": "codex", "project": "demo",
                                       "question": "Continue?", "created_at": 1797429470000]
        let active = Data(dumps(["questions": [question]]).utf8)
        let results = Responses<Result<Data, WireError>>([
            .failure(WireError("failed")), .success(Data("suprowire 2.0.1".utf8)), .success(active), .success(active),
        ])
        let calls = Calls()
        wire.client.outputHook = { args, _, timeout in
            calls.add(args, timeout)
            return try results.next().get()
        }
        XCTAssertEqual(try wire.attention(details: false), AttentionResult(count: 0, questions: []))
        XCTAssertEqual(try wire.attention(details: false), AttentionResult(count: 1, questions: []))
        XCTAssertEqual(try wire.attention(details: true).questions.map(\.question), ["Continue?"])
        XCTAssertEqual(calls.all, [["attention", "list"], ["--version"], ["attention", "list"], ["attention", "list"]])
    }

    func testAttentionTimeoutDoesNotTriggerAVersionCheck() {
        let calls = Calls()
        wire.client.outputHook = { args, _, timeout in
            calls.add(args, timeout)
            throw WireError("timeout")
        }
        XCTAssertEqual(code { try wire.attention(details: false) }, "timeout")
        XCTAssertEqual(calls.all, [["attention", "list"]])
        XCTAssertEqual(calls.lastTimeout, 3)
    }

    func testAttentionRejectsMalformedOrAmbiguousQueue() {
        let row: [String: Any] = ["id": uuid4(), "agent": ME, "client": "codex", "project": "demo",
                                  "question": "Continue?", "created_at": 1797429470000]
        let cases: [Any] = [NSNull(), "bad", [NSNull()], [row, row], [with(row, ["id": "--help"])],
                            [with(row, ["agent": "alice/shop;rm"])], [with(row, ["client": "cmd"])],
                            [with(row, ["created_at": true])], [with(row, ["created_at": -1])],
                            [with(row, ["project": [String: Any]()])], [with(row, ["question": "\0\u{202e}"])]]
        for rows in cases {
            let text = dumps(["questions": rows])
            wire.client.outputHook = { args, _, _ in
                Data((args == ["--version"] ? "suprowire 2.1.0" : text).utf8)
            }
            XCTAssertNotEqual(code { try wire.attention(details: true) }, "ok", text)
        }
    }

    func testAttentionOpenForwardsOnlyACanonicalIdAndFiltersTheResult() throws {
        let qid = uuid4()
        for opened in [true, false] {
            let answer = dumps(["opened": opened, "project": "/private", "url": "https://private.test"])
            try fake("assert sys.argv[1:] == ['attention', 'open', '\(qid)']; print(\(py(answer)))")
            XCTAssertEqual(try wire.openQuestion(qid), opened)
        }
        try fake("print('{\"opened\":\"true\",\"error\":\"private text\"}')")
        XCTAssertEqual(code { try wire.openQuestion(qid) }, "failed")
        let calls = always([:])
        for bad in ["--help", qid + ";cmd", qid.uppercased(), "/tmp"] {
            XCTAssertEqual(code { try wire.openQuestion(bad) }, "invalid")
        }
        XCTAssertEqual(calls.count, 0)
    }

    // MARK: Errors and activity

    func testMissingAndNoUntrustedErrors() throws {
        XCTAssertEqual(code { try wire.status() }, "missing")
        for script in ["sys.exit('<b>private detail</b>')", "print('<img src=x>')", "print('x' * 1100000)",
                       "print('{\"bindings\":[{\"agent\":\"<img src=x>\"}]}')"] {
            try fake(script)
            XCTAssertEqual(code { try wire.status() }, "failed")
        }
    }

    func testActivityIsScopedToTheCurrentGenerationAndPin() throws {
        let main = try mainBinding()
        let row: [String: Any] = ["agent": ME, "client": "codex", "generation": main.generation,
                                  "activity": "waiting", "activity_reason": "approval", "session": "private"]
        try fake("assert sys.argv[1:] == ['activity']; print(\(py(dumps(["bindings": [row]]))))")
        XCTAssertEqual(try wire.activity(), [main.pin: ActivityReport(activity: "waiting", activityReason: "approval")])
        db.run("UPDATE bindings SET generation=?", [uuid4()])
        XCTAssertEqual(try wire.activity(), [:])
    }

    func testSleepingRequiresAnExplicitReport() throws {
        let main = try mainBinding()
        for state in ["unknown", "sleeping"] {
            _ = always(["bindings": [["agent": ME, "client": "codex", "generation": main.generation,
                                      "activity": state, "activity_reason": "not_loaded"]]])
            XCTAssertEqual(try wire.activity()[main.pin]?.activity, state)
        }
        let peer: [String: Any] = ["agent": PEER, "state": "online", "activity": "sleeping", "activity_ttl": 45]
        XCTAssertEqual(Wire.shared(json(dumps(peer))), Shared(state: "sleeping", ttl: 45))
        for change: [String: Any] in [["state": "offline"], ["activity_ttl": 0], ["activity_ttl": 46],
                                      ["activity": "unknown", "activity_reason": "not_loaded"], ["activity_ttl": 4.5],
                                      ["activity_ttl": true]] {
            XCTAssertNil(Wire.shared(json(dumps(with(peer, change)))))
        }
    }

    func testActivityIsOptionalAndUnknownValuesAreFiltered() throws {
        let main = try mainBinding()
        _ = always(["bindings": [["agent": ME, "client": "codex", "generation": main.generation,
                                  "activity": "untrusted", "activity_reason": "untrusted"]]])
        XCTAssertEqual(try wire.activity()[main.pin], ActivityReport(activity: "unknown", activityReason: "unknown"))
        wire.client.clientHook = nil
        try fake("import json; assert sys.argv[1:] == ['status']; print(json.dumps(dict(bindings=[])))")
        XCTAssertEqual(code { try wire.activity() }, "failed")
        XCTAssertEqual(code { try wire.directory() }, "ok")
    }

    func testOnlyARejectedActivitySubcommandDisablesLocalPolling() throws {
        try fake("assert sys.argv[1:] == ['activity']; sys.exit(2)")
        XCTAssertEqual(code { try wire.activity() }, "activity_unsupported")
        try fake("sys.exit(1)")
        XCTAssertEqual(code { try wire.activity() }, "failed")
        try fake("sys.exit(2)")
        XCTAssertEqual(code { try wire.status() }, "failed")
        try fake("assert sys.argv[1:] == ['activity']; print('{\"bindings\":[]}')")
        XCTAssertEqual(try wire.activity(), [:])
    }

    // MARK: Directory

    func patchDesktop(_ supported: Bool?) {
        wire.desktopSupportedHook = { _ in supported }
        wire.binaryHook = {}
    }

    func testDuplicateContactsPreserveRoutesAndOmitConflictingObservations() throws {
        let local: [String: Any] = ["agent": ME, "client": "codex", "project": "demo", "current": false, "state": "online"]
        let peer: [String: Any] = ["agent": PEER, "state": "online", "activity": "working", "activity_ttl": 30]
        let remote = with(peer, ["agent": TARGET])
        let other = with(peer, ["agent": "bob/shop/qa"])
        respond([["bindings": [local]],
                 with(IDENTITY, ["contacts": [peer, with(peer, ["activity": "idle"]), peer, other, other]]),
                 with(REMOTE, ["contacts": [remote, with(remote, ["state": "offline"]), remote]])])
        patchDesktop(true)
        let data = try wire.directory()
        XCTAssertFalse(data.partial)
        XCTAssertEqual(data.routes, [ref: [PEER, "bob/shop/qa"]])
        XCTAssertEqual(data.remote, [ref: [TARGET]])
        XCTAssertEqual(data.presence, [PEER: "online", "bob/shop/qa": "online"])
        XCTAssertEqual(data.activities, ["bob/shop/qa": "working"])
        XCTAssertEqual(Set(data.validForMs!.keys), ["bob/shop/qa"])
    }

    func testDirectoryChecksPresenceScopeLifetimeAndExcludesPrivateDetails() throws {
        let remote: [String: Any] = ["agent": "alice/shop/mac", "state": "online", "client": "codex",
                                     "activity": "working", "activity_ttl": 33, "activity_reason": "private"]
        let local = with(remote, ["agent": ME, "project": "demo", "current": false])
        let peer: [String: Any] = ["agent": PEER, "state": "online", "activity": "idle", "activity_ttl": 30,
                                   "activity_reason": "private"]
        let fields: [[String: Any]] = [["activity_ttl": true], ["activity_ttl": 0], ["activity_ttl": 46],
                                       ["state": "offline"], ["activity": "private"]]
        let hidden = fields.enumerated().map { with(with(peer, ["agent": "bob/shop/a\($0.offset)"]), $0.element) }
        respond([["bindings": [local, remote]], with(IDENTITY, ["contacts": [peer] + hidden]),
                 with(REMOTE, ["contacts": [["agent": TARGET, "state": "online", "activity": "waiting",
                                             "activity_ttl": 20]]])])
        patchDesktop(true)
        let data = try wire.directory()
        XCTAssertEqual(data.activities, ["alice/shop/mac": "working", PEER: "idle", TARGET: "waiting"])
        XCTAssertFalse(String(describing: data).contains("private"))
        XCTAssertTrue((1...20000).contains(data.validForMs![TARGET]!))
        XCTAssertEqual(Set(data.activities!.keys), Set(data.validForMs!.keys))
        XCTAssertEqual(data.remote, [ref: [TARGET]])
    }

    func testStatusFiltering() throws {
        let local: [String: Any] = ["agent": ME, "state": "online", "route": "queue_ready", "current": false,
                                    "client": "codex", "project": "<img src=x>\u{202e}", "thread": "secret thread link"]
        let remote: [String: Any] = ["agent": "alice/shop/review", "client": "claude", "state": "offline"]
        try fake("print(\(py(dumps(["bindings": [local, remote], "unavailable_accounts": 1]))))")
        let result = try wire.status()
        XCTAssertEqual(result.unavailable, 1)
        let here = result.agents[0], there = result.agents[1]
        XCTAssertTrue(here.sender)
        XCTAssertEqual(here.project, "img src=x")
        XCTAssertEqual(here.pin, String(ref.split(separator: "@")[1]))
        XCTAssertFalse(there.local || there.sender)
        XCTAssertFalse(String(describing: result).contains("secret"))
        XCTAssertFalse(String(describing: result).contains(root))
        XCTAssertEqual(db.userVersion(), 6)
    }

    @discardableResult
    func fakeDirectory(_ secondScript: String) throws -> String {
        let other = "alice/shop/review"
        let second = temp.touch("second")
        db.run("INSERT INTO bindings VALUES (?,?,?,?,?,?,?,?,?,?)",
               [other, "codex", "shop", 12, 22, second, uuid4(), uuid4(), "waiting", "https://one.test"])
        let rows: [[String: Any]] = [ME, other].map {
            ["agent": $0, "state": "waiting", "current": false, "client": "codex", "project": "shop"]
        } + [["agent": "alice/shop/remote", "state": "online", "client": "codex"]]
        try fake("""
            if sys.argv[1:] == ["status"]:
                print(\(py(dumps(["bindings": rows]))))
            elif sys.argv[1:] == ["--version"]:
                print("suprowire 1.6.1")
            elif sys.argv[1:] == ["--profile", \(py(profile)), "contacts"]:
                print(\(py(dumps(IDENTITY))))
            elif sys.argv[1:] == ["--profile", \(py(second)), "contacts"]:
                \(secondScript)
            else:
                sys.exit(1)
            """)
        return other + "@" + (try wire.sender(other)).pin
    }

    func testSchema7KeepsExistingSendersAndContacts() throws {
        let second = with(IDENTITY, ["agent": "alice/shop/review", "agent_id": 12, "contacts": [Any]()])
        let other = try fakeDirectory("print(\(py(dumps(second))))")
        db.exec("PRAGMA user_version=7; INSERT INTO accounts VALUES ('shop', 'https://one.test'), ('studio', 'https://two.test');")
        XCTAssertEqual(try wire.directory().routes, [ref: [PEER], other: []])
        XCTAssertEqual(try wire.contactList(ref), [PEER])
        XCTAssertEqual(db.userVersion(), 7)
    }

    func testUnsupportedSchemaStopsBeforeContactLookup() throws {
        try fake("assert sys.argv[1:] == ['status']; print('{\"bindings\":[]}')")
        for version in [5, 8] {
            db.exec("PRAGMA user_version=\(version)")
            XCTAssertEqual(code { try wire.directory() }, "schema")
            XCTAssertEqual(code { try wire.contactList(ref) }, "schema")
        }
    }

    func testOverlappingOrganizationsDoNotMergeOrBlockOtherNamespaces() throws {
        db.exec("PRAGMA user_version=7; INSERT INTO accounts VALUES ('shop', 'https://two.test');")
        var rows: [[String: Any]] = ["https://one.test", "https://two.test"].map {
            ["agent": ME, "server": $0, "client": "codex", "current": false, "project": "demo"]
        }
        rows.append(["agent": "alice/studio/code", "state": "online"])
        try fake("assert sys.argv[1:] == ['status']; print(\(py(dumps(["bindings": rows]))))")
        let result = try wire.directory()
        XCTAssertEqual(result.agents.map(\.agent), ["alice/studio/code"])
        XCTAssertEqual(result.ambiguous, ["shop"])
        XCTAssertFalse(result.partial)
        XCTAssertFalse(String(describing: result).contains("https://"))
        XCTAssertEqual(result.routes, [:])
        // A previously opened draft cannot bypass the organization check.
        XCTAssertEqual(code { try wire.send(ref, to: PEER, key: uuid4(), body: Array("draft".utf8)) }, "ambiguous")
    }

    func testStatusOverlapIsRespectedEvenIfTheLedgerHasChanged() throws {
        let rows: [[String: Any]] = [["agent": ME, "client": "codex", "current": false, "project": "demo"],
                                     ["agent": "alice/shop/review", "server": "https://two.test"]]
        try fake("print(\(py(dumps(["bindings": rows]))))")
        let status = try wire.status()
        XCTAssertEqual(status.ambiguous, ["shop"])
        XCTAssertEqual(status.agents, [])
    }

    func testOverlapIsSeparateFromUnavailableAccountsAndHidesServerDetails() throws {
        db.exec("""
            PRAGMA user_version=7;
            INSERT INTO accounts VALUES ('shop', 'https://two.test'),
                ('default', 'https://one.test'), ('default', 'https://two.test'),
                ('<img src=x>', 'https://one.test'), ('<img src=x>', 'https://two.test');
            """)
        try fake("print('{\"bindings\":[],\"unavailable_accounts\":1}')")
        let result = try wire.directory()
        XCTAssertEqual(result.ambiguous, ["default", "shop"])
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.unavailable, 1)
        XCTAssertFalse(String(describing: result).contains("https://"))
        XCTAssertFalse(String(describing: result).contains("<img"))
    }

    func testStatusUsesOnlyDeclaredOrigins() throws {
        let types: [Any] = ["manual", "generated", "automatic", "secret", NSNull()]
        var rows: [[String: Any]] = types.enumerated().map {
            ["agent": "alice/shop/test-\($0.offset)", "creation_type": $0.element, "state": "online"]
        }
        rows.append(["agent": "alice/shop/codex-0123456789", "state": "replies_only"])
        try fake("print(\(py(dumps(["bindings": rows]))))")
        let agents = try wire.status().agents
        XCTAssertEqual(agents.map(\.creationType), ["manual", "generated", "automatic", nil, nil, nil])
    }

    func testBindingChanges() throws {
        XCTAssertEqual(code { try wire.sender(ME + "@") }, "sender")
        db.run("UPDATE bindings SET generation=?", [uuid4()])
        XCTAssertEqual(code { try wire.sender(ref) }, "sender")
        db.exec("INSERT INTO work_senders SELECT generation FROM bindings")
        XCTAssertEqual(code { try wire.sender(ME) }, "sender")
    }

    func testTheLedgerIsReadableWhetherOrNotTheClientHasItOpen() throws {
        db.useClientJournal()
        db.exec("UPDATE bindings SET agent_id=77")
        // The change is still in the log of the open client.
        XCTAssertEqual(access(environment.database + "-wal", F_OK), 0)
        XCTAssertEqual(try mainBinding().agentID, 77)
        db = nil
        XCTAssertNotEqual(access(environment.database + "-wal", F_OK), 0)
        let before = try Data(contentsOf: URL(fileURLWithPath: environment.database))
        XCTAssertEqual(try mainBinding().agentID, 77)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: environment.database)), before)
    }

    func testTheLedgerStaysConsistentWhileTheClientOpensAndClosesIt() throws {
        db.useClientJournal()
        db = nil
        let path = environment.database
        let done = expectation(description: "writer")
        DispatchQueue.global().async {
            for n in 100..<400 {
                let client = TestDatabase(path)
                client.useClientJournal()
                client.exec("BEGIN IMMEDIATE; UPDATE bindings SET agent_id=\(n); UPDATE bindings SET namespace_id=\(n); COMMIT")
            }
            done.fulfill()
        }
        var last: Int64 = 0
        for _ in 0..<300 {
            let main = try mainBinding()
            if main.agentID >= 100 { XCTAssertEqual(main.agentID, main.namespaceID) }
            XCTAssertGreaterThanOrEqual(main.agentID, last)
            last = main.agentID >= 100 ? main.agentID : 0
        }
        wait(for: [done], timeout: 60)
        XCTAssertEqual(try mainBinding().agentID, 399)
    }

    func testPrivateLedgerChecks() throws {
        chmod(root, 0o755)
        XCTAssertEqual(code { try wire.sender(ME) }, "failed")
        chmod(root, 0o700)
        chmod(environment.database, 0o666)
        XCTAssertEqual(code { try wire.sender(ME) }, "failed")
        chmod(environment.database, 0o644)
        chmod(profile, 0o644)
        XCTAssertEqual(code { try wire.sender(ME) }, "sender")
        chmod(profile, 0o600)
        XCTAssertEqual(code { try wire.sender(ME) }, "ok")
    }

    func testPinFollowsTheProfileFile() throws {
        let before = try mainBinding().pin
        XCTAssertEqual(before.count, 64)
        unlink(profile)
        _ = temp.touch("private", contents: Data("changed".utf8))
        XCTAssertNotEqual(try mainBinding().pin, before)
    }

    func testSlowClientTimesOut() throws {
        try fake("import time; time.sleep(10)")
        let started = Date()
        XCTAssertEqual(code { try wire.client.client(["status"], timeout: 0.25) }, "timeout")
        XCTAssertEqual(code { try wire.client.client(["send"], body: Array(repeating: 0x61, count: 64000), timeout: 0.25) },
                       "timeout")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testDirectoryKeepsVerifiedEmptyLists() throws {
        let second = with(IDENTITY, ["agent": "alice/shop/review", "agent_id": 12, "contacts": [Any]()])
        let other = try fakeDirectory("print(\(py(dumps(second))))")
        let status = try wire.status()
        let result = try wire.directory()
        XCTAssertEqual(status.agents, result.agents)
        XCTAssertEqual(status.unavailable, result.unavailable)
        XCTAssertEqual(result.routes, [ref: [PEER], other: []])
        XCTAssertEqual(result.presence, [:])  // Legacy server
        XCTAssertFalse(result.partial)
        XCTAssertFalse(String(describing: result).contains(root))
    }

    func testDirectoryKeepsPreferencesPrivateAndIndependentFromRouting() throws {
        let second = with(IDENTITY, ["agent": "alice/shop/review", "agent_id": 12, "contacts": [Any]()])
        try fakeDirectory("print(\(py(dumps(second))))")
        var before = try wire.directory()
        try wire.preferences.saveFolds([("shop", false), ("local/shop", true), ("team/private", true)])
        var after = try wire.directory()
        XCTAssertEqual(after.folded, ["shop": false, "local/shop": true])
        XCTAssertEqual(before.folded, [:])
        before.folded = nil
        after.folded = nil
        XCTAssertEqual(before, after)
        try "oops".write(toFile: wire.preferences.foldsPath, atomically: false, encoding: .utf8)
        XCTAssertEqual(try wire.directory().folded, [:])
    }

    func testPresenceIsLimitedToVerifiedContactsAndKnownStates() throws {
        let contacts: [[String: Any]] = [["agent": PEER, "state": "online", "client": "secret"],
                                         ["agent": "bob/shop/qa", "state": "offline"],
                                         ["agent": "bob/shop/unknown", "state": "<img src=x>"],
                                         ["agent": "bob/shop/malformed", "state": ["online"]]]
        let second = with(IDENTITY, ["agent": "alice/shop/review", "agent_id": 12, "contacts": contacts])
        let other = try fakeDirectory("print(\(py(dumps(second))))")
        let result = try wire.directory()
        XCTAssertFalse(result.partial)
        XCTAssertEqual(result.presence, [PEER: "online", "bob/shop/qa": "offline"])
        XCTAssertEqual(result.routes[other], contacts.map { $0["agent"] as! String })
        XCTAssertEqual(try wire.contactList(other), result.routes[other])
        XCTAssertFalse(String(describing: result).contains("secret"))
        XCTAssertFalse(String(describing: result).contains("<img"))
    }

    func testDirectoryProfileFailureIsLocal() throws {
        // A good identity under the wrong profile must not be used by that sender.
        let wrong = with(IDENTITY, ["contacts": [["agent": PEER, "state": "online"]]])
        try fakeDirectory("print(\(py(dumps(wrong))))")
        let result = try wire.directory()
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.presence, [:])
        XCTAssertEqual(result.routes, [ref: [PEER]])
    }

    func testDirectoryDeadlineAndReaping() throws {
        let pidfile = root + "/child"
        try fakeDirectory("import os, time; open(\(py(pidfile)), 'w').write(str(os.getpid())); time.sleep(10)")
        wire.directorySeconds = 0.75
        let started = Date()
        let result = try wire.directory()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.routes, [ref: [PEER]])
        let pid = pid_t(try String(contentsOfFile: pidfile, encoding: .utf8))!
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func fakeSnapshot(_ count: Int) -> [String] {
        let agents = (0..<count).map { "alice/shop/s\($0)" }
        let mains = Dictionary(uniqueKeysWithValues: agents.map {
            ($0, Optional(Binding(agent: $0, host: "codex", namespace: "shop", agentID: 1, namespaceID: 1,
                                  profile: "/p", generation: uuid4(), pin: String(repeating: "f", count: 64))))
        })
        let summary = StatusSummary(agents: agents.map { StatusRow(agent: $0, sender: true) })
        wire.snapshotHook = { _ in (summary, mains, nil, [:]) }
        return agents
    }

    func testDirectoryOutputBudgetPreservesWholeRoutes() throws {
        _ = fakeSnapshot(wire.directoryProfiles + 1)
        let targets = (0..<maxRows).map { String(repeating: "b", count: 32) + "/shop/" + String(format: "worker%026d", $0) }
        let calls = Calls()
        wire.contactsHook = { main, timeout in
            calls.add([main.agent], timeout)
            return Contacts(targets.map { ($0, "online") })
        }
        let result = try wire.directory()
        XCTAssertTrue(result.partial)
        XCTAssertEqual(calls.count, wire.directoryProfiles)
        XCTAssertGreaterThan(result.routes.count, 0)
        XCTAssertLessThan(result.routes.count, wire.directoryProfiles)
        XCTAssertEqual(result.presence, Dictionary(uniqueKeysWithValues: targets.map { ($0, "online") }))
        for route in result.routes.values { XCTAssertEqual(route, targets) }
        let size = JSON.dict([("routes", .dict(result.routes.map { ($0.key, .strings($0.value)) })),
                              ("presence", .dict(result.presence.map { ($0.key, .string($0.value)) }))]).compactLength
        XCTAssertLessThan(size, maxJSON)
    }

    func testDirectoryBoundsParallelWorkers() throws {
        let agents = fakeSnapshot(wire.directoryWorkers * 2)
        let lock = NSLock()
        var threads = Set<String>()
        let barrier = DispatchGroup()
        for _ in 0..<wire.directoryWorkers { barrier.enter() }
        let arrived = Calls()
        wire.desktopSupportedHook = { _ in false }
        wire.contactsHook = { main, _ in
            lock.lock()
            threads.insert("\(Unmanaged.passUnretained(Thread.current).toOpaque())")
            lock.unlock()
            arrived.add([main.agent])
            if arrived.count <= 4 {
                barrier.leave()
                XCTAssertEqual(barrier.wait(timeout: .now() + 2), .success)
            }
            return Contacts()
        }
        let result = try wire.directory()
        XCTAssertEqual(threads.count, wire.directoryWorkers)
        XCTAssertFalse(result.partial)
        XCTAssertEqual(result.routes.count, agents.count)
    }

    func testAmbiguousBinding() throws {
        db.exec("INSERT INTO bindings SELECT * FROM bindings")
        XCTAssertEqual(code { try wire.sender(ME) }, "sender")
    }

    // MARK: Send

    func testProfileChangesBetweenContactCheckAndSend() throws {
        let calls = Calls()
        let profile = self.profile!
        let identity = dumps(IDENTITY)
        wire.client.clientHook = { args, _, timeout in
            calls.add(args, timeout)
            unlink(profile)
            try? "changed".write(toFile: profile, atomically: false, encoding: .utf8)
            chmod(profile, 0o600)
            return json(identity)
        }
        XCTAssertEqual(code { try wire.send(ref, to: PEER, key: uuid4(), body: Array("private".utf8)) }, "sender")
        XCTAssertEqual(calls.all, [["--profile", profile, "contacts"]])
        XCTAssertEqual(calls.lastTimeout, 12)
    }

    func testContactAndIdentityValidation() {
        for (fields, expected): ([String: Any], String) in [
            (["agent_id": 12], "sender"), (["namespace_id": 23], "sender"),
            (["agent": "bob/shop/code"], "sender"),
            (["contacts": [["agent": "bob/api"]]], "failed"),
            (["contacts": [["agent": "<img src=x>"]]], "failed"),
            (["contacts": [Any]()], "recipient"),
        ] {
            _ = always(with(IDENTITY, fields))
            XCTAssertEqual(code { try wire.send(ref, to: PEER, key: uuid4(), body: Array("private".utf8)) }, expected)
        }
    }

    func testBodyConstraints() {
        let bodies: [[UInt8]] = [[], [0x20], Array("a\0b".utf8), [0xff], Array(repeating: 0x61, count: 16001),
                                 Array(String(repeating: "😀", count: 8001).utf8)]
        for body in bodies {
            XCTAssertEqual(code { try wire.send(ref, to: PEER, key: uuid4(), body: body) }, "message")
        }
        XCTAssertEqual(code { try wire.send(ref, to: PEER, key: "not-a-key", body: [0x61]) }, "invalid")
        XCTAssertEqual(code { try wire.send(ref, to: "<img>", key: uuid4(), body: [0x61]) }, "recipient")
    }

    func testSendBodyStaysOnStdinAndLostReceiptIsUncertain() throws {
        let key = uuid4(), mid = uuid4()
        let body = Array("$(whoami)\n<img src=x> Žluťoučký".utf8)
        let receipt: [String: Any] = ["message": ["sender": ME, "recipient": PEER, "id": mid, "body": "secret"]]
        try fake("""
            if sys.argv[3] == 'contacts':
                print(\(py(dumps(IDENTITY))))
            else:
                assert sys.argv[3:] == ['send', \(py(PEER)), '--idempotency-key', \(py(key))]
                assert sys.stdin.buffer.read() == bytes(\(body))
                print(\(py(dumps(receipt))))
            """)
        XCTAssertEqual(try wire.send(ref, to: PEER, key: key, body: body), mid)
        XCTAssertEqual(code { try wire.send(ref, to: PEER, key: key, body: Array("different".utf8)) }, "uncertain")
    }

    func testDeliveryMatchesExactMessage() throws {
        let mid = uuid4()
        _ = always(["message_id": mid, "delivered_at": "2026-01-02T03:04:05+00:00"])
        XCTAssertEqual(try wire.delivery(ref, message: mid), "delivered")
        XCTAssertEqual(code { try wire.delivery(ref, message: uuid4()) }, "failed")
        for (stamp, valid) in [("2026-01-02T03:04:05Z", true), ("2026-01-02 03:04:05.123456+02:00", true),
                               ("2026-01-02T03:04:05", false), ("yesterday", false)] {
            _ = always(["message_id": mid, "read_at": stamp])
            XCTAssertEqual(code { try wire.delivery(ref, message: mid) }, valid ? "ok" : "failed", stamp)
        }
        _ = always(["message_id": mid, "created_at": "2026-01-02T03:04:05+00:00", "read_at": NSNull(),
                    "reply_in_thread_at": "2026-01-02T03:04:06+00:00"])
        XCTAssertEqual(try wire.delivery(ref, message: mid), "replied")
    }

    func testDesktopRoutesAnchoredToMainPairing() throws {
        try wire.preferences.saveFolds([("other/studio", true)])
        let key = uuid4(), mid = uuid4()
        let generation = try mainBinding().generation
        let rows: [[String: Any]] = [["agent": ME, "state": "online", "current": false, "client": "codex", "project": "demo"]]
        let receipt: [String: Any] = ["source": ME, "message": ["sender": "alice/studio/reply", "recipient": TARGET, "id": mid]]
        let report: [String: Any] = ["message_id": mid, "recipient": TARGET, "delivered_at": "2026-01-02T03:04:05+00:00"]
        try fake("""
            args = sys.argv[1:]
            if args == ["status"]:
                print(\(py(dumps(["bindings": rows]))))
            elif args == ["--version"]:
                print("suprowire 1.7.0")
            elif args == ["--profile", \(py(profile)), "contacts"]:
                print(\(py(dumps(IDENTITY))))
            else:
                assert args[:2] == ["desktop", \(py(generation))]
                if args[2:] == ["contacts"]:
                    print(\(py(dumps(REMOTE))))
                elif args[2:] == ["delivery", \(py(mid))]:
                    print(\(py(dumps(report))))
                else:
                    assert args[2:] == ["send", \(py(TARGET)), "--from", \(py(ME)), "--idempotency-key", \(py(key))]
                    assert sys.stdin.buffer.read() == b"private"
                    print(\(py(dumps(receipt))))
            """)
        let before = try wire.directory()
        XCTAssertFalse(before.partial)
        XCTAssertEqual(before.routes, [ref: [PEER]])
        XCTAssertEqual(before.remote, [ref: [TARGET]])
        XCTAssertEqual(before.presence, [TARGET: "online"])
        XCTAssertEqual(before.folded, ["other/studio": true])
        for secret in [generation, "https://", root] {
            XCTAssertFalse(String(describing: before).contains(secret))
        }
        XCTAssertEqual(try wire.send(ref, to: TARGET, key: key, body: Array("private".utf8)), mid)
        XCTAssertEqual(try wire.directory().remembered, ["studio": ref])
        XCTAssertEqual(try wire.delivery(ref, message: mid, remote: TARGET), "delivered")
        XCTAssertNotEqual(code { try wire.delivery(ref, message: mid, remote: "alice/studio/other") }, "ok")
    }

    func testDesktopCompatibilityAndClosedPanel() throws {
        let row: [String: Any] = ["agent": ME, "current": false, "client": "codex", "project": "demo"]
        for version in ["suprowire 1.6.1", "suprowire 1.7.0-rc.1", "unexpected"] {
            let outputs = Calls()
            wire.client.outputHook = { args, _, timeout in
                outputs.add(args, timeout)
                return Data(version.utf8)
            }
            _ = always(["bindings": [row]])
            wire.binaryHook = {}
            wire.contactsHook = { _, _ in Contacts([(PEER, "offline")]) }
            let remotes = Calls()
            wire.remoteContactsHook = { main, _ in remotes.add([main.agent]); return (Contacts(), false, 0) }
            _ = try wire.status()
            XCTAssertEqual(outputs.count, 0)
            let result = try wire.directory()
            XCTAssertEqual(outputs.all, [["--version"]])
            XCTAssertEqual(outputs.lastTimeout, 1)
            XCTAssertEqual(remotes.count, 0)
            XCTAssertEqual(result.routes, [ref: [PEER]])
            XCTAssertNil(result.remote)
            XCTAssertEqual(result.partial, version == "unexpected")
        }
    }

    func testFailedVersionProbeDiffersFromOldClientAndLostContact() throws {
        let row: [String: Any] = ["agent": ME, "current": false, "client": "codex", "project": "demo"]
        for (value, expected) in [("suprowire 1.6.1", "version_required"), (nil, "version_check")] {
            wire.client.outputHook = { _, _, _ in
                guard let value else { throw WireError("timeout") }
                return Data(value.utf8)
            }
            _ = always(["bindings": [row]])
            wire.binaryHook = {}
            wire.contactsHook = { _, _ in Contacts([(PEER, "offline")]) }
            let remotes = Calls()
            wire.remoteContactsHook = { main, _ in remotes.add([main.agent]); return (Contacts(), false, 0) }
            let result = try wire.directory()
            XCTAssertEqual(result.partial, value == nil)
            XCTAssertEqual(result.routes, [ref: [PEER]])
            XCTAssertEqual(code { try wire.send(ref, to: TARGET, key: uuid4(), body: Array("private".utf8)) }, expected)
            XCTAssertEqual(remotes.count, 0)
        }
    }

    func testDesktopSendDistinguishesPreflightRefusalsFromUncertainWrites() throws {
        let errors: [Int: String] = [20: "sender_unavailable", 21: "quota", 22: "read_only", 23: "permission",
                                     24: "recipient", 25: "rejected", 26: "check_failed", 1: "uncertain",
                                     27: "receiver_upgrade", 28: "uncertain", 0: "uncertain"]
        try fake("""
            if sys.argv[1:] == ['--version']:
                print("suprowire 1.7.0")
            elif sys.argv[3] == 'contacts':
                print(\(py(dumps(REMOTE))) if sys.argv[1] == "desktop" else \(py(dumps(IDENTITY))))
            else:
                assert sys.argv[3] == 'send'
                print('private rejection', file=sys.stderr)
                print('malformed receipt')
                sys.exit(int(sys.argv[-1][-2:]))
            """)
        for (exit, expected) in errors {
            let key = String(uuid4().dropLast(2)) + String(format: "%02d", exit)
            XCTAssertEqual(code { try wire.send(ref, to: TARGET, key: key, body: Array(repeating: 0x78, count: 16000)) },
                           expected, "exit \(exit)")
        }
        // A plain profile command reserves no special exit codes.
        let key = String(uuid4().dropLast(2)) + "21"
        XCTAssertEqual(code { try wire.send(ref, to: PEER, key: key, body: Array("private".utf8)) }, "uncertain")
    }

    func testHiddenContactsReportPartialWithoutDiscardingUnknownPresence() throws {
        let row: [String: Any] = ["agent": ME, "current": false, "client": "codex", "project": "demo"]
        let contacts: [[String: Any]] = [["agent": TARGET, "state": "online"], ["agent": "alice/studio/second", "state": "unknown"],
                                         ["agent": "alice/studio/third"], ["agent": "alice/studio/fourth", "state": "<untrusted>"]]
        patchDesktop(true)
        respond([["bindings": [row]], IDENTITY, with(REMOTE, ["hidden": 1, "contacts": contacts])])
        let result = try wire.directory()
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.remote?[ref], contacts.map { $0["agent"] as! String })
        XCTAssertEqual(result.presence, [TARGET: "online"])
        XCTAssertFalse(String(describing: result).contains("<untrusted>"))
    }

    func testDesktopContactsFailClosedAndPreserveLocal() throws {
        let row: [String: Any] = ["agent": ME, "current": false, "client": "codex", "project": "demo"]
        let cases: [([String: Any], Bool)] = [
            (["contacts": [Any]()], false),  // no grant
            (["agent_id": 12], true), (["truncated": "no"], true),
            (["hidden": true], true), (["hidden": -1], true), (["hidden": 513], true),
            (["contacts": [["agent": "bob/studio/code", "state": "online"]]], true),
            (["contacts": [["agent": "alice/shop/other", "state": "online"]]], true),
        ]
        for (fields, partial) in cases {
            patchDesktop(true)
            respond([["bindings": [row]], IDENTITY, with(REMOTE, fields)])
            let result = try wire.directory()
            XCTAssertEqual(result.partial, partial, "\(fields)")
            XCTAssertEqual(result.routes, [ref: [PEER]])
            XCTAssertNil(result.remote)
            XCTAssertEqual(result.presence, [:])
        }
    }

    func testDesktopConflictsAndNativePriority() throws {
        db.run("INSERT INTO bindings VALUES (?,?,?,?,?,?,?,?,?,?)",
               ["alice/app/code", "claude", "app", 12, 23, profile, uuid4(), uuid4(), "waiting", "https://two.test"])
        let rows: [[String: Any]] = [(ME, "codex"), ("alice/app/code", "claude")].map {
            ["agent": $0.0, "current": false, "client": $0.1, "project": "demo"]
        }
        let native = "alice/shop/local"
        patchDesktop(true)
        _ = always(["bindings": rows])
        wire.contactsHook = { main, _ in main.agent == ME ? Contacts([(native, nil)]) : Contacts() }
        wire.remoteContactsHook = { main, _ in
            if main.agent == ME { return (Contacts([(TARGET, "online"), ("alice/qa", "offline")]), true, 0) }
            return (Contacts([(TARGET, "online"), (native, "online")]), false, 0)
        }
        let result = try wire.directory()
        XCTAssertTrue(result.partial)  // truncated
        XCTAssertTrue(result.ambiguous.contains("studio"))
        XCTAssertEqual(result.remote, [ref: ["alice/qa"]])
        XCTAssertEqual(result.presence, ["alice/qa": "offline"])
        XCTAssertEqual(result.routes[ref], [native])
        // A timeout must not make a conflicting remote address look unique.
        wire.remoteContactsHook = { main, _ in
            if main.agent == ME { return (Contacts([(TARGET, "online")]), false, 0) }
            throw WireError("timeout")
        }
        let limited = try wire.directory()
        XCTAssertTrue(limited.partial)
        XCTAssertNil(limited.remote)
        XCTAssertEqual(limited.routes[ref], [native])
        db.exec("UPDATE bindings SET origin='https://one.test'")
        wire.remoteContactsHook = { main, _ in
            if main.agent == ME { return (Contacts([(TARGET, "online"), ("alice/qa", "offline")]), true, 0) }
            return (Contacts([(TARGET, "online"), (native, "online")]), false, 0)
        }
        XCTAssertFalse(String(describing: try wire.directory().remote).contains(native))
    }

    func testRemoteSendRechecksGrantAndOrganizationBeforeWrite() throws {
        wire.desktopSupportedHook = { _ in true }
        let calls = always(with(REMOTE, ["contacts": [Any]()]))
        for (reference, target) in [(ME, TARGET), (ref!, "bob/studio/code"), (ref!, TARGET)] {
            XCTAssertEqual(code { try wire.send(reference, to: target, key: uuid4(), body: Array("private".utf8)) },
                           "recipient")
        }
        XCTAssertEqual(calls.all, [["desktop", try mainBinding().generation, "contacts"]])
        XCTAssertEqual(calls.lastTimeout, 12)
        let remote = dumps(REMOTE)
        let database = db!
        let switched = Calls()
        wire.client.clientHook = { args, _, _ in
            switched.add(args)
            database.exec("INSERT INTO accounts VALUES ('studio','https://two.test')")
            return json(remote)
        }
        XCTAssertEqual(code { try wire.send(ref, to: TARGET, key: uuid4(), body: Array("private".utf8)) }, "ambiguous")
        XCTAssertEqual(switched.count, 1)
    }

    func testLargeLedgerWithholdsRemoteWithoutLosingLocalContacts() throws {
        db.exec("BEGIN")
        for i in 0..<maxRows { db.run("INSERT INTO accounts VALUES (?,?)", ["space\(i)", "https://two.test"]) }
        db.exec("COMMIT")
        let row: [String: Any] = ["agent": ME, "current": false, "client": "codex", "project": "demo"]
        wire.binaryHook = {}
        respond([["bindings": [row]], IDENTITY])
        let remotes = Calls()
        wire.remoteContactsHook = { main, _ in remotes.add([main.agent]); return (Contacts(), false, 0) }
        let result = try wire.directory()
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.routes, [ref: [PEER]])
        XCTAssertEqual(remotes.count, 0)
        XCTAssertEqual(code { try wire.sender(ref, remote: TARGET) }, "ambiguous")
    }

    func testRemoteScreenshotAndMismatchedReceipts() throws {
        let key = uuid4(), mid = uuid4()
        let generation = try mainBinding().generation
        let image = root + "/image.png"
        for (source, author) in [(ME, "alice/studio/reply"), ("alice/shop/other", "alice/studio/reply"),
                                 (ME, "bob/studio/reply"), (ME, ME), (ME, TARGET),
                                 (ME, "alice/shop/other"), ("alice/shop/other", ME)] {
            let result: [String: Any] = ["source": source, "message": ["sender": author, "recipient": TARGET, "id": mid]]
            wire.desktopSupportedHook = { _ in true }
            wire.screenshotHook = { _ in image }
            let queue = Responses([dumps(REMOTE), dumps(result)])
            let calls = Calls()
            wire.client.clientHook = { args, body, timeout in
                calls.add(args, timeout, body)
                return json(queue.next())
            }
            let outcome = code { try wire.send(ref, to: TARGET, key: key, body: [], screenshot: "shot") }
            if source == ME && (author == ME || author == "alice/studio/reply") {
                XCTAssertEqual(outcome, "ok")
            } else {
                XCTAssertEqual(outcome, "uncertain", "\(source) \(author)")
            }
            XCTAssertEqual(calls.last, ["desktop", generation, "send", TARGET, "--from", ME,
                                        "--idempotency-key", key, "--file", image])
            XCTAssertEqual(calls.lastBody, [])
            XCTAssertEqual(calls.lastTimeout, 35)
        }
        wire.screenshotHook = { _ in throw CaptureError("invalid_capture") }
        let queue = Responses([dumps(REMOTE)])
        wire.client.clientHook = { _, _, _ in json(queue.next()) }
        XCTAssertEqual(code { try wire.send(ref, to: TARGET, key: key, body: [], screenshot: "shot") }, "screenshot")
    }
}
