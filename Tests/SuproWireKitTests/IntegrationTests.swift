import Foundation
import XCTest
@testable import SuproWireKit

/// A port of the plugin's `tests/integration.py`: temporary accounts on a
/// loopback `suprowire-server` 3.0 or later. Never touches configured chats. Skips unless
/// `suprowire` and `suprowire-server` are on PATH or in `$SUPROWIRE_BIN_DIR`.
final class IntegrationTests: XCTestCase {
    var temp: TempDir!
    var root: String { temp.real }
    var env: [String: String] = [:]
    var servers: [Process] = []
    var url = ""
    var thread = ""
    var wire: Wire!

    static func locate(_ name: String) -> String? {
        let process = ProcessInfo.processInfo.environment
        var dirs: [String] = []
        if let dir = process["SUPROWIRE_BIN_DIR"], !dir.isEmpty { dirs.append(dir) }
        dirs += (process["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in dirs where access(dir + "/" + name, X_OK) == 0 {
            return URL(fileURLWithPath: dir + "/" + name).resolvingSymlinksInPath().path
        }
        return nil
    }

    override func setUpWithError() throws {
        guard let client = Self.locate("suprowire"), let server = Self.locate("suprowire-server") else {
            throw XCTSkip("Put suprowire and suprowire-server on PATH or set SUPROWIRE_BIN_DIR")
        }
        temp = TempDir()
        symlink(client, root + "/suprowire")
        symlink(server, root + "/suprowire-server")
        mkdir(root + "/tmp", 0o700)
        env = ["PATH": "\(root):/usr/bin:/bin", "HOME": root, "XDG_RUNTIME_DIR": root,
               "SUPROWIRE_STATE_DIR": root + "/state", "LC_ALL": "C.UTF-8", "TMPDIR": root + "/tmp"]
        wire = Wire(environment: Environment(variables: env, preferencesDirectory: root + "/preferences",
                                             temporaryDirectory: root + "/tmp"))
        url = try startServer()
        let invite = try execute(["suprowire-server", "bootstrap", "team", "alice", "--url", url])
        try cli("owner", ["internal", "enroll"], text: invite)
        try cli("owner", ["internal", "register", "code", "--out", "code", "--visibility", "shared"])
        try cli("owner", ["internal", "register", "review", "--out", "review"])
        try cli("owner", ["internal", "setup"])
        let link = try cli("owner", ["workspace", "invite", "bob"])["link"]!.string!
        try cli("bob", ["internal", "enroll"], text: link)
        try cli("bob", ["internal", "register", "qa", "--out", "qa", "--visibility", "shared"])
        try cli("bob", ["internal", "register", "private", "--out", "private"])
        thread = uuid4()
        try cli("code", ["connect"], extra: ["CODEX_THREAD_ID": thread])
    }

    override func tearDown() {
        for server in servers where server.isRunning { server.terminate() }
        servers = []
        temp = nil
    }

    func startServer(_ extra: [String: String] = [:]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: root + "/suprowire-server")
        process.arguments = ["serve", "--host", "127.0.0.1", "--port", "0"]
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = env.merging(extra) { $1 }
        let pipe = Pipe()
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        servers.append(process)
        var line = Data()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let byte = pipe.fileHandleForReading.readData(ofLength: 1)
            if byte.isEmpty || byte == Data([0x0a]) { break }
            line.append(byte)
        }
        let text = String(decoding: line, as: UTF8.self)
        guard text.hasPrefix("SuproWire listening on 127.0.0.1:") else {
            XCTFail("Server did not start: \(text)")
            throw XCTSkip("server")
        }
        return "http://" + text.split(separator: " ").last!
    }

    @discardableResult
    func execute(_ args: [String], text: String = "", extra: [String: String] = [:], check: Bool = true) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0].hasPrefix("/") ? args[0] : root + "/" + args[0])
        process.arguments = Array(args.dropFirst())
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = env.merging(extra) { $1 }
        let input = Pipe(), output = Pipe(), error = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error
        try process.run()
        input.fileHandleForWriting.write(Data(text.utf8))
        try input.fileHandleForWriting.close()
        let out = output.fileHandleForReading.readDataToEndOfFile()
        let err = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if check {
            XCTAssertEqual(process.terminationStatus, 0, String(decoding: err, as: UTF8.self))
        }
        return String(decoding: out, as: UTF8.self)
    }

    @discardableResult
    func cli(_ profile: String, _ args: [String], text: String = "", extra: [String: String] = [:]) throws -> JSONObject {
        let out = try execute(["suprowire", "--profile", profile] + args, text: text, extra: extra)
        return try JSON.parse(out).object ?? JSONObject()
    }

    func messages(_ profile: String) throws -> [JSONObject] {
        try cli(profile, ["inbox"])["messages"]?.array?.compactMap(\.object) ?? []
    }

    func schema() -> Int {
        TestDatabase(root + "/state/bindings.db").userVersion()
    }

    func testRoundTrip() throws {
        let rows = Dictionary(uniqueKeysWithValues: try wire.status().agents.map { ($0.agent, $0) })
        let main = rows["alice/team/code"]!
        XCTAssertTrue(main.local && main.sender)
        XCTAssertEqual(main.client, "codex")
        // No receiver runs here, so the client says what to do.
        XCTAssertTrue(Wire.states.contains(main.state), main.state)
        XCTAssertEqual(main.nextStep.isEmpty, main.state == "ready")
        let review = rows["alice/team/review"]!
        XCTAssertFalse(review.local || review.sender)
        XCTAssertEqual(review.state, "offline")
        XCTAssertEqual(review.nextStep, "")
        let sender = main.agent + "@" + main.pin
        let qa = "bob/team/qa"
        XCTAssertEqual(Set(try wire.contactList(sender)), ["alice/team/review", qa])
        XCTAssertNotEqual(code { try wire.send(sender, to: "bob/team/private", key: uuid4(), body: Array("hidden".utf8)) }, "ok")
        let stale = String(sender.dropLast()) + (sender.hasSuffix("0") ? "1" : "0")
        XCTAssertNotEqual(code { try wire.send(stale, to: qa, key: uuid4(), body: Array("stale".utf8)) }, "ok")
        XCTAssertEqual(try wire.directory().remembered, [:])

        let body = "Zkontroluj prosím #42\n<test> $(echo literal)"
        let key = uuid4()
        let mid = try wire.send(sender, to: qa, key: key, body: Array(body.utf8))
        XCTAssertEqual(try wire.directory().remembered, ["team": sender])
        XCTAssertEqual(try wire.send(sender, to: qa, key: key, body: Array(body.utf8)), mid)
        let inbox = try messages("qa")
        XCTAssertEqual(inbox.count, 1)
        XCTAssertEqual(inbox[0]["id"]?.string, mid)
        XCTAssertEqual(inbox[0]["body"]?.string, body)
        XCTAssertEqual(inbox[0]["sender"]?.string, main.agent)
        XCTAssertEqual(try messages("private").count, 0)
        XCTAssertEqual(try wire.delivery(sender, message: mid), "saved")
        try cli("qa", ["ack", mid])
        XCTAssertEqual(try wire.delivery(sender, message: mid), "read")
        try cli("qa", ["reply", inbox[0]["thread_id"]!.string!], text: "OK")
        XCTAssertEqual(try wire.delivery(sender, message: mid), "replied")
        XCTAssertEqual(try messages("code").first?["body"]?.string, "OK")

        let (token, _) = try wire.captures.reserve()
        try wire.captures.store(PIXEL, token: token)
        _ = try wire.send(sender, to: "alice/team/review", key: uuid4(), body: Array("Screenshot".utf8), screenshot: token)
        wire.captures.discard(token)
        let image = try messages("review").first!["attachments"]!.array!.first!.object!
        try cli("review", ["download", image["id"]!.string!, "--out", "result.png"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/result.png")), PIXEL)
    }

    func testDirectoryKeepsWorkspacesSeparate() throws {
        let invite = try execute(["suprowire-server", "bootstrap", "studio", "alice", "--url", url])
        try cli("studio", ["internal", "enroll"], text: invite)
        try cli("studio", ["internal", "register", "code", "--out", "studio-code"])
        try cli("studio", ["internal", "register", "review", "--out", "studio-review"])
        try cli("studio", ["internal", "setup"])
        try cli("studio-code", ["connect"], extra: ["CLAUDE_CODE_SESSION_ID": uuid4()])

        let status = try wire.status()
        let keys = Dictionary(uniqueKeysWithValues: status.agents.filter(\.sender).map { ($0.agent, $0.agent + "@" + $0.pin) })
        XCTAssertEqual(Set(keys.keys), ["alice/team/code", "alice/studio/code"])
        let directory = try wire.directory()
        XCTAssertFalse(directory.partial)
        XCTAssertEqual(directory.agents, status.agents)
        XCTAssertEqual(directory.unavailable, 0)
        XCTAssertEqual(Set(directory.routes.keys), Set(keys.values))
        XCTAssertEqual(Set(directory.routes[keys["alice/team/code"]!]!), ["alice/team/review", "bob/team/qa"])
        XCTAssertEqual(directory.routes[keys["alice/studio/code"]!], ["alice/studio/review"])
        XCTAssertEqual(directory.presence, ["alice/team/review": "offline", "bob/team/qa": "offline",
                                            "alice/studio/review": "offline"])

        // A missing sender profile must not suppress healthy routes or leak stale ones.
        unlink(root + "/studio-code")
        let partial = try wire.directory()
        XCTAssertTrue(partial.partial)
        let team = keys["alice/team/code"]!
        XCTAssertEqual(partial.routes, [team: directory.routes[team]!])
        XCTAssertNil(partial.presence["alice/studio/review"])
    }

    func testSameWorkspaceOnTwoServersBlocksStaleDraft() throws {
        XCTAssertEqual(schema(), 8)
        let before = try wire.directory()
        let sender = before.routes.keys.first!
        XCTAssertTrue(before.routes[sender]!.contains("bob/team/qa"))
        let other = ["SUPROWIRE_DB": root + "/other.sqlite3"]
        let second = try startServer(other)
        let invite = try execute(["suprowire-server", "bootstrap", "team", "alice", "--url", second], extra: other)
        try cli("other-owner", ["internal", "enroll"], text: invite)
        try cli("other-owner", ["internal", "register", "code", "--out", "other-code"])
        try cli("other-owner", ["internal", "setup"])
        let overlap = try wire.directory()
        XCTAssertEqual(overlap.ambiguous, ["team"])
        XCTAssertFalse(overlap.partial)
        XCTAssertEqual(overlap.agents, [])
        XCTAssertEqual(overlap.routes, [:])
        XCTAssertEqual(overlap.presence, [:])
        XCTAssertEqual(code { try wire.send(sender, to: "bob/team/qa", key: uuid4(), body: Array("stale draft".utf8)) },
                       "ambiguous")
        XCTAssertEqual(try messages("qa").count, 0)
    }

    func testTeammatePresenceFollowsRemoteReceiver() throws {
        let remote = ["SUPROWIRE_STATE_DIR": root + "/bob-state", "CLAUDE_CODE_SESSION_ID": uuid4()]
        try cli("bob", ["internal", "register", "remote", "--out", "remote", "--visibility", "shared"], extra: remote)
        try cli("remote", ["connect"], extra: remote)
        try cli("remote", ["computer", "--name", "Bob private PC"], extra: remote)

        func waitFor(_ expected: String) throws {
            let deadline = Date().addingTimeInterval(10)
            while true {
                let listing = try wire.directory()
                XCTAssertNil(listing.presence["bob/team/private"])
                XCTAssertFalse(listing.agents.contains { $0.agent == "bob/team/remote" })
                XCTAssertFalse(String(describing: listing).contains("Bob private PC"))
                let actual = listing.presence["bob/team/remote"]
                if actual == expected || Date() >= deadline {
                    XCTAssertEqual(actual, expected)
                    return
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        try waitFor("offline")
        let receiver = try monitor(remote)
        defer { if receiver.isRunning { receiver.terminate(); receiver.waitUntilExit() } }
        try waitFor("online")
        // A teammate's contact shows its client, never its computer.
        XCTAssertEqual(try wire.directory().labels, ["bob/team/remote": ContactLabel(client: "claude")])
        receiver.terminate()
        receiver.waitUntilExit()
        try waitFor("offline")
    }

    /// The receiver of an open Claude Code chat.
    func monitor(_ extra: [String: String]) throws -> Process {
        let receiver = Process()
        receiver.executableURL = URL(fileURLWithPath: root + "/suprowire")
        receiver.arguments = ["internal", "monitor"]
        receiver.currentDirectoryURL = URL(fileURLWithPath: root)
        receiver.environment = env.merging(extra) { $1 }
        receiver.standardInput = FileHandle.nullDevice
        receiver.standardOutput = FileHandle.nullDevice
        receiver.standardError = FileHandle.nullDevice
        try receiver.run()
        return receiver
    }

    func testLocalChatStatesAndActivityFollowTheClient() throws {
        let session = ["CLAUDE_CODE_SESSION_ID": uuid4()]
        try cli("review", ["connect"], extra: session)
        func review() throws -> StatusRow { try XCTUnwrap(try wire.status().agents.first { $0.agent == "alice/team/review" }) }
        func waitFor(_ expected: Set<String>, settled: (StatusRow) -> Bool = { _ in true }) throws -> StatusRow {
            let deadline = Date().addingTimeInterval(10)
            while true {
                let row = try review()
                if (expected.contains(row.state) && settled(row)) || Date() >= deadline {
                    XCTAssertTrue(expected.contains(row.state) && settled(row), "\(row)")
                    return row
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        let before = try review()
        XCTAssertTrue(before.local && before.sender)
        XCTAssertEqual(before.client, "claude")
        XCTAssertNotEqual(before.state, "ready")
        let receiver = try monitor(session)
        defer { if receiver.isRunning { receiver.terminate(); receiver.waitUntilExit() } }
        // The server can see the new receiver a moment before this computer
        // records it. Until then the row reads as online elsewhere, so wait
        // for a row whose next step matches its state.
        let open = try waitFor(["ready", "online", "needs_action"]) { $0.nextStep.isEmpty == ($0.state == "ready") }
        let pins = try wire.activity()
        XCTAssertTrue(Set(pins.keys).isSubset(of: Set(try wire.status().agents.filter(\.local).map(\.pin))), "\(pins)")

        let until = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        try cli("review", ["pause", "--until", until], extra: session)
        XCTAssertTrue(try waitFor(["paused"]).nextStep.contains("suprowire resume"))
        XCTAssertEqual(try wire.directory().agents.first { $0.agent == "alice/team/review" }?.state, "paused")
        try cli("review", ["resume"], extra: session)
        _ = try waitFor([open.state])
    }

    func testActivityOfAnotherComputerComesWithItsLifetime() throws {
        // The same owner's second computer.
        let lab = ["SUPROWIRE_STATE_DIR": root + "/lab-state", "CLAUDE_CODE_SESSION_ID": uuid4()]
        try cli("owner", ["internal", "setup"], extra: lab)
        try cli("owner", ["internal", "register", "lab", "--out", "lab"], extra: lab)
        try cli("lab", ["connect"], extra: lab)
        try cli("lab", ["computer", "--name", " Studio\nMac "], extra: lab)
        let receiver = try monitor(lab)
        defer { if receiver.isRunning { receiver.terminate(); receiver.waitUntilExit() } }
        let deadline = Date().addingTimeInterval(30)
        var found = try wire.directory()
        while found.activities?["alice/team/lab"] == nil && Date() < deadline {
            try execute(["suprowire", "internal", "desktop-activity", "working"], extra: lab)
            Thread.sleep(forTimeInterval: 0.5)
            found = try wire.directory()
        }
        XCTAssertEqual(found.activities?["alice/team/lab"], "working")
        let lifetime = try XCTUnwrap(found.validForMs?["alice/team/lab"])
        XCTAssertTrue((1...45_000).contains(lifetime), "\(lifetime)")
        let row = try XCTUnwrap(found.agents.first { $0.agent == "alice/team/lab" })
        XCTAssertFalse(row.local || row.sender)
        XCTAssertEqual(row.state, "online")
        // The owner also sees what runs the chat and where.
        XCTAssertEqual([row.client, row.computer], ["claude", "Studio Mac"])
        XCTAssertTrue(found.agents.filter(\.local).allSatisfy { $0.computer == nil })
        let book = Model.readDirectory(found)
        XCTAssertEqual(Model.detail(book.entries["alice/team/lab"]!.row), "Claude Code · Studio Mac")
    }

    func testThePairingCommandOfThePanelAddsASender() throws {
        // The panel shows the command for a workspace without a local chat.
        let chat = ["CLAUDE_CODE_SESSION_ID": uuid4()]
        let paired = try JSON.parse(try execute(["suprowire", "connect", "--workspace", "team", "--name", "panel"], extra: chat)).object!
        XCTAssertEqual(paired["agent"]?.string, "alice/team/panel")
        let row = try XCTUnwrap(try wire.status().agents.first { $0.agent == "alice/team/panel" })
        XCTAssertTrue(row.local && row.sender)
        XCTAssertEqual(row.client, "claude")
    }

    func testLocalAttentionOpensTheOriginalChatWithoutResolving() throws {
        XCTAssertEqual(try wire.attention(details: true), AttentionResult(count: 0, questions: []))

        // Never launch a real desktop application, notification or chat.
        for opener in ["xdg-open", "open"] {
            try "#!/bin/sh\nprintf \"%s\" \"$1\" >\"$HOME/destination\"\n".write(toFile: root + "/" + opener,
                                                                                  atomically: true, encoding: .utf8)
            chmod(root + "/" + opener, 0o700)
        }
        for notifier in ["notify-send", "osascript", "terminal-notifier"] {
            try "#!/bin/sh\n: >\"$HOME/notification\"\n".write(toFile: root + "/" + notifier, atomically: true, encoding: .utf8)
            chmod(root + "/" + notifier, 0o700)
        }
        let mcp = Process()
        mcp.executableURL = URL(fileURLWithPath: root + "/suprowire")
        mcp.arguments = ["internal", "mcp", "--paired", "codex"]
        mcp.currentDirectoryURL = URL(fileURLWithPath: root)
        mcp.environment = env.merging(["SUPROWIRE_DND": "1"]) { $1 }
        let input = Pipe(), output = Pipe()
        mcp.standardInput = input
        mcp.standardOutput = output
        mcp.standardError = FileHandle.nullDevice
        try mcp.run()
        defer { mcp.terminate(); mcp.waitUntilExit() }
        var buffer = Data()

        func call(_ method: String, _ params: [String: Any], _ id: Int?) throws {
            var message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
            if let id { message["id"] = id }
            input.fileHandleForWriting.write(Data((dumps(message) + "\n").utf8))
            guard let id else { return }
            while !buffer.contains(0x0a) {
                let chunk = output.fileHandleForReading.availableData
                XCTAssertFalse(chunk.isEmpty, "MCP closed")
                if chunk.isEmpty { return }
                buffer.append(chunk)
            }
            let end = buffer.firstIndex(of: 0x0a)!
            let line = buffer[..<end]
            buffer.removeSubrange(...end)
            let response = try JSON.parse(Data(line)).object!
            XCTAssertEqual(response["id"], .int(Int64(id)))
            XCTAssertNotNil(response["result"])
            XCTAssertNotEqual(response["result"]?["isError"], .bool(true))
        }

        try call("initialize", ["protocolVersion": "2025-11-25"], 1)
        try call("notifications/initialized", [:], nil)
        var ask: [String: Any] = ["_meta": ["threadId": thread], "name": "suprowire_ask_user",
                                  "arguments": ["question": "Keep the draft?"]]
        try call("tools/call", ask, 2)
        try call("tools/call", ask, 3)
        XCTAssertEqual(try wire.attention(details: false), AttentionResult(count: 1, questions: []))
        let listed = try wire.attention(details: true).questions
        XCTAssertEqual(listed.count, 1)
        let row = listed[0]
        XCTAssertEqual(row.question, "Keep the draft?")
        XCTAssertEqual(row.agent, "alice/team/code")
        XCTAssertTrue(try wire.openQuestion(row.id))
        XCTAssertEqual(try String(contentsOfFile: root + "/destination", encoding: .utf8), "codex://threads/\(thread)")
        XCTAssertEqual(try wire.attention(details: true).questions, [row])
        try call("tools/call", ["_meta": ["threadId": thread], "name": "suprowire_questions",
                                "arguments": ["action": "resolve", "id": row.id]], 4)
        XCTAssertEqual(try wire.attention(details: true), AttentionResult(count: 0, questions: []))
        XCTAssertNotEqual(code { try wire.openQuestion(row.id) }, "ok")
        ask["arguments"] = ["question": "Private detail", "host_only": true]
        try call("tools/call", ask, 5)
        let hidden = try wire.attention(details: true).questions
        XCTAssertEqual(hidden.count, 1)
        XCTAssertFalse(hidden[0].question.contains("Private detail"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/notification"))
    }
}
