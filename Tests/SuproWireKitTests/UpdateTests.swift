import Foundation
import XCTest
@testable import SuproWireKit

/// The rules for updating the app, with a simulated GitHub and signature.
final class UpdateTests: XCTestCase {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The shape of GitHub's answer for a release made by `scripts/bundle.sh`.
    func answer(_ version: String, size: Int = 3, _ changes: [String: Any] = [:]) -> Data {
        let assets: [[String: Any]] = [
            ["name": "SHA256SUMS", "state": "uploaded", "size": 86, "browser_download_url": "https://evil.test/sums"],
            ["name": "SuproWire-\(version).zip", "state": "uploaded", "size": size,
             "browser_download_url": "https://evil.test/zip"],
        ]
        return Data(dumps(with(["tag_name": "v" + version, "draft": false, "prerelease": false, "assets": assets,
                                "html_url": "https://evil.test"], changes)).utf8)
    }

    func updateCode<T>(_ body: () throws -> T) -> String {
        do {
            _ = try body()
            return "ok"
        } catch {
            return UpdateError.code(error)
        }
    }

    // MARK: Versions

    func testVersionsAreComparedAsNumbers() {
        let ordered = ["0.9.9", "1.0.0", "1.0.9", "1.0.10", "1.1.0", "1.10.0", "2.0.0"]
        XCTAssertEqual(ordered.shuffled().compactMap { AppVersion($0) }.sorted().map(\.description), ordered)
        for bad in ["", "1", "1.0", "1.0.0.0", "1.0.0-rc.1", "v1.0.0", "1..0", "1.0.", "01.0.0", "1.0.+1", "1.0.-1",
                    " 1.0.0", "1.0.0\n", "1.0.123456", "１.0.0", "1.0.0/../../x"] {
            XCTAssertNil(AppVersion(bad), bad)
        }
    }

    // MARK: Release

    func testALatestReleaseIsReadFromItsTag() throws {
        let release = try Release.parse(answer("1.2.3", size: 1_252_093))
        XCTAssertEqual(release, Release(version: AppVersion(1, 2, 3), size: 1_252_093))
        // URLs never come from the answer.
        let base = "https://github.com/supronivelo/macos-suprowire/releases"
        XCTAssertEqual(release.zip.absoluteString, base + "/download/v1.2.3/SuproWire-1.2.3.zip")
        XCTAssertEqual(release.sums.absoluteString, base + "/download/v1.2.3/SHA256SUMS")
        XCTAssertEqual(release.page.absoluteString, base + "/tag/v1.2.3")
        for url in [release.zip, release.sums, release.page, Release.latest, Release.page] {
            XCTAssertTrue(Release.allows(url), url.absoluteString)
        }
    }

    func testOnlyACompleteStableReleaseCounts() {
        let sums: [String: Any] = ["name": "SHA256SUMS", "state": "uploaded", "size": 86]
        let zip: [String: Any] = ["name": "SuproWire-1.2.3.zip", "state": "uploaded", "size": 3]
        let cases: [[String: Any]] = [
            ["draft": true], ["prerelease": true], ["prerelease": NSNull()], ["tag_name": "1.2.3"],
            ["tag_name": "v1.2.3-rc.1"], ["tag_name": "v1.2.4"], ["tag_name": "v../../x"], ["assets": [Any]()],
            ["assets": [zip]], ["assets": [sums]], ["assets": [sums, zip, zip]], ["assets": NSNull()],
            ["assets": [sums, with(zip, ["state": "starter"])]], ["assets": [sums, with(zip, ["size": 0])]],
            ["assets": [sums, with(zip, ["size": Release.maxZip + 1])]], ["assets": [sums, with(zip, ["size": "3"])]],
        ]
        for changes in cases {
            XCTAssertEqual(updateCode { try Release.parse(answer("1.2.3", changes)) }, "incomplete", "\(changes)")
        }
        for text in ["", "[]", "{}", "<html>", "{\"message\":\"API rate limit exceeded\"}"] {
            XCTAssertEqual(updateCode { try Release.parse(Data(text.utf8)) }, "network", text)
        }
    }

    func testOnlyGitHubIsContacted() {
        for good in ["https://api.github.com/x", "https://github.com/x", "https://GitHub.com:443/x",
                     "https://release-assets.githubusercontent.com/x?sig=1", "https://objects.githubusercontent.com/x"] {
            XCTAssertTrue(Release.allows(URL(string: good)), good)
        }
        for bad in ["http://github.com/x", "https://github.com.evil.test/x", "https://evilgithub.com/x",
                    "https://githubusercontent.com.evil.test", "https://evilgithubusercontent.com/x",
                    "https://github.com:8443/x", "https://user@github.com/x", "https://gist.github.com/x",
                    "file:///etc/hosts", "https://127.0.0.1/x"] {
            XCTAssertFalse(Release.allows(URL(string: bad)), bad)
        }
        XCTAssertFalse(Release.allows(nil))
    }

    // MARK: Checksum

    func testTheChecksumOfTheZip() throws {
        let hash = "e732f148f9570fc57466e9a80b58d0bad257eeef7c1430f74850f4e062e594c8"
        let other = String(repeating: "0", count: 64)
        func find(_ text: String) -> String {
            (try? Checksums.find("SuproWire-1.0.0.zip", in: Data(text.utf8))) ?? "checksum"
        }
        for good in ["\(hash)  SuproWire-1.0.0.zip\n", "\(hash) *SuproWire-1.0.0.zip",
                     "\(other)  other.zip\r\n\(hash)  SuproWire-1.0.0.zip\r\n"] {
            XCTAssertEqual(find(good), hash, good)
        }
        for bad in ["", hash, "\(hash)  SuproWire-1.0.1.zip", "\(hash)  ./SuproWire-1.0.0.zip",
                    "\(hash.uppercased())  SuproWire-1.0.0.zip", "\(hash) SuproWire-1.0.0.zip",
                    "\(hash.dropFirst())  SuproWire-1.0.0.zip", "0\(hash)  SuproWire-1.0.0.zip",
                    // Two answers for one file are no answer.
                    "\(hash)  SuproWire-1.0.0.zip\n\(other)  SuproWire-1.0.0.zip"] {
            XCTAssertEqual(find(bad), "checksum", bad)
        }
        XCTAssertTrue(Checksums.matches(Data("abc".utf8),
                                        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        XCTAssertFalse(Checksums.matches(Data("abd".utf8),
                                         "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    }

    // MARK: Compatibility

    func testThePackageDeclaresWhatThisBuildReads() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("Packaging/Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(Compatibility(info: info), Compatibility.current)
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, BundleFacts.identifier)
        XCTAssertEqual(Client.minimumVersion, Compatibility.current.minimumClient)
        for key in [Compatibility.keys.client, Compatibility.keys.status, Compatibility.keys.database] {
            var partial = info
            partial[key] = nil
            XCTAssertNil(Compatibility(info: partial), key)
            partial[key] = ["3"]
            XCTAssertNil(Compatibility(info: partial), key)
        }
    }

    func testAReleaseHasToReadTheInstalledClient() {
        let next = Compatibility(minimumClient: AppVersion(3, 1, 0), statusSchemas: [3, 4], databaseSchemas: [8, 9])
        func check(_ version: ClientVersion, _ status: InstalledClient.Schema, _ database: InstalledClient.Schema) -> String {
            updateCode { try next.check(InstalledClient(version: version, status: status, database: database)) }
        }
        let client = ClientVersion(AppVersion(3, 1, 0))
        XCTAssertEqual(updateCode { try next.check(nil) }, "ok")
        XCTAssertEqual(check(client, .value(3), .value(8)), "ok")
        XCTAssertEqual(check(client, .value(4), .value(9)), "ok")
        XCTAssertEqual(check(client, .absent, .absent), "ok")
        XCTAssertEqual(check(ClientVersion(AppVersion(3, 0, 9)), .value(3), .value(8)), "client_old")
        XCTAssertEqual(check(ClientVersion(AppVersion(3, 1, 0), prerelease: true), .value(3), .value(8)), "client_old")
        XCTAssertEqual(check(ClientVersion(AppVersion(2, 4, 2)), .unreadable, .unreadable), "client_old")
        XCTAssertEqual(check(ClientVersion(AppVersion(4, 0, 0)), .value(5), .value(9)), "client_new")
        XCTAssertEqual(check(ClientVersion(AppVersion(4, 0, 0)), .value(4), .value(10)), "client_new")
        XCTAssertEqual(check(client, .unreadable, .value(8)), "client_unknown")
        XCTAssertEqual(check(client, .value(3), .unreadable), "client_unknown")
    }

    // MARK: Verification

    let zip = Data("abc".utf8)
    let good = BundleFacts(signed: true, team: "A2A543D72R", identifier: "com.supronivelo.suprowire.menu", notarized: true,
                           version: "1.2.0", minimumSystem: "13.0", compatibility: .current)
    let supported = InstalledClient(version: ClientVersion(AppVersion(3, 0, 0)), status: .value(3), database: .value(8))

    /// Every step of one update, recorded in order.
    func pipeline(installed: String = "1.1.0", latest: String = "1.2.0", hash: String? = nil, zip served: Data? = nil,
                  facts: BundleFacts? = nil, client: InstalledClient? = nil, system: [Int] = [15, 3, 1],
                  _ calls: Calls = Calls()) -> UpdatePipeline {
        let zip = self.zip, found = facts ?? good, reader = client ?? supported
        let sums = Data("\(hash ?? SHA256.hex(Array(zip)))  SuproWire-\(latest).zip\n".utf8)
        let github = answer(latest, size: zip.count)
        return UpdatePipeline(
            installed: AppVersion(installed)!, system: system,
            fetch: { url, limit in
                calls.add(["fetch", url.lastPathComponent, String(limit)])
                switch url.lastPathComponent {
                case "latest": return github
                case "SHA256SUMS": return sums
                default: return served ?? zip
                }
            },
            unpack: { data in calls.add(["unpack"]); XCTAssertEqual(data, zip); return "/staged/SuproWire.app" },
            inspect: { path in calls.add(["inspect", path]); return found },
            client: { calls.add(["client"]); return reader },
            discard: { path in calls.add(["discard", path]) })
    }

    func testAVerifiedReleaseIsPrepared() throws {
        let calls = Calls()
        let update = pipeline(calls)
        let release = try XCTUnwrap(update.newer())
        XCTAssertEqual(release.version, AppVersion(1, 2, 0))
        XCTAssertEqual(try update.prepare(release), "/staged/SuproWire.app")
        XCTAssertEqual(calls.all, [["fetch", "latest", "1048576"], ["fetch", "SHA256SUMS", "65536"],
                                   ["fetch", "SuproWire-1.2.0.zip", "3"], ["unpack"],
                                   ["inspect", "/staged/SuproWire.app"], ["client"]])
    }

    func testAnOlderOrEqualReleaseIsNeverDownloaded() throws {
        for latest in ["1.1.0", "1.0.9", "0.9.0"] {
            let calls = Calls()
            XCTAssertNil(try pipeline(latest: latest, calls).newer(), latest)
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testAChangedZipIsNeverUnpacked() throws {
        let release = Release(version: AppVersion(1, 2, 0), size: 3)
        for (hash, served) in [(String(repeating: "0", count: 64), zip), (nil, Data("abd".utf8)), (nil, Data("ab".utf8)),
                               (nil, Data())] as [(String?, Data)] {
            let calls = Calls()
            XCTAssertEqual(updateCode { try pipeline(hash: hash, zip: served, calls).prepare(release) }, "checksum")
            XCTAssertFalse(calls.all.contains(["unpack"]))
        }
    }

    func testEverySignatureRuleHasToHold() {
        let release = Release(version: AppVersion(1, 2, 0), size: 3)
        func refused(_ change: (inout BundleFacts) -> Void) -> String {
            var facts = good
            change(&facts)
            let calls = Calls()
            let result = updateCode { try pipeline(facts: facts, calls).prepare(release) }
            // Nothing that was refused stays on disk.
            XCTAssertEqual(calls.last, ["discard", "/staged/SuproWire.app"])
            return result
        }
        XCTAssertEqual(refused { $0.signed = false }, "signature")
        XCTAssertEqual(refused { $0.team = "Q6L2SF6YDW" }, "team")
        XCTAssertEqual(refused { $0.team = nil }, "team")
        XCTAssertEqual(refused { $0.identifier = "com.supronivelo.other" }, "identifier")
        XCTAssertEqual(refused { $0.notarized = false }, "notarization")
        XCTAssertEqual(refused { $0.compatibility = nil }, "undeclared")
        XCTAssertEqual(refused { $0.minimumSystem = "16.0" }, "system")
        XCTAssertEqual(refused { $0.minimumSystem = "15.3.2" }, "system")
        XCTAssertEqual(refused { $0.minimumSystem = nil }, "system")
    }

    /// An old build under a new name is a downgrade.
    func testTheSignedVersionCountsNotTheNameOfTheRelease() {
        for version in ["1.0.0", "1.1.0", "1.1.9", "1.3.0", "1.2", nil] {
            var facts = good
            facts.version = version
            let release = Release(version: AppVersion(1, 2, 0), size: 3)
            XCTAssertEqual(updateCode { try pipeline(facts: facts).prepare(release) }, "version", version ?? "nil")
        }
        // Even if the caller asks for an older release.
        var old = good
        old.version = "1.0.0"
        XCTAssertEqual(updateCode { try pipeline(latest: "1.0.0", facts: old)
            .prepare(Release(version: AppVersion(1, 0, 0), size: 3)) }, "version")
    }

    func testAnUnreadableClientStopsTheInstallation() {
        let release = Release(version: AppVersion(1, 2, 0), size: 3)
        let newer = InstalledClient(version: ClientVersion(AppVersion(4, 0, 0)), status: .value(4), database: .value(8))
        XCTAssertEqual(updateCode { try pipeline(client: newer).prepare(release) }, "client_new")
        // The client changed while the verified update was waiting.
        XCTAssertEqual(updateCode { try pipeline(client: newer).verify("/staged/SuproWire.app", release) }, "client_new")
        // The release that reads the new format repairs the app.
        var facts = good
        facts.compatibility = Compatibility(minimumClient: AppVersion(3, 0, 0), statusSchemas: [3, 4], databaseSchemas: [8])
        XCTAssertEqual(updateCode { try pipeline(facts: facts, client: newer).prepare(release) }, "ok")
    }

    func testOnlyAReleaseBuildReplacesItself() {
        XCTAssertTrue(good.isRelease)
        for change in [{ $0.signed = false }, { $0.team = nil }, { $0.team = "Q6L2SF6YDW" },
                       { $0.identifier = "other" }] as [(inout BundleFacts) -> Void] {
            var facts = good
            change(&facts)
            XCTAssertFalse(facts.isRelease)
        }
    }
}
