import AppKit
import SwiftUI

/// One long-lived window per workspace. Its filter and key focus are independent of the launcher.
@MainActor
final class PageWindow: NSObject, NSWindowDelegate, NSSearchFieldDelegate {
    private let window: NSWindow
    private let field = NSSearchField()
    let page: LauncherPage
    private(set) var opened = false
    private var mail: MailModel? { (page as? MailPage)?.mail }
    var isKey: Bool { window.isKeyWindow }
    var hasUnsavedChanges: Bool { (page as? CalendarPage)?.hasUnsavedChanges == true }
    var onVisibilityChange: ((Bool) -> Void)?

    init(make: (NSSearchField) -> LauncherPage, switchPage: @escaping () -> Void) {
        let page = make(field)
        self.page = page
        let size = LauncherPanel.viewSize
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .resizable, .miniaturizable, .closable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.title = page.id.title
        window.contentMinSize = NSSize(width: 860, height: 580)
        window.center()
        window.setFrameAutosaveName("Jevcast." + page.id.rawValue)
        field.delegate = self
        field.placeholderString = "Search " + page.id.title
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel("Search " + page.id.title)
        let host = NSHostingView(rootView: PageWindowContent(page: page, field: field, switchPage: switchPage))
        host.sizingOptions = []
        window.contentView = host
        window.delegate = self
    }

    func present(activate: Bool = true) {
        if !opened {
            opened = true
            page.opened()
            page.filter(field.stringValue)
            onVisibilityChange?(true)
            if !page.isTyping { window.initialFirstResponder = field }
        }
        if activate {
            if window.isMiniaturized { window.deminiaturize(nil) }
            Frontmost.show(window)
        } else {
            window.orderBack(nil)
        }
        mail?.windowIsKey = window.isKeyWindow
    }

    func windowDidBecomeKey(_ notification: Notification) { mail?.windowIsKey = true }
    func windowDidResignKey(_ notification: Notification) { mail?.windowIsKey = false }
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
        opened = false
        page.closed(handingOff: false)
        onVisibilityChange?(false)
    }
    func controlTextDidChange(_ notification: Notification) {
        guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        page.filter(field.stringValue)
    }

    func handle(_ event: NSEvent) -> Bool {
        guard opened, event.window === window, window.attachedSheet == nil else { return false }
        if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.charactersIgnoringModifiers == "f", !page.isTyping {
            window.makeFirstResponder(field)
            field.selectText(nil)
            return true
        }
        return PageKeys.handle(event, page: page, query: field.stringValue) { window.performClose(nil) }
    }
}

struct PageWindowContent: View {
    let page: LauncherPage
    let field: NSSearchField
    let switchPage: () -> Void
    var body: some View {
        let other: ViewID = page.id == .calendar ? .mail : .calendar
        VStack(spacing: 0) {
            HStack {
                WindowSearchField(field: field).frame(maxWidth: 390)
                Spacer()
                Button(action: switchPage) { Label(other.title, systemImage: other.symbol) }
                    .help("Show " + other.title)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            page.content().frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            PageFooter(page: page, escapeClosesLauncher: true)
        }
    }
}

private struct WindowSearchField: NSViewRepresentable {
    let field: NSSearchField
    func makeNSView(context: Context) -> NSSearchField { field }
    func updateNSView(_ view: NSSearchField, context: Context) {}
}
