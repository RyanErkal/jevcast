import AppKit
import SwiftUI

/// Use AppKit's real first responder, rather than a SwiftUI focus flag that
/// can remain true while a hidden panel loses keyboard focus.
struct LauncherSearchField: NSViewRepresentable {
    @ObservedObject var model: LauncherModel
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: model.query)
        field.placeholderAttributedString = Self.placeholder("Search or run a command")
        field.font = .systemFont(ofSize: LauncherMetrics.searchFontSize)
        field.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = context.coordinator
        field.setAccessibilityIdentifier("launcher-query")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        model.focusSearch = { [weak field] in
            guard let field, let window = field.window else { return }
            if window.firstResponder !== field.currentEditor() { window.makeFirstResponder(field) }
        }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if !composing && field.stringValue != model.query { field.stringValue = model.query }
        // In a view such as Mail, the field filters the view.
        let placeholder = model.page.map { "Filter " + $0.id.title } ?? "Search or run a command"
        if field.placeholderAttributedString?.string != placeholder { field.placeholderAttributedString = Self.placeholder(placeholder) }
    }
    private static func placeholder(_ label: String) -> NSAttributedString {
        NSAttributedString(string: label, attributes: [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: NSFont.systemFont(ofSize: LauncherMetrics.searchFontSize)
        ])
    }
    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: LauncherModel
        init(model: LauncherModel) { self.model = model }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
            if model.page != nil {
                if !composing { model.filterView(field.stringValue) }
            } else { model.updateSearchField(field.stringValue, composing: composing) }
            if CommandLine.arguments.contains("--trace-interaction") {
                print("[Jev interaction] typed queryLength=\(field.stringValue.count)"); fflush(stdout)
            }
        }
    }
}
