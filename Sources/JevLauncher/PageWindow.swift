import AppKit
import SwiftUI

private final class WorkspacePanel: NSPanel {
    override var canBecomeKey: Bool { UISnapshots.directory == nil }
    override var canBecomeMain: Bool { false }
}

/// Reuse the view and its filter, but only put it on screen for the current launcher session.
@MainActor
final class PageWindow: NSObject, NSWindowDelegate, NSTextFieldDelegate, NSToolbarDelegate {
    private let window: NSPanel
    private let backdrop = LauncherBackdrop()
    private var suspendedEdit = false
    private let field = WorkspaceField(string: "")
    private let search = WorkspaceSearchState()
    let palette = WorkspaceActions()
    private let switchPage: () -> Void
    private let settings: () -> Void
    /// Mail draws the panel's controls in its own top row. Calendar has a toolbar above its header.
    private let sharesTopRow: Bool
    let page: LauncherPage
    private(set) var opened = false
    private var mail: MailModel? { (page as? MailPage)?.mail }
    var isKey: Bool { window.isKeyWindow }
    var hasUnsavedChanges: Bool { (page as? CalendarPage)?.hasUnsavedChanges == true }

    init(make: (NSTextField) -> LauncherPage, settings: @escaping () -> Void, switchPage: @escaping () -> Void) {
        self.switchPage = switchPage
        self.settings = settings
        let page = make(field)
        self.page = page
        sharesTopRow = page.id == .mail
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = Self.defaultFrame(in: visible)
        window = WorkspacePanel(contentRect: frame,
                                styleMask: sharesTopRow ? [.titled, .resizable, .nonactivatingPanel, .fullSizeContentView]
                                    : [.titled, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.hidesOnDeactivate = false
        window.isExcludedFromWindowsMenu = true
        window.animationBehavior = .utilityWindow
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.title = page.id.title
        window.contentMinSize = NSSize(width: 860, height: 580)
        field.delegate = self
        field.onFocus = { [weak self] in
            self?.palette.close(restoreFocus: false)
            self?.search.active = true
        }
        field.onChange = { [weak self] in self?.search.filled = !$0.isEmpty }
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let prompt = "Search " + page.id.title
        field.setAccessibilityLabel(prompt)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        if !sharesTopRow {
            let toolbar = NSToolbar(identifier: "Jevcast." + page.id.rawValue)
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            toolbar.centeredItemIdentifiers = [Self.find]
            window.toolbarStyle = .unified
            window.toolbar = toolbar
        }
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        let chrome = sharesTopRow ? WorkspaceChrome(current: page.id, field: field, search: search,
            focusSearch: { [weak self] in self?.focusSearch() }, clearSearch: { [weak self] in self?.clearSearch() },
            actions: { [weak self] in self?.toggleActions() },
            settings: { [weak self] in self?.palette.close(); self?.settings() },
            switchPage: { [weak self] in self?.palette.close(); self?.switchPage() }) : nil
        let host = WorkspaceHost(rootView: PageWindowContent(page: page, palette: palette, chrome: chrome))
        host.sizingOptions = []
        // The top row lies where the title bar would be.
        if sharesTopRow { host.safeAreaRegions = [] }
        window.contentView = host
        // Set after the toolbar, so the whole panel has this size. A size you drag to is kept, under
        // a new name: the one kept by earlier builds was their smaller default.
        window.setFrame(frame, display: false)
        if UISnapshots.directory == nil { window.setFrameAutosaveName("Jevcast.panel." + page.id.rawValue) }
        window.initialFirstResponder = host
        window.delegate = self
    }

    /// Large enough to be the only mail and calendar app, with the desktop still showing around it.
    static func defaultFrame(in visible: NSRect) -> NSRect {
        let width = min(visible.width, max(860, min(1800, (visible.width * 0.85).rounded())))
        let height = min(visible.height, max(620, min(1200, (visible.height * 0.88).rounded())))
        return NSRect(x: (visible.midX - width / 2).rounded(), y: (visible.midY - height / 2).rounded(), width: width, height: height)
    }

    /// Exercise the production toolbar and focus setup without becoming key.
    func renderDemo(size: NSSize, name: String, directory: String, completion: @escaping () -> Void) {
        guard UISnapshots.directory != nil, DemoData.isEnabled else { return }
        window.appearance = NSAppearance(named: name.hasSuffix("-light") ? .aqua : .darkAqua)
        window.setContentSize(size)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
            if let view = window.contentView {
                UISnapshots.write(view, name: name, to: directory)
                if let frame = view.superview {
                    UISnapshots.write(frame, name: name + "-toolbar", to: directory)
                }
            }
            window.orderOut(nil)
            completion()
        }
    }

    /// An unfinished event stays in the same editor instead of loading a recovery copy.
    func prepareForDisplay() -> NSWindow {
        if !opened {
            opened = true
            if !suspendedEdit {
                page.opened()
                page.filter(field.stringValue)
            }
            suspendedEdit = false
            // The search field joins the window with the page's first layout, so ⌘F works at once.
            if sharesTopRow { window.contentView?.layoutSubtreeIfNeeded() }
            if !page.isTyping { window.makeFirstResponder(window.contentView) }
        }
        return window
    }

    func present() {
        let window = prepareForDisplay()
        backdrop.show(below: window.level) { [weak self] in self?.dismiss() }
        window.makeKeyAndOrderFront(nil)
        mail?.windowIsKey = window.isKeyWindow
    }

    func dismiss() {
        guard opened, window.attachedSheet == nil else { return }
        endPresentation()
        window.orderOut(nil)
    }

    private func endPresentation() {
        guard opened else { return }
        opened = false
        backdrop.close()
        palette.close(restoreFocus: false)
        mail?.windowIsKey = false
        suspendedEdit = hasUnsavedChanges
        if !suspendedEdit { page.closed(handingOff: false) }
    }

    func windowDidBecomeKey(_ notification: Notification) { mail?.windowIsKey = true }
    func windowDidResignKey(_ notification: Notification) {
        mail?.windowIsKey = false
        // Let AppKit finish choosing the next key window. Sheets, popovers and
        // file pickers belong to this session; a separate compose window does not.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.opened, !self.window.isKeyWindow,
                  NSApp.modalWindow == nil, let next = NSApp.keyWindow,
                  next.parent == nil, !(next is NSPanel) else { return }
            self.dismiss()
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasUnsavedChanges else { return true }
        explainPendingEdit()
        return false
    }
    func explainPendingEdit() {
        present()
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Finish editing the event first."
        alert.informativeText = "Save or cancel the event before closing Calendar."
        alert.beginSheetModal(for: window)
    }
    func windowWillClose(_ notification: Notification) {
        endPresentation()
    }
    func controlTextDidEndEditing(_ notification: Notification) { search.active = false }
    func controlTextDidChange(_ notification: Notification) {
        search.filled = !field.stringValue.isEmpty
        guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        page.filter(field.stringValue)
    }

    func handle(_ event: NSEvent) -> Bool {
        guard opened, event.window === window, window.attachedSheet == nil else { return false }
        if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        let command = event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
        if command && event.charactersIgnoringModifiers == "k" {
            if !event.isARepeat { toggleActions() }
            return true
        }
        if command && event.charactersIgnoringModifiers == "f", !page.isTyping {
            focusSearch()
            return true
        }
        if palette.visible { return palette.handle(event) }
        // The search editor owns Space, Delete, Undo and text navigation, even when empty.
        // Return returns to the filtered results. Escape clears search before closing a window.
        if field.currentEditor() != nil {
            switch event.keyCode {
            case 53: clearSearch()
            case 36, 76: leaveSearch()
            case 125, 126:
                leaveSearch()
                return page.handle(event.keyCode == 125 ? .down : .up)
            default: return false
            }
            return true
        }
        if event.keyCode == 53 && event.isARepeat { return true }
        if event.keyCode == 53, !page.isTyping, !field.stringValue.isEmpty { clearSearch(); return true }
        if event.keyCode == 48 { return false }
        return PageKeys.handle(event, page: page, query: "") { dismiss() }
    }
    private func leaveSearch() {
        search.active = false
        window.makeFirstResponder(window.contentView)
    }

    private func clearSearch() {
        field.stringValue = ""
        page.filter("")
        leaveSearch()
    }

    private func focusSearch() {
        palette.close()
        window.makeFirstResponder(field)
        field.selectText(nil)
    }

    func toggleActions() {
        if palette.visible { palette.close(); return }
        let other: ViewID = page.id == .calendar ? .mail : .calendar
        var items = WorkspaceAction.items(for: page)
        items += [
            WorkspaceAction("Search " + page.id.title, "magnifyingglass", page.isTyping ? "" : "⌘F") { [weak self] in self?.focusSearch() },
            WorkspaceAction("Show " + other.title, other.symbol, run: switchPage),
            WorkspaceAction(page.id.title + " Settings", "gearshape", run: settings)
        ]
        let calendar = page as? CalendarPage
        let selection = mail?.selectedID, rows = mail?.selectedConversationRowIDs, folder = mail?.place
        let event = calendar?.selectedEvent, typing = page.isTyping
        palette.open(items, valid: { [weak self] in
            guard let self else { return false }
            return self.page.isTyping == typing && self.mail?.selectedID == selection
                && self.mail?.selectedConversationRowIDs == rows && self.mail?.place == folder
                && calendar?.selectedEvent == event && calendar?.deleting == nil
        }) { [weak self] in
            guard let self else { return }
            self.window.makeFirstResponder(self.window.contentView)
        }
    }

    private static let tabs = NSToolbarItem.Identifier("workspace.tabs")
    private static let find = NSToolbarItem.Identifier("workspace.find")
    private static let tools = NSToolbarItem.Identifier("workspace.tools")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.tabs, .flexibleSpace, Self.find, .flexibleSpace, Self.tools]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case Self.tabs:
            item.label = "Mail and Calendar"
            item.view = NSHostingView(rootView: WorkspaceTabs(current: page.id) { [weak self] _ in self?.palette.close(); self?.switchPage() })
        case Self.find:
            item.label = "Search"
            item.view = NSHostingView(rootView: WorkspaceSearch(field: field, prompt: "Search " + page.id.title, state: search,
                focus: { [weak self] in self?.focusSearch() }, clear: { [weak self] in self?.clearSearch() }))
        case Self.tools:
            item.label = "Actions and settings"
            item.view = NSHostingView(rootView: WorkspaceTools(palette: palette,
                actions: { [weak self] in self?.toggleActions() }, settings: { [weak self] in self?.palette.close(); self?.settings() }))
        default: return nil
        }
        // With the current SDK, AppKit otherwise adds a second glass capsule around
        // each custom group. Set this explicitly after installing the hosted view.
        item.isBordered = false
        return item
    }
}

/// AppKit can focus an empty field before any text changes. External mail links also
/// clear the search programmatically, without sending a text-edit notification.
private final class WorkspaceField: NSTextField {
    var onFocus: (() -> Void)?
    var onChange: ((String) -> Void)?
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }
    override var stringValue: String {
        didSet { onChange?(stringValue) }
    }
}

/// Give the window a neutral first responder, even when search is the only text field.
private final class WorkspaceHost: NSHostingView<PageWindowContent> {
    override var acceptsFirstResponder: Bool { true }
}

struct PageWindowContent: View {
    let page: LauncherPage
    @ObservedObject var palette: WorkspaceActions
    var chrome: WorkspaceChrome?
    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(palette.visible)
            .overlay { if palette.visible { WorkspacePalette(model: palette) } }
            .transaction { if UISnapshots.directory != nil { $0.disablesAnimations = true } }
    }

    @ViewBuilder private var content: some View {
        if let chrome { WorkspaceBarHost(chrome: chrome) { page.content() } } else { page.content() }
    }
}
