import XCTest
@testable import JevLauncher

final class UpdateInstallerTests: XCTestCase {
    private var folder: URL!
    private var endpoints: [URL] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("jevcast-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() {
        endpoints.forEach(MockURLProtocol.removeHandler)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testOnlyThisRepositorysReleaseFileIsOffered() throws {
        func archive(_ name: String, _ url: String) throws -> URL? {
            let json = #"{"tag_name":"v2.0.0","html_url":"https://github.com/o/r","assets":[{"name":"\#(name)","browser_download_url":"\#(url)"}]}"#
            return try UpdateService.parse(Data(json.utf8)).archive
        }
        let good = "https://github.com/RyanErkal/jevcast/releases/download/v2.0.0/Jevcast.zip"
        XCTAssertEqual(try archive("Jevcast.zip", good)?.absoluteString, good)
        XCTAssertNil(try archive("Jevcast.dmg", good))
        XCTAssertNil(try archive("Jevcast.zip", "https://github.com/other/jevcast/releases/download/v2.0.0/Jevcast.zip"))
        XCTAssertNil(try archive("Jevcast.zip", "https://example.com/RyanErkal/jevcast/releases/download/v2.0.0/Jevcast.zip"))
        XCTAssertNil(try archive("Jevcast.zip", "http://github.com/RyanErkal/jevcast/releases/download/v2.0.0/Jevcast.zip"))
    }

    func testRedirectsStayOnGitHub() {
        XCTAssertTrue(GitHubRedirects.allows(URL(string: "https://release-assets.githubusercontent.com/x")))
        XCTAssertFalse(GitHubRedirects.allows(URL(string: "http://release-assets.githubusercontent.com/x")))
        XCTAssertFalse(GitHubRedirects.allows(URL(string: "https://evilgithubusercontent.com/x")))
        XCTAssertFalse(GitHubRedirects.allows(URL(string: "https://github.com.example.com/x")))
    }

    func testDownloadsUnpacksAndReplacesTheApp() async throws {
        let app = try makeApp("installed", version: "1.0.0")
        let release = try makeRelease(version: "2.0.0", contains: "2.0.0")
        let staged = try await UpdateInstaller.prepare(release, replacing: app, session: session, check: { _ in })
        XCTAssertEqual(version(app), "1.0.0", "Nothing changes before the app quits.")

        var old: String?
        try UpdateInstaller.replace(app, running: "1.0.0", with: staged, check: { _ in }) { old = self.version($0) }
        XCTAssertEqual(version(app), "2.0.0")
        XCTAssertEqual(old, "1.0.0")
        try? FileManager.default.removeItem(at: staged.app.deletingLastPathComponent())
    }

    func testAWaitingUpdateIsCheckedAgainBeforeTheSwap() async throws {
        let app = try makeApp("installed", version: "1.0.0")
        let release = try makeRelease(version: "2.0.0", contains: "2.0.0")
        let update = try await UpdateInstaller.prepare(release, replacing: app, session: session, check: { _ in })
        addTeardownBlock { try? FileManager.default.removeItem(at: update.app.deletingLastPathComponent()) }
        let changed = UpdateInstallError.appChanged(app.deletingLastPathComponent().path)

        XCTAssertThrowsError(try UpdateInstaller.replace(app, running: "1.0.0", with: update, discard: { _ in }), "Not signed any more.") {
            XCTAssertEqual($0 as? UpdateInstallError, .notSignedByJevcast)
        }
        XCTAssertThrowsError(try UpdateInstaller.replace(app, running: "0.9.0", with: update, check: { _ in }, discard: { _ in })) {
            XCTAssertEqual($0 as? UpdateInstallError, changed)
        }
        // The same version, installed again by hand. The old folder stays, so its file number is not reused.
        try FileManager.default.moveItem(at: app, to: folder.appendingPathComponent("before.app"))
        _ = try makeApp("installed", version: "1.0.0")
        XCTAssertThrowsError(try UpdateInstaller.replace(app, running: "1.0.0", with: update, check: { _ in }, discard: { _ in })) {
            XCTAssertEqual($0 as? UpdateInstallError, changed)
        }
        XCTAssertEqual(version(app), "1.0.0")
        XCTAssertEqual(version(update.app), "2.0.0")
    }

    func testAReadOnlyFolderCannotUpdate() throws {
        let app = try makeApp("installed", version: "1.0.0")
        XCTAssertTrue(UpdateInstaller.isWritable(app))
        let parent = app.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent) }
        XCTAssertFalse(UpdateInstaller.isWritable(app))
    }

    func testRefusesAnAppWithoutTheReleaseSignature() async throws {
        let app = try makeApp("installed", version: "1.0.0")
        let release = try makeRelease(version: "2.0.0", contains: "2.0.0")
        await assertThrows(.notSignedByJevcast) { _ = try await UpdateInstaller.prepare(release, replacing: app, session: self.session) }
        // A valid Apple signature is not enough.
        XCTAssertThrowsError(try UpdateInstaller.check(URL(fileURLWithPath: "/System/Applications/Calculator.app")))
    }

    func testRefusesAnotherVersionAndAFailedDownload() async throws {
        let app = try makeApp("installed", version: "1.0.0")
        let wrong = try makeRelease(version: "2.0.0", contains: "0.9.0")
        await assertThrows(.wrongVersion("0.9.0")) {
            _ = try await UpdateInstaller.prepare(wrong, replacing: app, session: self.session, check: { _ in })
        }
        let missing = try makeRelease(version: "2.0.0", contains: "2.0.0", status: 404)
        await assertThrows(.requestFailed(statusCode: 404)) {
            _ = try await UpdateInstaller.prepare(missing, replacing: app, session: self.session, check: { _ in })
        }
        XCTAssertEqual(version(app), "1.0.0")
    }

    @MainActor func testAClickInstallsAtQuitAndACancelledQuitWaits() async throws {
        let log = Log()
        let checker = try makeChecker(log, supported: true)
        await checker.check()
        XCTAssertEqual(checker.actionTitle, "Update to 2.0.0 and Restart")
        guard let release = checker.available else { return XCTFail("No update found") }

        checker.update()
        checker.update()
        XCTAssertTrue(checker.isInstalling)
        await settle(checker)
        XCTAssertEqual(log.entries, ["prepare 2.0.0", "quit"])
        checker.quitCancelled()
        XCTAssertEqual(checker.actionTitle, "Restart to Update to 2.0.0")
        await checker.check()
        XCTAssertEqual(checker.state, .ready(release), "A new check keeps the waiting update.")

        checker.finishQuit()
        XCTAssertEqual(log.entries, ["prepare 2.0.0", "quit", "replace"], "An ordinary quit installs without reopening.")
    }

    @MainActor func testUpdateReopensAndAFailureKeepsTheUpdate() async throws {
        let log = Log()
        let checker = try makeChecker(log, supported: true)
        await checker.check()
        checker.update()
        await settle(checker)
        checker.finishQuit()
        XCTAssertEqual(log.entries, ["prepare 2.0.0", "quit", "replace", "reopen"])

        let failing = Log()
        let broken = try makeChecker(failing, supported: true, failure: .notSignedByJevcast)
        await broken.check()
        let release = try XCTUnwrap(broken.available)
        broken.update()
        await settle(broken)
        XCTAssertEqual(broken.state, .available(release))
        XCTAssertEqual(failing.entries, ["prepare 2.0.0", "report"])
        broken.finishQuit()
        XCTAssertEqual(failing.entries.count, 2, "Nothing is replaced.")
    }

    @MainActor func testACopySignedBySomeoneElseOpensTheReleasePage() async throws {
        let checker = try makeChecker(Log(), supported: false)
        await checker.check()
        XCTAssertEqual(checker.actionTitle, "Open 2.0.0 Release Page")
    }

    // MARK: Fixtures

    private var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeApp(_ place: String, version: String) throws -> URL {
        let app = folder.appendingPathComponent(place).appendingPathComponent("Jevcast.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try XCTUnwrap(["CFBundleShortVersionString": version] as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    private func version(_ app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    private func makeRelease(version: String, contains: String, status: Int = 200) throws -> AppRelease {
        let id = UUID().uuidString
        let app = try makeApp(id, version: contains)
        let zip = folder.appendingPathComponent(id + ".zip")
        let ditto = try Process.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-c", "-k", "--keepParent", app.path, zip.path])
        ditto.waitUntilExit()
        let data = try Data(contentsOf: zip)
        let url = URL(string: "https://mock.local/\(id)/Jevcast.zip")!
        MockURLProtocol.setHandler({ _ in (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, data) }, for: url)
        endpoints.append(url)
        return AppRelease(version: version, page: url, archive: url)
    }

    @MainActor private func makeChecker(_ log: Log, supported: Bool, failure: UpdateInstallError? = nil) throws -> UpdateChecker {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let endpoint = URL(string: "https://mock.local/\(UUID().uuidString)/latest")!
        let json = #"{"tag_name":"v2.0.0","html_url":"https://github.com/o/r","assets":[{"name":"Jevcast.zip","browser_download_url":"https://github.com/RyanErkal/jevcast/releases/download/v2.0.0/Jevcast.zip"}]}"#
        MockURLProtocol.setHandler({ _ in (HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8)) }, for: endpoint)
        endpoints.append(endpoint)
        let installer = UpdateInstaller(
            isSupported: { supported },
            prepare: { release in
                log.add("prepare " + release.version)
                if let failure { throw failure }
                return StagedUpdate(app: URL(fileURLWithPath: "/nonexistent/Jevcast.app"), version: release.version, replaces: [])
            },
            quit: { log.add("quit") }, replace: { _ in log.add("replace") }, reopen: { log.add("reopen") },
            report: { _, _ in log.add("report") })
        return UpdateChecker(preferences: Preferences(defaults: defaults), service: UpdateService(session: session, endpoint: endpoint),
                             installer: installer, currentVersion: "1.0.0")
    }

    /// Waits for a clicked update to finish its download.
    @MainActor private func settle(_ checker: UpdateChecker) async {
        for _ in 0..<500 where checker.isInstalling { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(checker.isInstalling)
    }

    private func assertThrows(_ expected: UpdateInstallError, _ body: () async throws -> Void, line: UInt = #line) async {
        do { try await body(); XCTFail("Expected an error", line: line) } catch { XCTAssertEqual(error as? UpdateInstallError, expected, line: line) }
    }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var entries: [String] { lock.withLock { lines } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
}
