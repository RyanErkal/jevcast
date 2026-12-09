import LauncherCore
import XCTest
@testable import JevLauncher

final class LauncherHardeningTests: XCTestCase {
    func testDirectURLRejectsFilenamesAndAcceptsWebURLs() {
        for filename in ["App.swift", "package.json", "report.pdf", "README.md", "notes.txt", "deploy.sh", "photo.png"] {
            XCTAssertNil(LauncherModel.directURL(filename), "\(filename) must not be treated as a URL.")
        }
        XCTAssertEqual(LauncherModel.directURL("example.com")?.absoluteString, "https://example.com")
        XCTAssertEqual(LauncherModel.directURL("github.com/RyanErkal/jevcast")?.absoluteString, "https://github.com/RyanErkal/jevcast")
        XCTAssertEqual(LauncherModel.directURL("https://package.json")?.absoluteString, "https://package.json")
        XCTAssertEqual(LauncherModel.directURL("www.example.md")?.absoluteString, "https://www.example.md")
    }

    func testTwoLetterSubsequenceNoiseIsDroppedWhileValidMatchesStay() {
        XCTAssertNil(SearchRanking.score(query: "sa", title: "Restart Finder"))
        XCTAssertNil(SearchRanking.score(query: "sa", title: "Show Hidden Files"))
        XCTAssertEqual(SearchRanking.score(query: "sa", title: "Safari"), 0.90)
        XCTAssertEqual(SearchRanking.score(query: "gc", title: "Google Chrome"), 0.55)
        XCTAssertNotNil(SearchRanking.score(query: "ch", title: "Launchpad"), "Contiguous 2-letter substring still matches.")
        XCTAssertNotNil(SearchRanking.score(query: "gre", title: "Google Chrome"), "3-letter subsequence still matches.")
    }

    func testCustomCommandScriptQuotingHandlesBareAndQuotedPlaceholders() async throws {
        XCTAssertEqual(CommandRunner.script(for: "open ~/Dev/{input}"), #"open ~/Dev/"$1""#)
        XCTAssertEqual(CommandRunner.script(for: #"echo "{input}""#), #"echo "$1""#)
        XCTAssertEqual(CommandRunner.script(for: "echo '{input}'"), #"echo "$1""#)

        let doubleQuoted = CustomCommand(name: "Echo", command: #"printf '%s' "{input}""#, output: .copy)
        let singleQuoted = CustomCommand(name: "EchoSingle", command: "printf '%s' '{input}'", output: .copy)
        let spaced = "hello   world; echo nope"
        let out1 = try await CommandRunner.run(doubleQuoted, input: spaced)
        let out2 = try await CommandRunner.run(singleQuoted, input: spaced)
        XCTAssertEqual(out1, spaced)
        XCTAssertEqual(out2, spaced)
    }

    func testCommandRunnerTimeoutEscalatesToSIGKILL() async {
        let start = Date()
        do {
            _ = try await CommandRunner.capture(["/bin/sh", "-c", "trap '' TERM; sleep 10"], timeout: 0.2)
            XCTFail("Expected timeout failure.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("took too long"))
            XCTAssertLessThan(Date().timeIntervalSince(start), 3.0, "SIGKILL escalation should end a SIGTERM-ignoring process promptly.")
        }
    }

    @MainActor func testMixedFileSearchSkipsClearLocalAnswers() async throws {
        let suite = "LauncherHardeningTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = []
        let files = CountingFileSearch()
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  files: files, clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        model.begin(); defer { model.end() }

        model.updateQuery("12 * 8", typed: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(files.calls, 0, "Calculator answers should not trigger Spotlight.")

        model.updateQuery("example.com", typed: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(files.calls, 0, "Direct URLs should not trigger Spotlight.")

        model.updateQuery("invoice", typed: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(files.calls, 1, "Unmatched 3+ letter queries should still search files.")
    }

    @MainActor func testReplyCachePrunesExpiredAndCapsSize() {
        let suite = "LauncherHardeningTests.Cache." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        let now = Date()
        let expired = now.addingTimeInterval(-(LauncherModel.replyLifetime + 10))
        for i in 0..<50 { model.replyCache["old-\(i)"] = ("id-\(i)", expired) }
        for i in 0..<(LauncherModel.replyCacheLimit + 25) {
            model.cacheReply("id-\(i)", for: "new-\(i)", now: now.addingTimeInterval(Double(i) * 0.001))
        }
        XCTAssertLessThanOrEqual(model.replyCache.count, LauncherModel.replyCacheLimit)
        XCTAssertNil(model.replyCache["old-0"], "Expired entries should be evicted.")
    }

    @MainActor func testPortTaskCancelsWhenQueryChanges() {
        let suite = "LauncherHardeningTests.Ports." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        model.begin(); defer { model.end() }

        model.updateQuery("port 3000", typed: true)
        XCTAssertNotNil(model.portTask)
        model.updateQuery("safari", typed: true)
        XCTAssertNil(model.portTask)
    }
}

@MainActor
private final class CountingFileSearch: FileSearching {
    var onStatus: ((String) -> Void)?
    var calls = 0
    func stop() {}
    func search(_ text: String, folders: [String], completion: @escaping ([FileEntry]) -> Void) {
        calls += 1
        completion([])
    }
}
