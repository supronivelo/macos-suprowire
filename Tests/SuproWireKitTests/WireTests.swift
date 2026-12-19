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

/// The answer of `suprowire status --json`.
func overview(_ chats: [[String: Any]], _ more: [String: Any] = [:]) -> [String: Any] {
    with(["schema": 3, "chats": chats], more)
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
            PRAGMA user_version=8;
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

    /// A simulated CLI that logs its arguments and answers the version check.
    func fake(version: String = "print('suprowire 3.0.0')", _ script: String) throws {
        guard let python else { throw XCTSkip("python3 is required for the simulated CLI") }
        let path = root + "/suprowire"
        try """
            #!\(python)
            import sys
            open(\(py(root + "/log")), "a").write(" ".join(sys.argv[1:]) + "\\n")
            if sys.argv[1:] == ["--version"]:
                \(version)
                sys.exit()
            \(script)

            """.write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
    }

    /// The commands the simulated CLI received since the last call.
    func commands() -> [String] {
        let path = root + "/log"
        defer { unlink(path) }
        return ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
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

    // MARK: Client version

    /// Every call the app can make.
    func everyCall() -> [String] {
        [code { try wire.directory() }, code { try wire.status() }, code { try wire.attention(details: false) },
         code { try wire.attention(details: true) }, code { try wire.openQuestion(uuid4()) }, code { try wire.activity() },
         code { try wire.contactList(ref) }, code { try wire.delivery(ref, message: uuid4()) },
         code { try wire.send(ref, to: PEER, key: uuid4(), body: Array("draft".utf8)) },
         code { try wire.send(ref, to: TARGET, key: uuid4(), body: Array("draft".utf8)) },
         code { try wire.delivery(ref, message: uuid4(), remote: TARGET) }]
    }

    func testAnOlderClientIsAskedOnlyForItsVersion() throws {
        // Client 2.4 has ledger schema 7. The update comes first, not an error about the ledger.
        db.exec("PRAGMA user_version=7")
        for version in ["1.6.1", "2.4.2", "2.99.0", "3.0.0-rc.1"] {
            try fake(version: "print('suprowire \(version)')", "sys.exit('never reached')")
            XCTAssertEqual(Set(everyCall()), ["update_required"], version)
            XCTAssertEqual(commands(), ["--version"], version)
        }
        XCTAssertEqual(db.userVersion(), 7)
        for lang in Strings.languages {
            XCTAssertTrue(Strings.catalog(lang)["error.update_required"]!.contains("3.0"))
        }
    }

    /// Without a ledger the app has nothing to read, but every answer still
    /// agrees. Otherwise the panel switches between the update and the list.
    func testAnOlderClientWithoutALedgerGetsOneAnswer() throws {
        unlink(environment.database)
        func answers() -> Set<String> {
            [code { try wire.directory() }, code { try wire.status() }, code { try wire.activity() },
             code { try wire.attention(details: false) }]
        }
        try fake(version: "print('suprowire 2.4.2')", "sys.exit('never reached')")
        XCTAssertEqual(answers(), ["update_required"])
        XCTAssertEqual(commands(), ["--version"])
        try fake("print('{\"questions\":[]}')")
        XCTAssertEqual(answers(), ["ok"])
        XCTAssertEqual(commands(), ["--version", "questions list"])
        unlink(root + "/suprowire")
        XCTAssertEqual(answers(), ["missing"])
    }

    func testAnUnreadableVersionStopsEveryCommand() throws {
        for answer in ["print('unexpected')", "sys.exit(1)", "print('suprowire 3')"] {
            try fake(version: answer, "sys.exit('never reached')")
            XCTAssertEqual(Set(everyCall()), ["version_check"], answer)
            XCTAssertEqual(Set(commands()), ["--version"], answer)
        }
        unlink(root + "/suprowire")
        XCTAssertEqual(Set(everyCall()), ["missing"])
    }

    /// Runs `work` on its own thread. Returns nil if it has not finished in time.
    func within(_ seconds: Double, _ work: @escaping @Sendable () -> String) -> String? {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var answer = ""
        Thread.detachNewThread {
            answer = work()
            done.signal()
        }
        return done.wait(timeout: .now() + seconds) == .success ? answer : nil
    }

    /// Exit 2 makes the client forget its version. During the version check
    /// itself that once waited for a lock the same thread already held.
    func testAVersionThatEndsWithExit2NeverBlocks() throws {
        let wire = wire!
        try fake(version: "sys.exit(2)", "sys.exit('never reached')")
        let check: @Sendable () -> String = { code { try wire.attention(details: false) } }
        // A blocked check would also block every later one, so stop at the first.
        guard let first = within(10, check) else { return XCTFail("The version check is blocked") }
        XCTAssertEqual(first, "version_check")
        XCTAssertEqual(within(10, check), "version_check")
        XCTAssertEqual(commands(), ["--version", "--version"])
        try fake("print('{\"questions\":[]}')")
        XCTAssertEqual(within(10, check), "ok")
        XCTAssertEqual(commands(), ["--version", "questions list"])
    }

    /// The panel forgets the version on the main thread when the user refreshes.
    func testForgettingTheVersionNeverWaitsForARunningCheck() throws {
        let wire = wire!
        let started = root + "/started"
        try fake(version: "import time; open(\(py(started)), 'w').close(); time.sleep(2); print('suprowire 3.0.0')",
                 "print('{\"questions\":[]}')")
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = code { try wire.attention(details: false) }
            done.signal()
        }
        let limit = Date().addingTimeInterval(10)
        while access(started, F_OK) != 0 && Date() < limit { usleep(10_000) }
        let before = Date()
        wire.client.forgetVersion()
        XCTAssertLessThan(Date().timeIntervalSince(before), 1)
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        // The running check started before the reset, so the next request checks again.
        XCTAssertEqual(commands(), ["--version", "questions list"])
        XCTAssertEqual(code { try wire.attention(details: false) }, "ok")
        XCTAssertEqual(commands(), ["--version", "questions list"])
    }

    func testAnUpdateIsNoticedWithoutARestart() throws {
        let questions = "print('{\"questions\":[]}')"
        try fake(version: "print('suprowire 2.4.2')", questions)
        XCTAssertEqual(code { try wire.attention(details: false) }, "update_required")
        // The client replaces its own binary.
        try fake(questions)
        XCTAssertEqual(code { try wire.attention(details: false) }, "ok")
        XCTAssertEqual(commands(), ["--version", "--version", "questions list"])

        // A wrapper on PATH can start a newer client without changing itself.
        let version = temp.touch("version", contents: Data("suprowire 2.4.2".utf8))
        try fake(version: "print(open(\(py(version))).read())", questions)
        XCTAssertEqual(code { try wire.attention(details: false) }, "update_required")
        try "suprowire 3.1.0".write(toFile: version, atomically: true, encoding: .utf8)
        XCTAssertEqual(code { try wire.attention(details: false) }, "update_required")
        wire.client.recheckSeconds = 0
        XCTAssertEqual(code { try wire.attention(details: false) }, "ok")
        wire.client.recheckSeconds = 60
        try "suprowire 2.4.2".write(toFile: version, atomically: true, encoding: .utf8)
        XCTAssertEqual(code { try wire.attention(details: false) }, "ok")
        wire.client.forgetVersion()
        XCTAssertEqual(code { try wire.attention(details: false) }, "update_required")
    }

    func testASupportedVersionIsReadOnceUntilACommandIsUnknown() throws {
        try fake("print('{\"questions\":[]}') if sys.argv[1] == 'questions' else sys.exit(2)")
        for _ in 0..<3 { XCTAssertEqual(try wire.attention(details: false).count, 0) }
        XCTAssertEqual(commands(), ["--version"] + Array(repeating: "questions list", count: 3))
        XCTAssertEqual(code { try wire.status() }, "failed")
        XCTAssertEqual(try wire.attention(details: false).count, 0)
        XCTAssertEqual(commands(), ["status --json", "--version", "questions list"])
    }

    // MARK: Questions

    func testAttentionOnlyReadsLocalQuestionsAndClosesToACount() throws {
        let first: [String: Any] = ["id": uuid4(), "agent": ME, "client": "codex", "project": "demo",
                                    "question": "Can we ship if latency < 5 ms?", "created_at": 1797429470000]
        let second: [String: Any] = ["id": uuid4(), "agent": "alice/review", "client": "claude", "project": "docs",
                                     "question": "Show <b>literal</b>?", "created_at": 1797429470001]
        let rows = [with(second, ["project": "/private/repos/docs", "question": " Show \n<b>literal</b>?\u{202e}",
                                  "link": "https://private.test", "session": "private-id", "command": "sh"]), first]
        try fake("""
            assert sys.argv[1:] == ["questions", "list"]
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
                Data((args == ["--version"] ? "suprowire 3.0.0" : text).utf8)
            }
            XCTAssertNotEqual(code { try wire.attention(details: true) }, "ok", text)
        }
    }

    func testAttentionOpenForwardsOnlyACanonicalIdAndFiltersTheResult() throws {
        let qid = uuid4()
        for opened in [true, false] {
            let answer = dumps(["opened": opened, "project": "/private", "url": "https://private.test"])
            try fake("assert sys.argv[1:] == ['questions', 'open', '\(qid)']; print(\(py(answer)))")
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
                       "print('{\"schema\":3,\"chats\":[{\"agent\":\"<img src=x>\"}]}')",
                       "print('{\"schema\":3,\"bindings\":[]}')"] {
            try fake(script)
            XCTAssertEqual(code { try wire.status() }, "failed")
        }
        for schema in ["", "\"schema\":2,", "\"schema\":4,", "\"schema\":\"3\",", "\"schema\":true,"] {
            try fake("print('{\(schema)\"chats\":[]}')")
            XCTAssertEqual(code { try wire.status() }, "schema", schema)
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
        try fake("import json; assert sys.argv[1:] == ['status', '--json']; print(json.dumps(dict(schema=3, chats=[])))")
        XCTAssertEqual(code { try wire.activity() }, "failed")
        XCTAssertEqual(code { try wire.directory() }, "ok")
    }

    // MARK: Directory

    func testDuplicateContactsPreserveRoutesAndOmitConflictingObservations() throws {
        let local: [String: Any] = ["agent": ME, "client": "codex", "project": "demo", "current": false, "state": "ready"]
        let peer: [String: Any] = ["agent": PEER, "state": "online", "activity": "working", "activity_ttl": 30]
        let remote = with(peer, ["agent": TARGET])
        let other = with(peer, ["agent": "bob/shop/qa"])
        respond([overview([local]),
                 with(IDENTITY, ["contacts": [peer, with(peer, ["activity": "idle"]), peer, other, other]]),
                 with(REMOTE, ["contacts": [remote, with(remote, ["state": "offline"]), remote]])])
        let data = try wire.directory()
        XCTAssertFalse(data.partial)
        XCTAssertEqual(data.routes, [ref: [PEER, "bob/shop/qa"]])
        XCTAssertEqual(data.remote, [ref: [TARGET]])
        XCTAssertEqual(data.presence, [PEER: "online", "bob/shop/qa": "online"])
        XCTAssertEqual(data.activities, ["bob/shop/qa": "working"])
        XCTAssertEqual(Set(data.validForMs!.keys), ["bob/shop/qa"])
    }

    func testContactsNameTheirClientAndOwnRemoteComputersOnly() throws {
        let local: [String: Any] = ["agent": ME, "client": "codex", "project": "demo", "current": false, "state": "online"]
        let contact: [String: Any] = ["agent": PEER, "state": "online", "client": "claude", "computer": "Bob's PC"]
        let other: [String: Any] = ["agent": "bob/shop/qa", "state": "online", "client": "codex"]
        let odd: [String: Any] = ["agent": "bob/shop/odd", "state": "online", "client": "<b>"]
        let remote: [String: Any] = ["agent": TARGET, "state": "offline", "client": "codex", "computer": " Studio\n\u{202e}Mac "]
        respond([overview([local]),
                 with(IDENTITY, ["contacts": [contact, other, with(other, ["client": "claude"]), other, odd]]),
                 with(REMOTE, ["contacts": [remote]])])
        let data = try wire.directory()
        XCTAssertFalse(data.partial)
        XCTAssertEqual(data.labels, [PEER: ContactLabel(client: "claude"),
                                     TARGET: ContactLabel(client: "codex", computer: "Studio Mac")])
        XCTAssertFalse(String(describing: data).contains("Bob's PC"))
        respond([overview([local]), IDENTITY, REMOTE])
        XCTAssertNil(try wire.directory().labels)
        // An unreadable name is left out. It never hides the contact.
        for name in ["", " \n\u{202e}", 5, NSNull(), ["id": "x"]] as [Any] {
            respond([overview([local]), IDENTITY, with(REMOTE, ["contacts": [with(remote, ["computer": name])]])])
            let unnamed = try wire.directory()
            XCTAssertEqual(unnamed.remote, [ref: [TARGET]])
            XCTAssertEqual(unnamed.labels, [TARGET: ContactLabel(client: "codex")])
        }
        respond([overview([local]), IDENTITY,
                 with(REMOTE, ["contacts": [with(remote, ["computer": String(repeating: "é", count: 80)])]])])
        XCTAssertEqual(try wire.directory().labels?[TARGET]?.computer, String(repeating: "é", count: 64))
    }

    /// The cases of the client (`src/computer_names.json`). The list, the
    /// tooltip and VoiceOver get the name that the client itself would keep.
    func testComputerNamesAreCleanedAsInTheClient() throws {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "computer_names", withExtension: "json",
                                                   subdirectory: "Fixtures"))
        let cases = try XCTUnwrap(try JSON.parse(Data(contentsOf: file)).array)
        XCTAssertGreaterThan(cases.count, 10)
        // Swift compares canonically equivalent strings as equal. Compare the code points.
        func points(_ text: String?) -> [UInt32]? { text?.unicodeScalars.map(\.value) }
        for pair in cases {
            let pair = try XCTUnwrap(pair.array)
            let given = try XCTUnwrap(pair[0].string), expected = pair[1].string
            respond([overview([["agent": ME, "client": "codex", "project": "demo", "current": false, "state": "online"]]),
                     IDENTITY, with(REMOTE, ["contacts": [["agent": TARGET, "state": "offline", "client": "codex",
                                                           "computer": given]]])])
            let data = try wire.directory()
            XCTAssertEqual(points(data.labels?[TARGET]?.computer), points(expected), given)
            let row = try XCTUnwrap(Model.readDirectory(data).entries[TARGET]?.row)
            XCTAssertEqual(points(Model.computer(row)), points(expected ?? ""), given)
            XCTAssertEqual(points(Model.computer(AgentRow(agent: TARGET, computer: given))), points(expected ?? ""), given)
        }
    }

    func testEmojiInAComputerNameStayWhole() throws {
        func shown(_ name: String) throws -> String {
            _ = always(overview([["agent": "alice/shop/web", "client": "claude", "state": "offline", "computer": name]]))
            let row = AgentRow(agent: "alice/shop/web", client: "claude",
                               computer: try wire.status().agents[0].computer)
            XCTAssertEqual(Model.detail(row), "Claude Code · " + Model.computer(row))
            return Model.computer(row)
        }
        let coder = "👩\u{200d}💻"
        XCTAssertEqual(try shown(coder).count, 1)
        XCTAssertEqual(Array(try shown(coder).unicodeScalars), Array(coder.unicodeScalars))
        XCTAssertEqual(try shown(String(repeating: "😀", count: 64)).count, 64)
        XCTAssertEqual(try shown(String(repeating: "😀", count: 90)).count, 64)
        // The app shows plain text, so markup needs no change.
        XCTAssertEqual(try shown("<b>R&D</b>"), "<b>R&D</b>")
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
        // Activity without a lifetime could outlive the agent's work. Never guess one.
        var undated = with(remote, ["agent": "alice/shop/lab"])
        undated["activity_ttl"] = nil
        respond([overview([local, remote, undated]), with(IDENTITY, ["contacts": [peer] + hidden]),
                 with(REMOTE, ["contacts": [["agent": TARGET, "state": "online", "activity": "waiting",
                                             "activity_ttl": 20]]])])
        let data = try wire.directory()
        XCTAssertEqual(data.activities, ["alice/shop/mac": "working", PEER: "idle", TARGET: "waiting"])
        XCTAssertFalse(String(describing: data).contains("private"))
        XCTAssertTrue((1...20000).contains(data.validForMs![TARGET]!))
        XCTAssertEqual(Set(data.activities!.keys), Set(data.validForMs!.keys))
        XCTAssertEqual(data.remote, [ref: [TARGET]])
    }

    func testStatusFiltering() throws {
        let local: [String: Any] = ["agent": ME, "state": "ready", "current": false, "next_step": "secret leftover",
                                    "client": "codex", "project": "<img src=x>\u{202e}", "thread": "secret thread link",
                                    "visibility": "shared", "computer": "secret other computer"]
        let remote: [String: Any] = ["agent": "alice/shop/review", "client": "claude", "state": "offline",
                                     "visibility": "Private", "computer": " Studio\n\u{202e}Mac "]
        try fake("print(\(py(dumps(overview([local, remote], ["unavailable_accounts": 1, "service_warning": "secret"])))))")
        let result = try wire.status()
        XCTAssertEqual(result.unavailable, 1)
        let here = result.agents[0], there = result.agents[1]
        XCTAssertTrue(here.sender)
        XCTAssertEqual(here.project, "img src=x")
        XCTAssertEqual(here.pin, String(ref.split(separator: "@")[1]))
        XCTAssertFalse(there.local || there.sender)
        XCTAssertEqual([there.client, there.computer], ["claude", "Studio Mac"])
        XCTAssertNil(here.computer)
        XCTAssertEqual([here.visibility, there.visibility], ["shared", nil])
        XCTAssertFalse(String(describing: result).contains("secret"))
        XCTAssertFalse(String(describing: result).contains(root))
        XCTAssertEqual(db.userVersion(), 8)
    }

    func testTheFiveStatesAndTheNextStep() throws {
        let advice = " Open 'suprowire inbox --after 4'\n in the <b>paired</b> chat.\u{202e} " + String(repeating: "x", count: 500)
        let known = ["ready", "online", "offline", "paused", "needs_action"]
        let states: [Any] = known + ["disabled", "connecting", "Ready", "<img src=x>", NSNull(), ["ready"]]
        let rows: [[String: Any]] = states.enumerated().map {
            ["agent": "alice/shop/a\($0.offset)", "client": "codex", "project": "demo", "current": false,
             "state": $0.element, "next_step": advice]
        }
        _ = always(overview(rows))
        let agents = try wire.status().agents
        XCTAssertEqual(agents.map(\.state), known + Array(repeating: "unknown", count: 6))
        XCTAssertEqual(agents.filter { !$0.nextStep.isEmpty }.map(\.state), ["online", "offline", "paused", "needs_action"])
        let step = agents[4].nextStep
        XCTAssertTrue(step.hasPrefix("Open 'suprowire inbox --after 4' in the <b>paired</b> chat. xxx"), step)
        XCTAssertEqual(step.count, 400)
        // Advice is optional. Anything other than text is left out.
        _ = always(overview([["agent": ME, "state": "needs_action"]]))
        XCTAssertEqual(try wire.status().agents[0].nextStep, "")
        for step: Any in [["run": "sh"], ["not text"], 4, true, NSNull()] {
            _ = always(overview([["agent": ME, "state": "needs_action", "next_step": step]]))
            let row = try wire.status().agents[0]
            XCTAssertEqual([row.state, row.nextStep], ["needs_action", ""])
        }
    }

    @discardableResult
    func fakeDirectory(_ secondScript: String) throws -> String {
        let other = "alice/shop/review"
        let second = temp.touch("second")
        let generation = uuid4()
        db.run("INSERT INTO bindings VALUES (?,?,?,?,?,?,?,?,?,?)",
               [other, "codex", "shop", 12, 22, second, generation, uuid4(), "waiting", "https://one.test"])
        let rows: [[String: Any]] = [ME, other].map {
            ["agent": $0, "state": "offline", "current": false, "client": "codex", "project": "shop"]
        } + [["agent": "alice/shop/remote", "state": "online", "client": "codex"]]
        // Neither chat has another workspace.
        let none: [String: Any] = ["contacts": [Any](), "truncated": false]
        try fake("""
            if sys.argv[1:] == ["status", "--json"]:
                print(\(py(dumps(overview(rows)))))
            elif sys.argv[1:] == ["desktop", \(py(try mainBinding().generation)), "contacts"]:
                print(\(py(dumps(with(IDENTITY, none)))))
            elif sys.argv[1:] == ["desktop", \(py(generation)), "contacts"]:
                print(\(py(dumps(with(with(IDENTITY, none), ["agent": other, "agent_id": 12])))))
            elif sys.argv[1:] == ["--profile", \(py(profile)), "contacts"]:
                print(\(py(dumps(IDENTITY))))
            elif sys.argv[1:] == ["--profile", \(py(second)), "contacts"]:
                \(secondScript)
            else:
                sys.exit(1)
            """)
        return other + "@" + (try wire.sender(other)).pin
    }

    func testOtherAccountsKeepExistingSendersAndContacts() throws {
        let second = with(IDENTITY, ["agent": "alice/shop/review", "agent_id": 12, "contacts": [Any]()])
        let other = try fakeDirectory("print(\(py(dumps(second))))")
        db.exec("INSERT INTO accounts VALUES ('shop', 'https://one.test'), ('studio', 'https://two.test');")
        XCTAssertEqual(try wire.directory().routes, [ref: [PEER], other: []])
        XCTAssertEqual(try wire.contactList(ref), [PEER])
        XCTAssertEqual(db.userVersion(), 8)
    }

    func testUnsupportedSchemaStopsBeforeContactLookup() throws {
        try fake("assert sys.argv[1:] == ['status', '--json']; print('{\"schema\":3,\"chats\":[]}')")
        for version in [6, 7, 9] {
            db.exec("PRAGMA user_version=\(version)")
            XCTAssertEqual(code { try wire.directory() }, "schema")
            XCTAssertEqual(code { try wire.contactList(ref) }, "schema")
        }
    }

    /// The updater has to know the formats even if this app cannot read them.
    func testTheFormatsOfTheInstalledClient() throws {
        func formats() throws -> InstalledClient? { try wire.installedClient() }
        let release = ClientVersion(AppVersion(3, 0, 0))
        try fake("print('{\"schema\":3,\"chats\":[]}')")
        XCTAssertEqual(try formats(), InstalledClient(version: release, status: .value(3), database: .value(8)))
        XCTAssertEqual(commands(), ["--version", "--version", "status --json"])
        db.exec("PRAGMA user_version=9")
        try fake(version: "print('suprowire 3.4.0')", "print('{\"schema\":4,\"anything\":1}')")
        XCTAssertEqual(try formats(), InstalledClient(version: ClientVersion(AppVersion(3, 4, 0)), status: .value(4),
                                                      database: .value(9)))
        try fake("sys.exit(1)")
        XCTAssertEqual(try formats()?.status, .unreadable)
        try fake("print('{\"schema\":\"3\"}')")
        XCTAssertEqual(try formats()?.status, .unreadable)
        chmod(root, 0o755)
        XCTAssertEqual(try formats()?.database, .unreadable)
        chmod(root, 0o700)

        // An older client is asked for its version and for nothing else.
        _ = commands()
        try fake(version: "print('suprowire 2.4.2')", "sys.exit('never reached')")
        XCTAssertEqual(try formats(), InstalledClient(version: ClientVersion(AppVersion(2, 4, 2)), status: .unreadable,
                                                      database: .unreadable))
        XCTAssertEqual(commands(), ["--version"])
        try fake(version: "print('something else')", "sys.exit('never reached')")
        XCTAssertThrowsError(try formats()) { XCTAssertEqual($0 as? UpdateError, UpdateError("client_unknown")) }
        // Without a chat or a client there is nothing to read.
        try fake("sys.exit('never reached')")
        _ = commands()
        unlink(environment.database)
        XCTAssertEqual(try formats(), InstalledClient(version: release, status: .absent, database: .absent))
        XCTAssertEqual(commands(), ["--version"])
        unlink(root + "/suprowire")
        XCTAssertNil(try formats())
    }

    func testOverlappingOrganizationsDoNotMergeOrBlockOtherNamespaces() throws {
        db.exec("INSERT INTO accounts VALUES ('shop', 'https://two.test');")
        var rows: [[String: Any]] = ["https://one.test", "https://two.test"].map {
            ["agent": ME, "server": $0, "client": "codex", "current": false, "project": "demo"]
        }
        rows.append(["agent": "alice/studio/code", "state": "online"])
        try fake("assert sys.argv[1:] == ['status', '--json']; print(\(py(dumps(overview(rows)))))")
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
        try fake("print(\(py(dumps(overview(rows)))))")
        let status = try wire.status()
        XCTAssertEqual(status.ambiguous, ["shop"])
        XCTAssertEqual(status.agents, [])
    }

    func testOverlapIsSeparateFromUnavailableAccountsAndHidesServerDetails() throws {
        db.exec("""
            INSERT INTO accounts VALUES ('shop', 'https://two.test'),
                ('default', 'https://one.test'), ('default', 'https://two.test'),
                ('<img src=x>', 'https://one.test'), ('<img src=x>', 'https://two.test');
            """)
        try fake("print('{\"schema\":3,\"chats\":[],\"unavailable_accounts\":1}')")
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
        rows.append(["agent": "alice/shop/codex-0123456789", "state": "offline"])
        try fake("print(\(py(dumps(overview(rows)))))")
        let agents = try wire.status().agents
        XCTAssertEqual(agents.map(\.creationType), ["manual", "generated", nil, nil, nil, nil])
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
        XCTAssertEqual(code { try wire.client.client(["status", "--json"], timeout: 0.25) }, "timeout")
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
        XCTAssertEqual(result.presence, [:])  // The server reported no state.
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
        let origins = Origins(values: [.text("shop"): .text("https://one.test")])
        wire.snapshotHook = { _ in (summary, mains, origins, [:]) }
        wire.remoteContactsHook = { _, _ in (Contacts(), false, 0) }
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
        let rows: [[String: Any]] = [["agent": ME, "state": "ready", "current": false, "client": "codex", "project": "demo"]]
        let receipt: [String: Any] = ["source": ME, "message": ["sender": ME, "recipient": TARGET, "id": mid]]
        let report: [String: Any] = ["message_id": mid, "recipient": TARGET, "delivered_at": "2026-01-02T03:04:05+00:00"]
        try fake("""
            args = sys.argv[1:]
            if args == ["status", "--json"]:
                print(\(py(dumps(overview(rows)))))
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

    func testDesktopSendDistinguishesPreflightRefusalsFromUncertainWrites() throws {
        let errors: [Int: String] = [20: "sender_unavailable", 21: "quota", 22: "read_only", 23: "permission",
                                     24: "recipient", 25: "rejected", 26: "check_failed", 1: "uncertain",
                                     27: "receiver_upgrade", 28: "uncertain", 0: "uncertain"]
        try fake("""
            if sys.argv[3] == 'contacts':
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
        respond([overview([row]), IDENTITY, with(REMOTE, ["hidden": 1, "contacts": contacts])])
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
            respond([overview([row]), IDENTITY, with(REMOTE, fields)])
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
        _ = always(overview(rows))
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

    func testRemoteSendRechecksContactAndOrganizationBeforeWrite() throws {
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
        respond([overview([row]), IDENTITY])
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
        for (source, author) in [(ME, ME), (ME, "alice/studio/reply"), ("alice/shop/other", "alice/studio/reply"),
                                 (ME, "bob/studio/reply"), (ME, TARGET),
                                 (ME, "alice/shop/other"), ("alice/shop/other", ME)] {
            let result: [String: Any] = ["source": source, "message": ["sender": author, "recipient": TARGET, "id": mid]]
            wire.screenshotHook = { _ in image }
            let queue = Responses([dumps(REMOTE), dumps(result)])
            let calls = Calls()
            wire.client.clientHook = { args, body, timeout in
                calls.add(args, timeout, body)
                return json(queue.next())
            }
            let outcome = code { try wire.send(ref, to: TARGET, key: key, body: [], screenshot: "shot") }
            if source == ME && author == ME {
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
