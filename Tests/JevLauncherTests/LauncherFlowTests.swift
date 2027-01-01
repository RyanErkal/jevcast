import AppKit
import Combine
import XCTest
import LauncherCore
@testable import JevLauncher

final class LauncherFlowTests: XCTestCase {
    @MainActor private func withModel(board: FakePasteboard? = nil, _ body: (LauncherModel) -> Void) {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false
        preferences.jevEnabled = false
        preferences.fileFolders = []
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: board ?? FakePasteboard()))
        model.begin()
        defer { model.end() }
        body(model)
    }
    @MainActor private func makeModel(jev: JevChoosing, files: FileSearching? = nil, board: FakePasteboard? = nil) -> (LauncherModel, Preferences, UserDefaults, String) {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = true; preferences.jevLayered = false; preferences.fileFolders = []
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false), files: files ?? InstantFileSearch(),
                                  jev: jev, keys: JevKeyCache(key: "test-key"), clipboard: ClipboardHistory(pasteboard: board ?? FakePasteboard()))
        return (model, preferences, defaults, suite)
    }
    @MainActor func testJevReplyPromotesChosenWindowAction() async throws {
        let jev = HeldJev()
        let (model, _, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("make it huge please", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        let id = try XCTUnwrap(jev.candidates.first { $0.title == WindowAction.maximize.title }?.id)
        XCTAssertFalse(id.contains("window:"), "Candidate IDs are opaque.")
        jev.reply(id)
        try await waitUntil { model.selected?.id == "window:maximize" }
        XCTAssertEqual(model.results.first?.id, "window:maximize")
        XCTAssertEqual(model.aiStatus, "Jev matched")
    }
    @MainActor func testStaleJevReplyCannotPromote() async throws {
        let jev = HeldJev()
        let (model, _, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("make it huge please", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        let id = try XCTUnwrap(jev.candidates.first { $0.title == WindowAction.maximize.title }?.id)
        jev.onChoose = nil
        model.updateQuery("left half", typed: true)
        jev.reply(id)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.selected?.id, "window:left-half")
        XCTAssertNotEqual(model.aiStatus, "Jev matched")
    }
    @MainActor func testJevErrorsMapToStatus() async throws {
        let jev = HeldJev()
        let (model, _, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("make it huge please", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        jev.fail(JevServiceError.requestFailed(statusCode: 429))
        try await waitUntil { model.aiStatus == "Jev rate limited" }
    }
    @MainActor func testJevCandidatesCarryNoPaths() async throws {
        let jev = HeldJev()
        let files = InstantFileSearch()
        files.entries = [FileEntry(path: "/Users/someone/Private/huge-plan.txt", name: "huge-plan.txt")]
        let (model, _, defaults, suite) = makeModel(jev: jev, files: files)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("make it huge please", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        XCTAssertTrue(jev.candidates.contains { $0.title == "huge-plan.txt" })
        XCTAssertFalse(jev.candidates.contains { ($0.id + $0.title + $0.detail).contains("/") })
        jev.reply(nil)
    }
    @MainActor func testFileSubtitleShowsFolderButKeepsFullPath() async throws {
        let files = InstantFileSearch()
        let path = NSHomeDirectory() + "/Downloads/invoice.pdf"
        files.entries = [FileEntry(path: path, name: "invoice.pdf")]
        let (model, preferences, defaults, suite) = makeModel(jev: HeldJev(), files: files)
        defer { defaults.removePersistentDomain(forName: suite) }
        preferences.jevEnabled = false
        model.begin(); defer { model.end() }
        model.updateQuery("find file invoice", typed: true)
        try await waitUntil { model.results.contains { $0.id == "file:" + path } }
        let row = try XCTUnwrap(model.results.first { $0.id == "file:" + path })
        XCTAssertEqual(row.detail, "~/Downloads")
        XCTAssertEqual(row.path, path)
    }
    @MainActor func testShortMixedQueriesSkipSpotlight() async throws {
        let files = InstantFileSearch()
        let (model, preferences, defaults, suite) = makeModel(jev: HeldJev(), files: files)
        defer { defaults.removePersistentDomain(forName: suite) }
        preferences.jevEnabled = false
        model.begin(); defer { model.end() }
        model.updateQuery("ab", typed: true)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(files.searches, 0)
        model.updateQuery("abc", typed: true)
        try await waitUntil { files.searches == 1 }
    }
    @MainActor func testQuicklinkRows() {
        withModel { model in
            model.updateQuery("gh swift ui", typed: true)
            XCTAssertEqual(model.selected?.id, "quicklink:gh")
            XCTAssertEqual(model.selected?.title, "Search GitHub for swift ui")
            model.updateQuery("gh", typed: true)
            XCTAssertEqual(model.selected?.id, "quicklink:gh")
            XCTAssertEqual(model.selected?.title, "Search GitHub")
        }
    }
    @MainActor func testBareKeywordGoesBelowAnItemWithThatExactName() async throws {
        let jev = HeldJev()
        let (model, preferences, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        preferences.customCommands = [CustomCommand(name: "Maps", command: "true")]
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        asked.isInverted = true
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("maps", typed: true)
        XCTAssertEqual(model.selected?.title, "Maps", "An item named Maps comes first.")
        let ids = model.results.map(\.id)
        let keyword = try XCTUnwrap(ids.firstIndex(of: "quicklink:maps"))
        let command = try XCTUnwrap(ids.firstIndex { $0.hasPrefix("custom:") })
        XCTAssertLessThan(command, keyword)
        model.updateQuery("gh", typed: true)
        XCTAssertEqual(model.selected?.id, "quicklink:gh", "With no exact name, the keyword stays first.")
        await fulfillment(of: [asked], timeout: 0.8)
    }
    @MainActor func testClipboardModeListsAndFiltersEntries() async {
        let board = FakePasteboard()
        let (model, _, defaults, suite) = makeModel(jev: HeldJev(), board: board)
        defer { defaults.removePersistentDomain(forName: suite) }
        board.copy("first note"); model.clipboard.poll(); await model.clipboard.settle()
        board.copy("second invoice"); model.clipboard.poll(); await model.clipboard.settle()
        model.begin(); defer { model.end() }
        model.updateQuery("clip", typed: true)
        XCTAssertEqual(model.results.map(\.title), ["second invoice", "first note"])
        model.updateQuery("clip note", typed: true)
        XCTAssertEqual(model.results.map(\.title), ["first note"])
        XCTAssertTrue(model.isClipboardSearch)
    }
    @MainActor func testUseBoostReordersCloseMatchesButNotExactOnes() {
        withModel { model in
            model.updateQuery("third", typed: true)
            let ids = model.results.prefix(3).map(\.id)
            let last = try? XCTUnwrap(ids.last)
            for _ in 0..<30 { model.preferences.record(last!, query: "third") }
            model.rebuild()
            XCTAssertEqual(model.selected?.id, last)
            model.updateQuery("left half", typed: true)
            for _ in 0..<30 { model.preferences.record("window:left-two-thirds", query: "left half") }
            model.rebuild()
            XCTAssertEqual(model.selected?.id, "window:left-half")
        }
    }
    @MainActor func testCalculatorAndWebAreNotRemembered() {
        let board = FakePasteboard()
        withModel(board: board) { model in
            model.updateQuery("2+2", typed: true)
            model.execute()
            XCTAssertTrue(model.preferences.frecency.records.isEmpty)
            XCTAssertTrue(model.preferences.recentIDs.isEmpty)
        }
        XCTAssertEqual(board.text, "4", "The answer goes to the launcher's clipboard.")
    }
    @MainActor func testMessageNoticeWinsAndVoiceErrorLeavesFooter() {
        withModel { model in
            model.message = "Boom"
            XCTAssertEqual(model.notice?.tone, .warning)
            XCTAssertEqual(model.notice?.text, "Boom")
            model.message = nil
            XCTAssertNotEqual(model.notice?.tone, .warning)
        }
    }
    @MainActor func testSpokenUpdateRanksCurrentActionAndTypingReplacesIt() {
        withModel { model in
            model.updateQuery("left half", typed: false)
            XCTAssertEqual(model.selected?.id, "window:left-half")
            model.updateQuery("right third", typed: true)
            XCTAssertEqual(model.selected?.id, "window:right-third")
            XCTAssertFalse(model.speech.isListening)
        }
    }
    @MainActor func testLateTranscriptCannotChangeClosedSession() {
        withModel { model in
            model.updateQuery("left half", typed: false)
            model.end()
            model.speech.onTranscript?("right half")
            XCTAssertEqual(model.query, "left half")
        }
    }
    @MainActor func testManualSelectionSurvivesBackgroundRebuild() {
        withModel { model in
            model.updateQuery("half", typed: true)
            model.moveSelection(1)
            let selected = model.selectedID
            model.rebuild()
            XCTAssertEqual(model.selectedID, selected)
            model.updateQuery("right third", typed: true)
            XCTAssertEqual(model.selected?.id, "window:right-third")
        }
    }
    @MainActor func testDuplicateTranscriptPreservesSelection() {
        withModel { model in
            model.updateQuery("half", typed: false)
            model.moveSelection(1)
            let selected = model.selectedID
            model.speech.onTranscript?("half")
            XCTAssertEqual(model.selectedID, selected)
        }
    }
    @MainActor func testTypingDoesNotPublishIdleSpeechChanges() {
        withModel { model in
            var changes = 0
            let observation = model.speech.objectWillChange.sink { changes += 1 }
            defer { observation.cancel() }
            model.updateSearchField("s", composing: true)
            XCTAssertFalse(model.acceptsSpeech)
            for text in ["s", "sa", "saf", "sa", ""] {
                model.updateSearchField(text, composing: false)
                XCTAssertEqual(model.query, text)
            }
            XCTAssertEqual(changes, 0)
        }
    }
    @MainActor func testTypingWinsOverLateSpeech() {
        withModel { model in
            model.updateQuery("left half", typed: false)
            model.updateQuery("right third", typed: true)
            model.speech.onTranscript?("left half again")
            XCTAssertEqual(model.query, "right third")
        }
    }
    @MainActor func testExplicitFileSearchCannotExecuteOldWindowOrWebResult() {
        withModel { model in
            model.updateQuery("left half", typed: true)
            XCTAssertNotNil(model.selected)
            model.updateQuery("kind:pdf in:downloads", typed: true)
            XCTAssertTrue(model.isFileSearch)
            XCTAssertNil(model.selected)
            XCTAssertTrue(model.results.isEmpty)
        }
    }
    @MainActor func testInvalidFileFilterStaysInFileMode() {
        withModel { model in
            model.updateQuery("kind:unknown invoices", typed: true)
            XCTAssertTrue(model.isFileSearch)
            XCTAssertFalse(model.results.contains { $0.id == "web" })
            XCTAssertFalse(model.fileStatus.isEmpty)
        }
    }
    @MainActor func testIrrelevantAndUnchangedContextDoNotRepublishResults() {
        withModel { model in
            model.updateQuery("th", typed: true)
            var publishes = 0
            let subscription = model.$rows.dropFirst().sink { _ in publishes += 1 }
            defer { subscription.cancel() }
            let context = FrontContext.files(["/test/document.txt"])
            model.acceptContext(nil)
            model.acceptContext(context)
            XCTAssertEqual(publishes, 0)
            model.updateQuery("this", typed: true)
            XCTAssertTrue(model.results.contains { $0.id == "this:copy-paths" })
            model.acceptContext(context)
            model.acceptContext(nil)
            XCTAssertEqual(publishes, 1)
            model.acceptContext(.files(["/test/changed.txt"]))
            XCTAssertEqual(publishes, 2)
            model.answers = ["42"]
            for query in ["timers", "answers", "emoji smile", "/settings", "$library", "clip text", "kind:pdf"] {
                model.updateQuery(query, typed: true)
                let before = publishes
                model.acceptContext(.files(["/test/" + query]))
                XCTAssertEqual(publishes, before, query)
            }
        }
    }

    @MainActor func testOldFilesRemainVisibleButCannotExecuteWhileSearchUpdates() async throws {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false
        let files = HeldFileSearch()
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false), files: files)
        model.begin()
        defer { model.end() }
        model.updateQuery("find file alpha", typed: true)
        let firstSearch = expectation(description: "first file request")
        files.onSearch = { firstSearch.fulfill() }
        await fulfillment(of: [firstSearch], timeout: 2)
        let oldCompletion = try XCTUnwrap(files.completion)
        var publishes = 0
        let subscription = model.$rows.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }
        oldCompletion([])
        XCTAssertEqual(publishes, 0)
        let alpha = FileEntry(path: "/test/alpha.txt", name: "alpha.txt")
        oldCompletion([alpha])
        oldCompletion([alpha])
        XCTAssertEqual(publishes, 1)
        XCTAssertEqual(model.selected?.title, "alpha.txt")
        model.updateQuery("find file beta", typed: true)
        XCTAssertEqual(model.results.first?.title, "alpha.txt")
        XCTAssertFalse(model.results.first?.isCurrent ?? true)
        XCTAssertNil(model.selected)
        model.select("file:/test/alpha.txt")
        XCTAssertNil(model.selected)
        // An old callback cannot publish under the new text.
        oldCompletion([FileEntry(path: "/test/wrong.txt", name: "wrong.txt")])
        XCTAssertFalse(model.results.contains { $0.title == "wrong.txt" })
        let secondSearch = expectation(description: "second file request")
        files.onSearch = { secondSearch.fulfill() }
        await fulfillment(of: [secondSearch], timeout: 2)
        files.completion?([FileEntry(path: "/test/beta.txt", name: "beta.txt")])
        XCTAssertEqual(model.selected?.title, "beta.txt")
        XCTAssertTrue(model.results.allSatisfy(\.isCurrent))
    }
    @MainActor func testEmptyQueryWithoutHistoryCollapsesToSearchBar() {
        withModel { model in
            model.preferences.voiceEnabled = true
            model.rebuild()
            XCTAssertTrue(model.rows.isEmpty)
            XCTAssertTrue(model.results.isEmpty)
            XCTAssertTrue(model.isCollapsed)
            XCTAssertNil(model.selected)
            XCTAssertNil(model.notice, "Voice setup belongs to Settings, not the launcher.")
            XCTAssertNil(model.primaryActionTitle)
        }
    }
    @MainActor func testEmptyQueryShowsOnlyTheSearchBar() {
        withModel { model in
            let preferences = model.preferences
            preferences.record("window:left-half", query: "left")
            preferences.favourites = ["window:left-half"]
            model.rebuild()
            XCTAssertTrue(model.rows.isEmpty, "No favourites or recent items under an empty query.")
            XCTAssertTrue(model.isCollapsed)
        }
    }
    @MainActor func testMixedSearchGroupsTopHitFirstAndCapsFiles() async throws {
        let files = InstantFileSearch()
        files.entries = (1...6).map { FileEntry(path: "/tmp/notes/third draft \($0).txt", name: "third draft \($0).txt") }
        let (model, preferences, defaults, suite) = makeModel(jev: HeldJev(), files: files)
        defer { defaults.removePersistentDomain(forName: suite) }
        preferences.jevEnabled = false
        model.begin(); defer { model.end() }
        model.updateQuery("third", typed: true)
        try await waitUntil { model.results.contains { $0.group == .files } }
        let top = try XCTUnwrap(model.results.first)
        XCTAssertEqual(model.selected?.id, top.id)
        XCTAssertEqual(model.rows.first?.id, "section:" + top.group.title, "The top hit's group comes first.")
        XCTAssertEqual(model.results.filter { $0.group == .files }.count, LauncherSections.mixedFileLimit)
        // Groups are contiguous, and each has one label.
        let groups = model.results.map(\.group).reduce(into: [LauncherGroup]()) { if $0.last != $1 { $0.append($1) } }
        XCTAssertEqual(groups.count, Set(groups).count)
        XCTAssertEqual(model.rows.filter { $0.result == nil }.count, groups.count)
        // Arrow keys move over results only, across group boundaries.
        for _ in 0..<model.results.count { model.moveSelection(1) }
        XCTAssertEqual(model.selected?.id, model.results.last?.id)
        model.updateQuery("find file third", typed: true)
        try await waitUntil { model.results.count == 6 }
        XCTAssertTrue(model.rows.allSatisfy { $0.result != nil }, "Files alone need no label.")
    }
    @MainActor func testPrimaryActionFollowsSelection() async throws {
        withModel { model in
            model.updateQuery("2+2", typed: true)
            XCTAssertEqual(model.primaryActionTitle, "Copy")
            model.updateQuery("left half", typed: true)
            XCTAssertEqual(model.primaryActionTitle, "Move Window")
            model.updateQuery("gh swift", typed: true)
            XCTAssertEqual(model.primaryActionTitle, "Search GitHub")
            model.updateQuery("example.com", typed: true)
            XCTAssertEqual(model.primaryActionTitle, "Open URL")
            model.updateQuery("zzqx wvvy", typed: true)
            XCTAssertEqual(model.selected?.id, "web")
            XCTAssertEqual(model.primaryActionTitle, "Search " + model.preferences.webEngine)
        }
        let files = InstantFileSearch()
        files.entries = [FileEntry(path: "/tmp/invoice.pdf", name: "invoice.pdf")]
        let (model, preferences, defaults, suite) = makeModel(jev: HeldJev(), files: files)
        defer { defaults.removePersistentDomain(forName: suite) }
        preferences.jevEnabled = false
        model.begin(); defer { model.end() }
        model.updateQuery("find file invoice", typed: true)
        try await waitUntil { model.selected != nil }
        XCTAssertEqual(model.primaryActionTitle, "Open File")
    }
    @MainActor func testSingleLineAccessories() {
        withModel { model in
            model.updateQuery("left half", typed: true)
            XCTAssertEqual(model.selected?.detail, model.targetName)
            XCTAssertEqual(model.selected?.isTwoLine, false)
            model.updateQuery("gh", typed: true)
            XCTAssertEqual(model.selected?.detail, "github.com")
            model.updateQuery("10 km in mi", typed: true)
            XCTAssertEqual(model.selected?.isTwoLine, true)
        }
        let app = AppEntry(path: "/Applications/Safari.app", name: "Safari", bundleID: nil)
        XCTAssertEqual(LauncherModel.appDetail(app, running: true), "Running")
        XCTAssertEqual(LauncherModel.appDetail(app, running: false), "")
    }
    func testFolderDetailKeepsTheLastTwoComponents() {
        let home = "/Users/test"
        XCTAssertEqual(LauncherModel.folderDetail(home + "/Downloads/invoice.pdf", home: home), "~/Downloads")
        XCTAssertEqual(LauncherModel.folderDetail(home + "/Projects/notes/a.md", home: home), "~/Projects/notes")
        XCTAssertEqual(LauncherModel.folderDetail(home + "/Projects/notes/scripts/dist/a.md", home: home), "…/scripts/dist")
        XCTAssertEqual(LauncherModel.folderDetail(home + "/a.md", home: home), "~")
        XCTAssertEqual(LauncherModel.folderDetail("/tmp/a.md", home: home), "/tmp")
        XCTAssertEqual(LauncherModel.folderDetail("/Volumes/Data/a/b/c.txt", home: home), "…/a/b")
        XCTAssertEqual(LauncherModel.folderDetail("/Users/tester/x/y/z.txt", home: home), "…/x/y", "A sibling home is not ~.")
    }
    @MainActor func testCalculatorAndURLDoNotNeedAI() {
        withModel { model in
            model.updateQuery("12 * (8 + 2)", typed: true)
            XCTAssertEqual(model.selected?.id, "calculator")
            XCTAssertEqual(model.selected?.title, "120")
            model.updateQuery("example.com", typed: true)
            XCTAssertEqual(model.selected?.id, "url")
            model.updateQuery("not a url", typed: true)
            XCTAssertFalse(model.results.contains { $0.id == "url" })
        }
    }
    /// One shared word ("2", "in") is not a reason to list a window action beside an answer.
    @MainActor func testAnswerDropsWeakMatchesButKeepsWindowWords() {
        withModel { model in
            model.updateQuery("12 * (8 + 2)", typed: true)
            XCTAssertEqual(model.results.map(\.id), ["calculator", "web"])
            model.updateQuery("10 km in mi", typed: true)
            XCTAssertEqual(model.results.first?.id, "calculator")
            XCTAssertFalse(model.results.contains { $0.id.hasPrefix("window:") })
            // Without an answer, word matches still list window actions.
            model.updateQuery("left", typed: true)
            XCTAssertTrue(model.results.contains { $0.id == "window:left-third" })
        }
    }
    @MainActor func testJevRunsOnShortSingleWordQueries() async throws {
        let jev = HeldJev()
        let (model, _, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("brow", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        jev.reply(nil)
    }
    @MainActor func testJevSkipsDefiniteAnswersAndPorts() async throws {
        let jev = HeldJev()
        let files = InstantFileSearch()
        let (model, _, defaults, suite) = makeModel(jev: jev, files: files)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        model.updateQuery("12 * (8 + 2)", typed: true)
        try await Task.sleep(nanoseconds: 450_000_000)
        let searchesBefore = files.searches
        model.updateQuery("port 3000", typed: true)
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(jev.candidates.isEmpty, "Sums and port lookups do not call Jev.")
        XCTAssertEqual(files.searches, searchesBefore, "Port lookups skip Spotlight.")
    }
    @MainActor func testExactMatchSkipsJev() async throws {
        let jev = HeldJev()
        let (model, _, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        model.updateQuery("left half", typed: true)
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(jev.candidates.isEmpty, "A whole-name match needs no Jev request.")
        XCTAssertEqual(model.selected?.id, "window:left-half")
    }
    @MainActor func testChosenAnswerIsRememberedAndSkipsJevNextTime() async throws {
        let jev = HeldJev()
        let (model, preferences, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin()
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("make it huge please", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        let id = try XCTUnwrap(jev.candidates.first { $0.title == WindowAction.maximize.title }?.id)
        jev.onChoose = nil
        jev.reply(id)
        try await waitUntil { model.selected?.id == "window:maximize" }
        XCTAssertTrue(model.selected?.detail.hasPrefix("Jev") == true, "The pick is marked.")
        XCTAssertEqual(model.selected?.help, "Picked by Jev. ⌘Z undoes.")
        XCTAssertNil(model.notice, "The row carries the mark; no strip.")
        // Choosing it teaches the Mac. Window moves need Accessibility, so tests teach it directly.
        model.learnFromExecution(try XCTUnwrap(model.selected))
        model.end()
        XCTAssertEqual(preferences.learned.lookup("make it huge"), "window:maximize")
        let calls = jev.candidates.count
        model.begin(); defer { model.end() }
        model.updateQuery("make it huge", typed: true)
        try await waitUntil { model.selected?.id == "window:maximize" }
        XCTAssertEqual(model.aiStatus, "Remembered")
        XCTAssertEqual(jev.candidates.count, calls, "No second request.")
        XCTAssertTrue(model.undoJevPick())
        XCTAssertNil(preferences.learned.lookup("make it huge"), "Undo forgets the answer.")
        XCTAssertNotEqual(model.results.first?.id, "window:maximize")
    }
    @MainActor func testJevRouteToFilesRewritesTheQuery() async throws {
        let jev = HeldJev()
        let files = InstantFileSearch()
        let (model, _, defaults, suite) = makeModel(jev: jev, files: files)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("photos from this week", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        let id = try XCTUnwrap(jev.candidates.first { $0.title == "Find files" }?.id)
        jev.reply(id)
        try await waitUntil { model.query == "find photos from this week" }
        XCTAssertTrue(model.isFileSearch)
    }
    @MainActor func testJevQuicklinkPickKeepsTheSearchText() async throws {
        let jev = HeldJev()
        let (model, _, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("github issues about swift ui", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        let id = try XCTUnwrap(jev.candidates.first { $0.title == "Search GitHub" }?.id)
        jev.reply(id)
        try await waitUntil { model.selected?.title == "Search GitHub for issues about swift ui" }
        XCTAssertEqual(model.selected?.id, "quicklink:gh")
    }
    @MainActor func testCustomCommandsReachJevByNameOnly() async throws {
        let jev = HeldJev()
        let (model, preferences, defaults, suite) = makeModel(jev: jev)
        defer { defaults.removePersistentDomain(forName: suite) }
        preferences.customCommands = [CustomCommand(name: "Deploy site", command: "cd ~/secret-project && ./deploy.sh")]
        model.begin(); defer { model.end() }
        let asked = expectation(description: "Jev asked")
        jev.onChoose = { asked.fulfill() }
        model.updateQuery("ship the website", typed: true)
        await fulfillment(of: [asked], timeout: 2)
        let candidates = jev.candidates
        let id = try XCTUnwrap(candidates.first { $0.title == "Deploy site" }?.id)
        XCTAssertFalse(candidates.contains { ($0.title + $0.detail).contains("secret") })
        XCTAssertTrue(candidates.contains { $0.title == "Stop the process on a port" })
        XCTAssertTrue(candidates.contains { $0.title == "Empty Trash" })
        XCTAssertLessThanOrEqual(candidates.count, LauncherModel.jevCandidateLimit)
        jev.reply(id)
        try await waitUntil { model.selected?.title == "Deploy site" }
    }
    @MainActor func testDisruptiveCommandsNeedASecondReturn() {
        withModel { model in
            model.updateQuery("empty trash", typed: true)
            XCTAssertEqual(model.selected?.id, "command:empty-trash")
            XCTAssertEqual(model.primaryActionTitle, "Run Command")
            model.execute()
            XCTAssertEqual(model.pendingConfirmID, "command:empty-trash")
            XCTAssertEqual(model.primaryActionTitle, "Confirm")
            XCTAssertTrue(model.notice?.text.contains("Press Return again") == true)
            model.moveSelection(1)
            XCTAssertNil(model.pendingConfirmID, "Moving the selection cancels the confirmation.")
            model.updateQuery("empty trash", typed: true)
            XCTAssertNil(model.pendingConfirmID)
        }
    }
    @MainActor func testLocalSmartRows() {
        withModel { model in
            model.updateQuery("5m tea", typed: true)
            XCTAssertEqual(model.selected?.title, "Start 5 min timer: tea")
            model.updateQuery("search github for swift ui", typed: true)
            XCTAssertEqual(model.selected?.title, "Search GitHub for swift ui")
            model.updateQuery(":tada", typed: true)
            XCTAssertEqual(model.selected?.title.hasPrefix("🎉"), true)
            XCTAssertTrue(model.results.allSatisfy { $0.id.hasPrefix("symbol:") }, "Emoji mode lists emoji only.")
            model.updateQuery("12 * 10", typed: true)
            model.execute()
        }
    }
    @MainActor func testCalculatorAnswerFeedsAns() {
        withModel { model in
            model.updateQuery("12 * 10", typed: true)
            model.execute()
            model.begin()
            model.updateQuery("ans / 4", typed: true)
            XCTAssertEqual(model.selected?.title, "30")
            model.updateQuery("history", typed: true)
            XCTAssertEqual(model.selected?.title, "120")
        }
    }
    @MainActor func testWorkflowConfirmationNamesEveryDisruptiveCommand() {
        withModel { model in
            let commands = SystemCommands.all.filter(\.confirm)
            let workflow = Workflow(name: "Shutdown", steps: commands.map { .init(kind: .command, value: $0.id) })
            let row = model.workflowRow(workflow, score: 0)
            XCTAssertTrue(row.needsConfirmation)
            for command in commands { XCTAssertTrue(model.confirmPhrase(row).contains(command.title)) }
            let safe = Workflow(name: "Pause", steps: [.init(kind: .wait, value: "1")])
            XCTAssertFalse(model.workflowRow(safe, score: 0).needsConfirmation)
        }
    }

    @MainActor func testCustomCommandInputAndSnippetsAndWorkflows() {
        let (model, preferences, defaults, suite) = makeModel(jev: HeldJev())
        defer { defaults.removePersistentDomain(forName: suite) }
        preferences.jevEnabled = false
        preferences.customCommands = [CustomCommand(name: "Open repo", command: "open ~/Dev/{input}")]
        preferences.snippets = [Snippet(name: "Sign off", text: "Thanks, {clipboard}")]
        preferences.workflows = [Workflow(name: "Coding", steps: [Workflow.Step(kind: .window, value: "left-half")])]
        model.begin(); defer { model.end() }
        model.updateQuery("open repo swift", typed: true)
        XCTAssertEqual(model.selected?.title, "Open repo: swift")
        guard case .custom(_, let input) = model.selected?.action else { return XCTFail("Expected a custom command") }
        XCTAssertEqual(input, "swift")
        model.updateQuery("sign off", typed: true)
        XCTAssertEqual(model.selected?.id.hasPrefix("snippet:"), true)
        model.updateQuery("coding", typed: true)
        XCTAssertEqual(model.selected?.id.hasPrefix("workflow:"), true)
        XCTAssertEqual(Snippet(name: "s", text: "a {clipboard}").expanded(clipboard: "b"), "a b")
    }
    @MainActor func testClipboardNewestFirstAndKinds() async {
        let board = FakePasteboard()
        let (model, _, defaults, suite) = makeModel(jev: HeldJev(), board: board)
        defer { defaults.removePersistentDomain(forName: suite) }
        for text in ["https://example.com/page", "#ff8800", "plain words"] {
            board.copy(text); model.clipboard.poll(); await model.clipboard.settle()
        }
        model.begin(); defer { model.end() }
        model.updateQuery("clip", typed: true)
        XCTAssertEqual(model.results.first?.title, "plain words", "Newest items come first.")
        model.updateQuery("clip colours", typed: true)
        XCTAssertEqual(model.results.map(\.title), ["#ff8800"])
        model.updateQuery("clip links", typed: true)
        XCTAssertEqual(model.results.map(\.title), ["https://example.com/page"])
    }
    @MainActor func testPortRowsStopWithBackspaceAndStayOpen() {
        var closed = false
        withModel { model in
            model.onClose = { _ in closed = true }
            model.updateQuery("port 65001", typed: true)
            // A process ID that does not exist, so stopping it fails safely.
            model.listeners = [ListeningPort(pid: 999_999, command: "node", port: 65001)]
            var details = ProcessSnapshot(pid: 999_999); details.uid = getuid(); details.executable = "/opt/homebrew/bin/node"
            details.arguments = "node server.js"; details.cpu = 2.5; details.residentKB = 51_200; details.uptime = 120
            model.portDetails = [999_999: details]
            model.rebuild()
            let row = try! XCTUnwrap(model.selected)
            XCTAssertEqual(row.title, "node  :65001")
            XCTAssertTrue(row.detail.contains("2.5% CPU · 50 MB · up 2 min"), row.detail)
            XCTAssertEqual(model.primaryActionTitle, "Open localhost:65001")
            XCTAssertTrue(model.notice?.text.contains("⌘⌫") == true, "Before a row is picked, ⌘⌫ stops.")
            model.select(row.id)
            XCTAssertTrue(model.notice?.text.contains("Press ⌫ to stop") == true)
            XCTAssertTrue(model.stopSelectedPort())
            XCTAssertEqual(model.pendingConfirmID, row.id, "The first ⌫ asks.")
            XCTAssertTrue(model.notice?.text.contains("Press ⌫ again") == true)
            model.stopSelectedPort()
            XCTAssertNil(model.pendingConfirmID)
            XCTAssertTrue(model.message?.contains("no longer running") == true, model.message ?? "")
            XCTAssertFalse(closed, "Stopping never closes the launcher.")
            // Another user's process explains instead of failing.
            details.uid = getuid() + 1
            model.portDetails = [999_999: details]; model.message = nil
            model.rebuild(); model.select(row.id)
            model.stopSelectedPort()
            XCTAssertTrue(model.message?.contains("sudo kill 999999") == true)
            XCTAssertNil(model.pendingConfirmID)
        }
    }
    @MainActor func testBuiltInCommandsMatchByAlias() {
        withModel { model in
            model.updateQuery("caffeinate", typed: true)
            XCTAssertEqual(model.selected?.id, "command:keep-awake")
            model.updateQuery("dark mode", typed: true)
            XCTAssertEqual(model.selected?.id, "command:dark-mode")
        }
    }
}

@MainActor private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { return XCTFail("Condition not met in time") }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Jev stand-in whose replies the test releases by hand.
private final class HeldJev: JevChoosing, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [CheckedContinuation<String?, Error>] = []
    private var lastCandidates: [JevCandidate] = []
    private var chooseHandler: (@Sendable () -> Void)?
    var onChoose: (@Sendable () -> Void)? {
        get { lock.withLock { chooseHandler } }
        set { lock.withLock { chooseHandler = newValue } }
    }
    var candidates: [JevCandidate] { lock.withLock { lastCandidates } }
    func choose(query: String, candidates: [JevCandidate], apiKey: String) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            let handler = lock.withLock { () -> (@Sendable () -> Void)? in
                pending.append(continuation); lastCandidates = candidates; return chooseHandler
            }
            handler?()
        }
    }
    func reply(_ id: String?) { next()?.resume(returning: id) }
    func fail(_ error: Error) { next()?.resume(throwing: error) }
    private func next() -> CheckedContinuation<String?, Error>? {
        lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
    }
}

@MainActor private final class InstantFileSearch: FileSearching {
    var onStatus: ((String) -> Void)?
    var entries: [FileEntry] = []
    var searches = 0
    func stop() {}
    func search(_ text: String, folders: [String], completion: @escaping ([FileEntry]) -> Void) {
        searches += 1
        completion(entries)
    }
}

@MainActor private final class HeldFileSearch: FileSearching {
    var onStatus: ((String) -> Void)?
    var onSearch: (() -> Void)?
    var completion: (([FileEntry]) -> Void)?
    func stop() {}
    func search(_ text: String, folders: [String], completion: @escaping ([FileEntry]) -> Void) {
        self.completion = completion
        onSearch?()
    }
}
