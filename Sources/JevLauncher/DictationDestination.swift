import AppKit
import Carbon

/// A nonactivating launcher panel can have the key window while another app is frontmost.
/// A field editor can also be reused by two fields. Bind to both the editor and its owner.
@MainActor
final class DictationDestination {
    typealias App = DictationController.TargetApp
    let app: App
    let isLocal: Bool
    let singleLine: Bool
    private weak var editor: NSTextView?
    private weak var owner: AnyObject?
    private weak var window: NSWindow?
    private let simulated: Bool
    var usesClipboard: Bool { !isLocal && !simulated }
    private var focus: Task<DictationFocus, Never>?
    private var beforePaste: DictationFocus?

    init?(app: App?, simulated: Bool) {
        self.simulated = simulated
        if !simulated, let window = NSApp.keyWindow {
            guard let editor = window.firstResponder as? NSTextView, Self.canEdit(editor) else { return nil }
            self.window = window
            self.editor = editor
            owner = editor.delegate
            singleLine = editor.isFieldEditor
            isLocal = true
            self.app = App(pid: getpid(), bundleID: AppIdentity.bundleID)
        } else {
            guard let app, simulated || app.pid != getpid() else { return nil }
            self.app = app
            isLocal = false
            singleLine = false
        }
    }

    static func canEdit(_ view: NSTextView) -> Bool {
        view.isEditable && !(view.delegate is NSSecureTextField) && !view.hasMarkedText()
    }

    func identifyField() {
        guard !isLocal, !simulated else { return }
        let pid = app.pid
        focus = Task.detached(priority: .userInitiated) { DictationFocus(pid: pid) }
    }

    func stillFocused(front: () -> App?) async -> Bool {
        if simulated { return front() == app }
        guard !IsSecureEventInputEnabled() else { return false }
        if isLocal {
            guard let window, let editor else { return false }
            return NSApp.keyWindow === window && window.firstResponder === editor
                && editor.delegate === owner && Self.canEdit(editor)
        }
        guard NSApp.keyWindow == nil, front() == app else { return false }
        if let original = await focus?.value {
            let pid = app.pid
            let current = await Task.detached(priority: .userInitiated) { DictationFocus(pid: pid) }.value
            guard original.matches(current) else { return false }
            beforePaste = current
        }
        return NSApp.keyWindow == nil && front() == app && !IsSecureEventInputEnabled()
    }

    func insert(_ text: String, external: (String) -> TextInserter.Outcome) -> TextInserter.Outcome {
        guard isLocal else { return external(text) }
        guard let editor, let window, window.firstResponder === editor else { return .failed }
        return Self.insertLocally(text, in: editor, singleLine: singleLine)
    }

    static func insertLocally(_ text: String, in editor: NSTextView, singleLine: Bool) -> TextInserter.Outcome {
        guard canEdit(editor) else { return .failed }
        let range = editor.selectedRange()
        guard range.location != NSNotFound, NSMaxRange(range) <= editor.string.utf16.count else { return .failed }
        let value = singleLine ? text.components(separatedBy: .newlines).joined(separator: " ") : text
        editor.insertText(value, replacementRange: range)
        let inserted = NSRange(location: range.location, length: value.utf16.count)
        let result = editor.string as NSString
        return NSMaxRange(inserted) <= result.length && result.substring(with: inserted) == value ? .pasted : .failed
    }

    /// Posting a key does not guarantee an edit. Only inspect selection offsets, never text.
    /// An unchanged caret in an accessible editor is grounds to offer Copy, never auto-retry.
    func pasteAppearsMissed() async throws -> Bool {
        guard let beforePaste, let selection = beforePaste.selection else { return false }
        try await Task.sleep(nanoseconds: 160_000_000)
        let pid = app.pid
        let after = await Task.detached(priority: .userInitiated) { DictationFocus(pid: pid) }.value
        try Task.checkCancellation()
        return beforePaste.matches(after) && after.selection == selection
    }
}

/// Compare AX identities only. Never read a field's text or send it to the recognizer.
private struct DictationFocus: @unchecked Sendable {
    let element: AXUIElement?
    let secure: Bool
    private(set) var selection: NSRange?

    init(pid: pid_t) {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.08)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &result) == .success,
              let result, CFGetTypeID(result) == AXUIElementGetTypeID() else {
            element = nil; secure = false; return
        }
        let item = result as! AXUIElement
        element = item
        AXUIElementSetMessagingTimeout(item, 0.08)
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(item, kAXSubroleAttribute as CFString, &subrole)
        secure = (subrole as? String) == kAXSecureTextFieldSubrole
        var position: CFTypeRef?
        if !secure, AXUIElementCopyAttributeValue(item, kAXSelectedTextRangeAttribute as CFString, &position) == .success,
           let position, CFGetTypeID(position) == AXValueGetTypeID() {
            var range = CFRange()
            let value = position as! AXValue
            if AXValueGetType(value) == .cfRange, AXValueGetValue(value, .cfRange, &range), range.location >= 0, range.length >= 0 {
                selection = NSRange(location: range.location, length: range.length)
            }
        }
    }

    func matches(_ current: DictationFocus) -> Bool {
        guard !secure && !current.secure else { return false }
        switch (element, current.element) {
        case (nil, nil): return true // Some editors expose no AX node. Still require the exact front process.
        case let (first?, second?): return CFEqual(first, second)
        default: return false
        }
    }
}
