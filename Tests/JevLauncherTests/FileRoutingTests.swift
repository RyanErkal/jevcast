import LauncherCore
import XCTest
@testable import JevLauncher

/// Return never sends text to the web before local results answer, and commands come before file words.
@MainActor final class FileRoutingTests: XCTestCase {
    private var suites: [String] = []
    override func tearDown() {
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        super.tearDown()
    }

    private func makeModel(files: HeldFiles? = nil, folders: [String] = ["/test"], board: FakePasteboard? = nil) -> LauncherModel {
        let suite = "FileRoutingTests." + UUID().uuidString
        suites.append(suite)
        let preferences = Preferences(defaults: UserDefaults(suiteName: suite)!)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = folders
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false), files: files ?? HeldFiles(),
                                  keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: board ?? FakePasteboard(), frontmost: { nil }))
        for kind in SourceQuery.Kind.allCases { model.sources[kind] = FakeSource() }
        model.begin()
        return model
    }

    // MARK: Web fallback

    func testReturnDoesNothingUntilTheFileLookupAnswers() async throws {
        let files = HeldFiles()
        let model = makeModel(files: files); defer { model.end() }
        var closes = 0
        model.onClose = { _ in closes += 1 }
        model.updateQuery("zzqx wvvy", typed: true)
        XCTAssertTrue(model.results.contains { $0.id == "web" }, "The web row stays in the list.")
        guard model.selected == nil else { return XCTFail("Web search was selected before the lookup answered.") }
        XCTAssertEqual(model.loadingStatus, "Searching files…")
        model.execute()
        XCTAssertEqual(closes, 0)
        XCTAssertNil(model.message)

        try await until { files.completion != nil }
        model.rebuild()
        XCTAssertNil(model.selected, "A background rebuild does not end the wait.")
        files.completion?([FileEntry(path: "/test/zzqx wvvy.pdf", name: "zzqx wvvy.pdf")])
        XCTAssertEqual(model.selected?.id, "file:/test/zzqx wvvy.pdf")
        XCTAssertFalse(model.isAwaitingFiles)
    }

    func testNoMatchOrAnErrorBringsWebSearchBack() async throws {
        let files = HeldFiles()
        let model = makeModel(files: files); defer { model.end() }
        model.updateQuery("zzqx wvvy", typed: true)
        XCTAssertNil(model.selected)
        try await until { files.completion != nil }
        files.onStatus?("File search could not start.")
        files.completion?([])
        XCTAssertEqual(model.selected?.id, "web")
        XCTAssertNil(model.loadingStatus)
    }

    func testWithoutSearchFoldersWebSearchIsReadyAtOnce() {
        let model = makeModel(folders: []); defer { model.end() }
        model.updateQuery("zzqx wvvy", typed: true)
        XCTAssertEqual(model.selected?.id, "web")
    }

    func testThePersonCanPickWebSearchDuringTheLookup() async throws {
        let files = HeldFiles()
        let model = makeModel(files: files); defer { model.end() }
        model.updateQuery("zzqx wvvy", typed: true)
        model.moveSelection(1)
        XCTAssertEqual(model.selected?.id, "web")
        try await until { files.completion != nil }
        files.completion?([FileEntry(path: "/test/zzqx wvvy.pdf", name: "zzqx wvvy.pdf")])
        XCTAssertEqual(model.selected?.id, "web", "A late file does not replace the pick.")
    }

    func testExplicitWebActionsDoNotWait() {
        let model = makeModel(); defer { model.end() }
        for (query, id) in [("example.com", "url"), ("gh swift ui", "quicklink:gh"), ("search github for swift ui", "quicklink:gh")] {
            model.updateQuery(query, typed: true)
            XCTAssertEqual(model.selected?.id, id, query)
            XCTAssertFalse(model.isAwaitingFiles, query)
        }
    }

    func testABareFilenameIsALookupNotAWebsite() {
        let model = makeModel(); defer { model.end() }
        for name in ["zzqx.pdf", "zzqx.mpeg", "zzqx.docx", "zzqx.ipynb"] {
            model.updateQuery(name, typed: true)
            XCTAssertTrue(model.isAwaitingFiles, name)
            XCTAssertFalse(model.results.contains { $0.id == "url" }, name)
            XCTAssertNotEqual(model.selected?.id, "web", name)
        }
    }

    func testAnOldAnswerDoesNotEndTheWaitOfANewQuery() async throws {
        let files = HeldFiles()
        let model = makeModel(files: files); defer { model.end() }
        model.updateQuery("zzqx wvvy", typed: true)
        try await until { files.completion != nil }
        let old = files.completion
        model.updateQuery("zzqx wvvyz", typed: true)
        old?([])
        XCTAssertTrue(model.isAwaitingFiles)
        XCTAssertNil(model.selected)
    }

    func testADroppedLookupRunsAgain() async throws {
        let files = HeldFiles()
        let model = makeModel(files: files); defer { model.end() }
        model.updateQuery("zzqx wvvy", typed: true)
        try await until { files.searches == 1 }
        model.revision = UUID()
        files.completion?([])
        XCTAssertNil(model.selected)
        model.rebuild()
        try await until { files.searches == 2 }
        files.completion?([])
        XCTAssertEqual(model.selected?.id, "web")
    }

    func testASourceThatStillLoadsIsNotSentToTheWeb() async throws {
        let model = makeModel(); defer { model.end() }
        model.updateQuery("contact zzqx", typed: true)
        XCTAssertNotEqual(model.selected?.id, "web")
        try await until { model.selected?.id == "fake:1" }
    }

    // MARK: Commands before file words

    func testSiteKeywordsKeepTheirSearchText() {
        let model = makeModel(); defer { model.end() }
        for (query, title) in [("gh list issues", "Search GitHub for list issues"), ("gh find files", "Search GitHub for find files"),
                               ("yt latest images", "Search YouTube for latest images"), ("search github for list views", "Search GitHub for list views"),
                               ("gh api/users", "Search GitHub for api/users"), ("gh list desktop", "Search GitHub for list desktop")] {
            model.updateQuery(query, typed: true)
            XCTAssertFalse(model.isFileSearch, query)
            XCTAssertEqual(model.selected?.title, title, query)
        }
    }

    func testCommandsAndSourcesComeBeforeListAndFind() {
        let model = makeModel(); defer { model.end() }
        for query in ["timer list", "list timers"] {
            model.updateQuery(query, typed: true)
            XCTAssertFalse(model.isFileSearch, query)
            XCTAssertFalse(model.usesMixedResults(), query + " shows only timers")
        }
        let sources: [(String, SourceQuery.Kind)] = [("list my reminders", .reminders), ("todo list", .reminders),
                                                     ("list events today", .calendar), ("contacts list", .contacts)]
        for (query, kind) in sources {
            model.updateQuery(query, typed: true)
            XCTAssertFalse(model.isFileSearch, query)
            XCTAssertEqual(model.sourceQuery?.kind, kind, query)
        }
        for (query, id) in [("show hidden files", "command:show-hidden-files"), ("remind me to find the file", "create:reminder"),
                            ("timer 10 min list ideas", "timer")] {
            model.updateQuery(query, typed: true)
            XCTAssertEqual(model.selected?.id, id, query)
        }
        model.updateQuery("clip images", typed: true)
        XCTAssertTrue(model.isClipboardSearch)
    }

    func testSavedCommandsComeBeforeFileWords() {
        let model = makeModel(); defer { model.end() }
        model.preferences.customCommands = [CustomCommand(name: "List folders", command: "true"), CustomCommand(name: "Open repo", command: "open ~/Dev/{input}")]
        model.updateQuery("list folders", typed: true)
        XCTAssertEqual(model.selected?.title, "List folders")
        model.updateQuery("open repo list", typed: true)
        XCTAssertEqual(model.selected?.title, "Open repo: list")
    }

    func testPathsGoOnlyToTheMatchingSavedCommand() {
        let model = makeModel(); defer { model.end() }
        let open = CustomCommand(name: "Open repo", command: "open {input}")
        let github = CustomCommand(name: "gh", command: "open {input}")
        model.preferences.customCommands = [open, github]
        model.preferences.jevEnabled = true
        for (prefix, command, path) in [("open repo", open, "/tmp/project"), ("OPEN REPO", open, "/opt/Work  Notes"),
                                        ("gh", github, "~/Dev/Private"), ("gh", github, #"report in "/tmp/Private Projects""#)] {
            model.updateQuery("\(prefix) \(path)", typed: true)
            XCTAssertFalse(model.isFileSearch)
            XCTAssertFalse(model.usesMixedResults())
            XCTAssertNil(model.aiWork)
            XCTAssertEqual(model.results.count, 1)
            guard case .custom(let selected, let input) = model.selected?.action else { return XCTFail("Expected a saved command") }
            XCTAssertEqual(selected, command)
            XCTAssertEqual(input, path)
        }
        model.preferences.customCommands = []
        model.rebuild()
        XCTAssertTrue(model.results.isEmpty)
        model.updateQuery("gh /tmp/project", typed: true)
        XCTAssertTrue(model.isFileSearch)
        model.updateQuery("gh issues", typed: true)
        XCTAssertEqual(model.selected?.id, "quicklink:gh")
    }

    func testClipboardSearchFiltersByPath() async {
        let board = FakePasteboard()
        let model = makeModel(board: board); defer { model.end() }
        board.copy("/tmp/project"); model.clipboard.poll(); await model.clipboard.settle()
        board.copy("/tmp/other"); model.clipboard.poll(); await model.clipboard.settle()
        for prefix in ["clip", "clips", "clipboard"] {
            model.updateQuery("\(prefix) /tmp/project", typed: true)
            XCTAssertTrue(model.isClipboardSearch)
            XCTAssertFalse(model.isFileSearch)
            XCTAssertEqual(model.results.map(\.title), ["/tmp/project"])
        }
    }

    func testGenuineFileSearchesStayOnThisMac() {
        let model = makeModel(); defer { model.end() }
        for query in ["find invoice", "list invoices", "pdfs in downloads", "recent downloads", "files modified today", "find github notes",
                      "calendar pdf", "mail folder", "reminders in documents", "gh notes in downloads", "maps kind:pdf", "gh ~/Dev/notes.txt",
                      #"gh report in "/tmp/Private Projects""#, "gh report from /tmp/Private", #"yt report within "/opt/Work Notes""#,
                      #"search github for report in:"/tmp/Private Projects""#,
                      "find todo list", "~/Documents/timer list.txt", "kind:unknown mail"] {
            model.updateQuery(query, typed: true)
            XCTAssertTrue(model.isFileSearch, query)
            XCTAssertFalse(model.results.contains { $0.id == "web" || $0.id.hasPrefix("quicklink:") }, query)
            XCTAssertNil(model.sourceQuery, query)
        }
    }

    func testSiteSearchesWithLocalPathsActuallySearchFiles() async throws {
        let files = HeldFiles()
        let model = makeModel(files: files); defer { model.end() }
        for (query, terms) in [("gh /tmp/notes.md", "/tmp/notes.md"), (#"gh "/opt/Work Notes""#, #""/opt/Work Notes""#),
                               ("gh /api/users", "/api/users"), ("yt report in /private/Work", "report in /private/Work"),
                               (#"search GitHub for "/Other/Two  Spaces""#, #""/Other/Two  Spaces""#),
                               ("look up /test/notes.md on github", "/test/notes.md")] {
            files.completion = nil
            model.updateQuery(query, typed: true)
            XCTAssertTrue(model.isFileSearch, query)
            XCTAssertTrue(model.results.isEmpty, query)
            try await until { files.completion != nil }
            XCTAssertEqual(files.lastQuery, terms, query)
            files.onStatus?("No matching files")
            files.completion?([])
            XCTAssertFalse(model.isSearchingFiles, query)
            XCTAssertTrue(model.results.isEmpty, query)
            XCTAssertNil(model.selected, query)
        }
    }

    func testAListWordAfterASourceIsNotAFilter() {
        XCTAssertEqual(SourceQuery.parse("todo list"), SourceQuery(kind: .reminders, filter: ""))
        XCTAssertEqual(SourceQuery.parse("reminders shopping list")?.filter, "shopping list")
        XCTAssertNil(SourceQuery.parse("list"))
    }
}

@MainActor private final class HeldFiles: FileSearching {
    var onStatus: ((String) -> Void)?
    var searches = 0
    var lastQuery: String?
    var completion: (([FileEntry]) -> Void)?
    func stop() {}
    func search(_ text: String, folders: [String], completion: @escaping ([FileEntry]) -> Void) {
        searches += 1
        lastQuery = text
        self.completion = completion
    }
}
