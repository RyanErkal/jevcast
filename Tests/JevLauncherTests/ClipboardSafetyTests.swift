import AppKit
import LauncherCore
import XCTest
@testable import JevLauncher

/// Private clipboard text, delayed pastes, and a saved history that cannot be opened.
/// Pasteboards are fakes, so no key is pressed and the user's clipboard is not touched.
@MainActor final class ClipboardSafetyTests: XCTestCase {
    private let app: pid_t = 424_242
    private let concealed = ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]
    private var folders: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        folders = []; suites = []
        super.tearDown()
    }

    private func tempFolder() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("JevClipSafetyTests-" + UUID().uuidString)
        folders.append(url)
        return url.appendingPathComponent("Clipboard")
    }

    private func makeHistory(_ board: FakePasteboard, folder: URL? = nil, persist: Bool = true,
                             source: @escaping () -> ClipSource? = { ClipSource(bundleID: "com.apple.Notes", name: "Notes") }) async -> ClipboardHistory {
        let history = ClipboardHistory(pasteboard: board, folder: folder, frontmost: source)
        history.canPaste = { true }
        history.frontPID = { [app] in app }
        var settings = ClipboardSettings()
        settings.ocr = false; settings.persist = persist
        history.apply(settings)
        await history.settle()
        return history
    }

    private func makeModel(_ board: FakePasteboard) -> LauncherModel {
        let suite = "JevLauncherTests." + UUID().uuidString
        suites.append(suite)
        let preferences = Preferences(defaults: UserDefaults(suiteName: suite)!)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = []
        preferences.snippets = [Snippet(name: "Sign off", text: "Thanks, {clipboard}"), Snippet(name: "Plain words", text: "Hello")]
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  keys: JevKeyCache(key: nil),
                                  clipboard: ClipboardHistory(pasteboard: board, frontmost: { ClipSource(bundleID: "com.apple.Notes", name: "Notes") }))
        model.clipboard.canPaste = { true }
        model.clipboard.frontPID = { [app] in app }
        var target: pid_t? = app
        model.clipboardPasteTarget = { target }
        model.onClose = { _ in target = nil }
        return model
    }

    private func waitForPaste() async throws { try await Task.sleep(nanoseconds: 400_000_000) }

    // MARK: Snippets

    func testSnippetRefusesMarkedClipboardAndChangesNothing() async throws {
        for type in ClipboardHistory.skippedTypes {
            let board = FakePasteboard(), model = makeModel(board)
            board.copy("hunter2", types: ["public.utf8-plain-text", type])
            let change = board.changeCount
            model.begin(); defer { model.end() }
            model.updateQuery("sign off", typed: true)
            XCTAssertEqual(model.selected?.id.hasPrefix("snippet:"), true)
            model.execute(paste: true)
            XCTAssertEqual(board.changeCount, change, type)
            XCTAssertEqual(board.text, "hunter2")
            let message = try XCTUnwrap(model.message)
            XCTAssertFalse(message.contains("hunter2"))
            XCTAssertNotNil(model.clipboardPasteTarget?(), "The launcher stays open.")
        }
        try await waitForPaste()
    }

    func testSnippetWithoutClipboardStillWorksOverASecret() {
        let board = FakePasteboard(), model = makeModel(board)
        board.copy("hunter2", types: concealed)
        model.begin(); defer { model.end() }
        model.updateQuery("plain words", typed: true)
        model.execute()
        XCTAssertEqual(board.text, "Hello")
    }

    func testSnippetRefusesACopyFromAnIgnoredAppUntilTheNextCopy() async throws {
        var source = ClipSource(bundleID: "com.bitwarden.desktop", name: "Bitwarden")
        let board = FakePasteboard(), history = await makeHistory(board, source: { source })
        board.copy("hunter2")
        XCTAssertThrowsError(try history.textForSnippet(), "Checked even before the next poll.")
        source = ClipSource(bundleID: "com.apple.Notes", name: "Notes")
        XCTAssertThrowsError(try history.textForSnippet())
        board.copy("dictated", types: ["public.utf8-plain-text", "org.nspasteboard.TransientType"]); history.poll()
        board.copy("hunter2"); history.ignoreChangeCount(board.changeCount)
        XCTAssertThrowsError(try history.textForSnippet())
        board.copy("ordinary")
        XCTAssertEqual(try history.textForSnippet(), "ordinary")
        await history.settle()
    }

    // MARK: Delayed paste

    func testPasteNeedsTheSameAppTheSameCopyAndPermission() async {
        let board = FakePasteboard(), history = await makeHistory(board)
        var pasted = await history.pasteSoon(history.copy("text"), to: app).value
        XCTAssertTrue(pasted)
        XCTAssertEqual(board.pastes, 1)

        pasted = await history.pasteSoon(history.copy("text"), to: nil).value
        XCTAssertFalse(pasted, "No known app.")
        pasted = await history.pasteSoon(history.copy("text"), to: getpid()).value
        XCTAssertFalse(pasted, "Never into Jevcast.")

        history.frontPID = { 7 }
        pasted = await history.pasteSoon(history.copy("text"), to: app).value
        XCTAssertFalse(pasted, "Another app is in front.")
        XCTAssertEqual(board.text, "text", "The text stays ready to paste.")

        history.frontPID = { [app] in app }
        let paste = history.pasteSoon(history.copy("text"), to: app)
        board.copy("newer"); history.poll()
        pasted = await paste.value
        XCTAssertFalse(pasted, "A newer copy is never pasted.")
        XCTAssertEqual(board.text, "newer")

        history.canPaste = { false }
        pasted = await history.pasteSoon(history.copy("text"), to: app).value
        XCTAssertFalse(pasted)
        XCTAssertEqual(board.pastes, 1)
        await history.settle()
    }

    func testClipboardRowPasteStopsWhenANewerCopyWasAlreadySeen() async throws {
        let board = FakePasteboard(), history = await makeHistory(board)
        board.copy("old"); history.poll(); await history.settle()
        let entry = try XCTUnwrap(history.entries.first)
        history.restore(entry, paste: true, target: app)
        board.copy("newer"); history.poll()
        try await waitForPaste()
        XCTAssertEqual(board.pastes, 0)
        history.restore(entry, paste: true, target: app)
        try await waitForPaste()
        XCTAssertEqual(board.pastes, 1)
    }

    func testClipboardRowNeverGuessesAnUnknownPasteTarget() async throws {
        let board = FakePasteboard(), history = await makeHistory(board)
        board.copy("old"); history.poll(); await history.settle()
        let entry = try XCTUnwrap(history.entries.first)
        history.restore(entry, paste: true, target: nil)
        try await waitForPaste()
        XCTAssertEqual(board.pastes, 0)
    }

    func testReadingABlobDoesNotOverwriteANewerCopy() async throws {
        let board = FakePasteboard(), history = await makeHistory(board)
        board.copy(String(repeating: "saved ", count: 2000)); history.poll(); await history.settle()
        let entry = try XCTUnwrap(history.entries.first)
        XCTAssertTrue(entry.textInBlob)
        history.restore(entry, paste: true, target: app)
        board.copy("newer")
        try await waitForPaste()
        XCTAssertEqual(board.text, "newer")
        XCTAssertEqual(board.pastes, 0)
    }

    func testFailedWritesNeverPasteThePreviousContents() async throws {
        let board = FakePasteboard(), history = await makeHistory(board)
        board.copy("previous"); history.poll(); await history.settle()
        let entry = try XCTUnwrap(history.entries.first)
        board.failsToWrite = true
        history.restore(entry, paste: true, target: app)
        let pasted = await history.pasteSoon(history.copy("replacement"), to: app).value
        XCTAssertFalse(pasted)
        try await waitForPaste()
        XCTAssertEqual(board.text, "previous")
        XCTAssertEqual(board.pastes, 0)
    }

    func testSnippetPasteUsesTheAppFromBeforeClosing() async throws {
        let board = FakePasteboard(), model = makeModel(board)
        board.copy("Sam")
        model.begin(); defer { model.end() }
        model.updateQuery("sign off", typed: true)
        model.execute(paste: true)
        XCTAssertEqual(board.text, "Thanks, Sam")
        try await waitForPaste()
        XCTAssertEqual(board.pastes, 1)
    }

    func testAIReplacementIsNotPastedIntoAnotherApp() async throws {
        for front in [app, 7] {
            let board = FakePasteboard(), model = makeModel(board)
            model.clipboard.frontPID = { front }
            model.begin(); defer { model.end() }
            model.aiWritingAnswer = AIWritingAnswer(title: "Fix", text: "the cat", isLoading: false, replacesSelection: true)
            model.finishAIWritingAnswer(paste: false)
            XCTAssertEqual(board.text, "the cat")
            try await waitForPaste()
            XCTAssertEqual(board.pastes, front == app ? 1 : 0)
        }
    }

    func testDictationPasteAgainUsesTheAppFromWhenRowsLoaded() async throws {
        let folder = tempFolder()
        let store = TranscriptStore(folder: folder)
        _ = await store.record(Transcript(text: "said before", date: Date(), duration: 1, target: nil, engine: "test"), retention: .all)
        let board = FakePasteboard(), history = await makeHistory(board)
        var target: pid_t? = app
        let source = DictationSource(store: store, clipboard: history, pasteTarget: { target })
        let rows = try await source.load("")
        target = nil
        guard case .thing(let thing) = try XCTUnwrap(rows.first).action else { return XCTFail("Expected a dictation row") }
        _ = try await XCTUnwrap(thing.primary).run()
        XCTAssertEqual(board.text, "said before")
        try await waitForPaste()
        XCTAssertEqual(board.pastes, 1)
        history.frontPID = { 7 }
        _ = try await XCTUnwrap(thing.primary).run()
        try await waitForPaste()
        XCTAssertEqual(board.pastes, 1)
    }

    // MARK: Saved index

    /// A saved history with one long entry, so it has a blob folder. Returns the good index.
    private func seed(_ folder: URL) async throws -> (id: UUID, text: String, index: URL, good: Data) {
        let board = FakePasteboard(), history = await makeHistory(board, folder: folder)
        let text = String(repeating: "saved ", count: 2000)
        board.copy(text); history.poll(); await history.settle(); await history.flush()
        let index = folder.appendingPathComponent("index.json")
        return (try XCTUnwrap(history.entries.first).id, text, index, try Data(contentsOf: index))
    }

    private func blobExists(_ id: UUID, in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(id.uuidString).appendingPathComponent(ClipEntry.Blob.text).path)
    }

    func testUnusableIndexKeepsFilesAndRecovers() async throws {
        let cases: [(ClipIndexProblem, Data)] = [(.damaged, Data("{\"version\":1,\"entr".utf8)), (.damaged, Data()),
                                                 (.damaged, Data("{\"version\":1,\"entries\":[{}]}".utf8)),
                                                 (.unsupported, Data("{\"version\":2,\"entries\":{\"new\":[]}}".utf8))]
        for (problem, bad) in cases {
            let folder = tempFolder(), saved = try await seed(folder)
            try bad.write(to: saved.index)
            let board = FakePasteboard(), history = await makeHistory(board, folder: folder)
            XCTAssertEqual(history.indexProblem, problem)
            let held = String(repeating: "new ", count: 2000)
            board.copy(held); history.poll(); await history.settle()
            XCTAssertEqual(history.entries.count, 1, "Recording goes on in memory.")
            history.retryStorageCleanup()
            await history.prepareForQuit()
            XCTAssertEqual(history.indexProblem, problem)
            XCTAssertEqual(try Data(contentsOf: saved.index), bad, "The index is not replaced.")
            XCTAssertTrue(blobExists(saved.id, in: folder))

            try saved.good.write(to: saved.index)
            history.retryStorageCleanup(); await history.settle()
            XCTAssertNil(history.indexProblem)
            XCTAssertEqual(history.entries.count, 2)
            let reopened = await makeHistory(FakePasteboard(), folder: folder)
            var texts: [String?] = []
            for entry in reopened.entries { texts.append(await reopened.worker.fullText(entry)) }
            XCTAssertEqual(texts, [held, saved.text])
            await history.prepareForQuit()
            await reopened.prepareForQuit()
        }
    }

    func testIndexThatCannotBeReadIsNotANewStore() async throws {
        let folder = tempFolder(), saved = try await seed(folder)
        try FileManager.default.removeItem(at: saved.index)
        try FileManager.default.createDirectory(at: saved.index, withIntermediateDirectories: false)
        let history = await makeHistory(FakePasteboard(), folder: folder)
        XCTAssertEqual(history.indexProblem, .unreadable)
        XCTAssertTrue(blobExists(saved.id, in: folder))
        try FileManager.default.removeItem(at: saved.index)
        history.retryStorageCleanup(); await history.settle()
        XCTAssertEqual(history.indexProblem, .unreadable)
        XCTAssertTrue(blobExists(saved.id, in: folder))
        await history.prepareForQuit()
    }

    func testNewStoreHasNoProblemAndSaves() async throws {
        let folder = tempFolder(), board = FakePasteboard()
        let history = await makeHistory(board, folder: folder)
        XCTAssertNil(history.indexProblem)
        board.copy("first"); history.poll(); await history.settle()
        await history.prepareForQuit()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("index.json").path))
    }

    func testClearOffAndMemoryOnlyStillDeleteADamagedHistory() async throws {
        for choice in ["clear", "off", "memory", "memory at launch"] {
            let folder = tempFolder(), saved = try await seed(folder)
            try Data("damaged".utf8).write(to: saved.index)
            let board = FakePasteboard()
            let history = await makeHistory(board, folder: folder, persist: choice != "memory at launch")
            if choice != "memory at launch" {
                XCTAssertEqual(history.indexProblem, .damaged, choice)
                board.copy("new"); history.poll(); await history.settle()
            }
            switch choice {
            case "clear": history.clear()
            case "off": history.setEnabled(false)
            case "memory":
                var settings = history.settings
                settings.persist = false
                history.apply(settings)
            default: break
            }
            await history.settle()
            XCTAssertNil(history.indexProblem, choice)
            XCTAssertFalse(blobExists(saved.id, in: folder), choice)
            XCTAssertEqual(FileManager.default.fileExists(atPath: folder.path), choice == "clear", choice)
            XCTAssertEqual(history.entries.count, choice == "memory" ? 1 : 0, choice)
            await history.prepareForQuit()
        }
    }
}
