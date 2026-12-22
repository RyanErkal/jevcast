import AppKit
import SwiftUI

/// A panel whose page draws its own top row, such as Mail: the page's controls and the panel's
/// Mail and Calendar switch, search, and actions share that row, so there is no second toolbar.
@MainActor
final class WorkspaceChrome {
    let current: ViewID
    let field: NSTextField
    let search: WorkspaceSearchState
    let focusSearch: () -> Void
    let clearSearch: () -> Void
    let actions: () -> Void
    let settings: () -> Void
    let switchPage: () -> Void

    init(current: ViewID, field: NSTextField, search: WorkspaceSearchState, focusSearch: @escaping () -> Void = {},
         clearSearch: @escaping () -> Void = {}, actions: @escaping () -> Void = {}, settings: @escaping () -> Void = {},
         switchPage: @escaping () -> Void = {}) {
        self.current = current; self.field = field; self.search = search
        self.focusSearch = focusSearch; self.clearSearch = clearSearch
        self.actions = actions; self.settings = settings; self.switchPage = switchPage
    }
}

/// Room the page leaves at each end of its top row for the panel's own controls.
struct WorkspaceBarInsets: Equatable {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
    /// An open search covers the page's controls beside it, so the page hides them meanwhile.
    var covered = false
}

/// Widths in the shared row. The search is a field where there is room, and otherwise a button
/// that opens into one.
enum WorkspaceBar {
    static let height: CGFloat = 52
    static let edge: CGFloat = 12
    static let tabs: CGFloat = 74
    static let searchWidth: CGFloat = 220
    static let searchButton: CGFloat = 32
    static let button: CGFloat = 32
    static let gap: CGFloat = 8
    /// The page's controls and the whole search fit side by side from this width.
    static let wideRoom: CGFloat = 640

    static func insets(room: CGFloat, searching: Bool) -> WorkspaceBarInsets {
        let wide = room >= wideRoom
        let field = wide || searching ? searchWidth : searchButton
        // Settings gives way first. ⌘K has it too.
        let buttons = (wide ? 2 : 1) * button + 4
        return WorkspaceBarInsets(leading: edge + tabs + gap, trailing: gap + field + gap + buttons + edge, covered: !wide && searching)
    }
}

/// How much of the top row the page's last column has, so the panel knows which search fits.
struct WorkspaceBarRoomKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

private struct WorkspaceBarInsetsKey: EnvironmentKey {
    static let defaultValue = WorkspaceBarInsets()
}

extension EnvironmentValues {
    var workspaceBarInsets: WorkspaceBarInsets {
        get { self[WorkspaceBarInsetsKey.self] }
        set { self[WorkspaceBarInsetsKey.self] = newValue }
    }
}

/// The page with the panel's controls over the two ends of its top row. They keep one place in
/// the view tree, so the search field keeps its text and focus when the page's columns change.
struct WorkspaceBarHost<Content: View>: View {
    let chrome: WorkspaceChrome
    @ObservedObject var search: WorkspaceSearchState
    let content: Content
    @State private var room: CGFloat?

    init(chrome: WorkspaceChrome, @ViewBuilder content: () -> Content) {
        self.chrome = chrome; search = chrome.search; self.content = content()
    }

    var body: some View {
        GeometryReader { geometry in
            let room = self.room ?? geometry.size.width
            let wide = room >= WorkspaceBar.wideRoom
            // After Return the field folds into its button, tinted while a search filters the list,
            // so the page's own controls are back for the results.
            let searching = search.active
            // A stack keeps its place with an empty page too, so the controls are always there.
            ZStack { content }
                .environment(\.workspaceBarInsets, WorkspaceBar.insets(room: room, searching: searching))
                .frame(width: geometry.size.width, height: geometry.size.height)
                .overlay(alignment: .topLeading) {
                    WorkspaceTabs(current: chrome.current, titles: false) { _ in chrome.switchPage() }
                        .frame(width: WorkspaceBar.tabs, height: WorkspaceBar.height)
                        .padding(.leading, WorkspaceBar.edge)
                }
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: WorkspaceBar.gap) {
                        WorkspaceSearch(field: chrome.field, prompt: "Search " + chrome.current.title, state: search,
                                        focus: chrome.focusSearch, clear: chrome.clearSearch,
                                        width: wide || searching ? WorkspaceBar.searchWidth : WorkspaceBar.searchButton, capsule: true)
                        HStack(spacing: 0) {
                            button("command", "Search actions (⌘K)", chrome.actions)
                            if wide { button("gearshape", "Settings", chrome.settings) }
                        }
                        .workspaceCapsule()
                    }
                    .frame(height: WorkspaceBar.height)
                    .padding(.trailing, WorkspaceBar.edge)
                }
        }
        .onPreferenceChange(WorkspaceBarRoomKey.self) { value in
            MainActor.assumeIsolated { if self.room != value { self.room = value } }
        }
    }

    private func button(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: WorkspaceBar.button, height: 28)
        }
        .buttonStyle(WorkspaceButtonStyle(radius: 14)).help(title).accessibilityLabel(title)
    }
}

extension View {
    /// One rounded group of toolbar controls.
    func workspaceCapsule() -> some View {
        padding(2)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09)))
    }

    /// Empty places in the top row move the panel, as a title bar does.
    func workspaceBarRow() -> some View { frame(height: WorkspaceBar.height).background(WorkspaceDragArea()) }
}

/// Moves the window when dragged. It takes the pointer only where no control is over it.
struct WorkspaceDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Handle() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
}

/// The system sidebar material, which shows a blur of what is behind the panel. macOS makes it
/// solid with Reduce Transparency.
struct WorkspaceSidebarMaterial: NSViewRepresentable {
    static let radius: CGFloat = 12

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        // The panel takes keys without activating the app, so the material must not follow that.
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = Self.radius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
