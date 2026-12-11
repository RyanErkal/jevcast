import AppKit
import SwiftUI

/// One editor owns the active draft. Switching drafts parks the old value in the same
/// journal, so the inline editor and the window never race to write two different copies.
@MainActor
final class MailComposeWindow: NSObject, NSWindowDelegate {
    private weak var model: MailModel?
    private let window: NSWindow

    init(model: MailModel, schedules: MailScheduleCenter?, preferences: MailComposerPreferences) {
        self.model = model
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
                          styleMask: [.titled, .resizable, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Write Mail"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 490, height: 420)
        window.center()
        window.setFrameAutosaveName("Jevcast.Composer")
        window.delegate = self
        let host = NSHostingView(rootView: DetachedEditor(model: model, schedules: schedules, preferences: preferences))
        host.sizingOptions = []
        window.contentView = host
    }

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        Frontmost.show(window)
    }

    func close() { window.close() }

    func windowWillClose(_ notification: Notification) {
        guard let model, model.composeWindow === self else { return }
        model.closeDraft()
        window.contentView = nil
        model.composeWindow = nil
    }
}

private struct DetachedEditor: View {
    @ObservedObject var model: MailModel
    let schedules: MailScheduleCenter?
    let preferences: MailComposerPreferences

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("New Message", systemImage: "square.and.pencil") { model.newDraftKeepingCurrent() }
                    .keyboardShortcut("n", modifiers: .command)
                MailDraftPicker(model: model)
                Spacer()
                Button("Save and Close") { model.composeWindow?.close() }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()
            ComposeView(model: model, schedules: schedules, preferences: preferences)
                .id(model.draft?.id)
        }
        .onChange(of: model.draft?.id) { _, current in
            if current == nil { model.composeWindow?.close() }
            else { model.composeWindow?.show() }
        }
    }
}

/// Only explicit new/switch commands set a draft aside. A mail link cannot silently replace edits.
extension MailModel {
    func newDraftKeepingCurrent() {
        if let draft, draft.needsKeeping { setDraftAside() }
        compose()
    }

    func switchDraft(to id: UUID) {
        guard let other = latestLocalDraft(id) else { return }
        if let draft, draft.id != id, draft.needsKeeping { setDraftAside() }
        restoreSavedDraft(other)
        composeWindow?.show()
    }
}

struct MailDraftPicker: View {
    @ObservedObject var model: MailModel

    var body: some View {
        let drafts = model.savedDrafts
        if drafts.count > 1 || (model.draftSetAside && !drafts.isEmpty) {
            Menu {
                ForEach(drafts) { draft in
                    Button {
                        model.switchDraft(to: draft.id)
                    } label: {
                        let title = draft.subject.isEmpty ? "Untitled draft" : draft.subject
                        Text(draft.to.isEmpty ? title : title + " · " + draft.to)
                    }
                }
            } label: {
                Label("Switch draft", systemImage: "doc.on.doc")
            }
            .menuIndicator(.hidden).fixedSize().help("Switch draft")
        }
    }
}
