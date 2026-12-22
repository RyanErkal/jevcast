import AppKit
import SwiftUI

enum WorkspaceLayout {
    static let controlsHeight: CGFloat = 48
}

/// Fixed-size groups keep the hit areas stable when search starts or the window resizes.
struct WorkspaceTabs: View {
    let current: ViewID?
    /// False shows only the symbols, for a panel with one row of controls.
    var titles = true
    let change: (ViewID) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach([ViewID.mail, .calendar], id: \.self) { tab in
                let active = tab == current
                Button { if !active { change(tab) } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: active && tab == .mail ? "envelope.fill" : tab.symbol)
                            .foregroundStyle(active ? Color.accentColor : .secondary)
                        if titles { Text(tab.title) }
                    }
                    .font(.system(size: titles ? 12.5 : 13, weight: .medium))
                    .padding(.horizontal, titles ? 11 : 0).frame(width: titles ? nil : 33, height: 28)
                }
                .buttonStyle(WorkspaceButtonStyle(selected: active, radius: titles ? 7 : 14))
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(active ? .isSelected : [])
                .help(active ? tab.title : "Show " + tab.title)
            }
        }
        .padding(titles ? 3 : 2)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: titles ? 10 : 16))
        .fixedSize()
    }
}

struct WorkspaceTools: View {
    @ObservedObject var palette: WorkspaceActions
    let actions: () -> Void
    let settings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: actions) {
                HStack(spacing: 8) {
                    Text("Actions").font(.system(size: 12.5, weight: .medium))
                    ShortcutCap("⌘K")
                }.padding(.horizontal, 8).frame(height: 30)
            }
            .buttonStyle(WorkspaceButtonStyle(selected: palette.visible))
            .help("Search actions (⌘K)")
            Rectangle().fill(.separator).frame(width: 1, height: 15)
            Button(action: settings) {
                Image(systemName: "gearshape").font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30)
            }.buttonStyle(WorkspaceButtonStyle()).help("Settings").accessibilityLabel("Settings")
        }
        .fixedSize()
    }
}

@MainActor final class WorkspaceSearchState: ObservableObject {
    @Published var active = false
    @Published var filled = false
}

struct WorkspaceSearch: View {
    let field: NSTextField
    let prompt: String
    @ObservedObject var state: WorkspaceSearchState
    let focus: () -> Void
    let clear: () -> Void
    var width: CGFloat = 284
    /// Rounded ends, as the groups beside it in a shared row have.
    var capsule = false
    /// Too narrow for a field: only the magnifying glass shows, and a click opens the field.
    private var closed: Bool { width < 100 }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: capsule ? 16 : 9, style: .continuous) }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium))
                .foregroundStyle(state.active || (closed && state.filled) ? Color.accentColor : .secondary)
                .accessibilityHidden(true)
            // The field stays in the window while closed, so ⌘F can always focus it.
            SearchEditor(field: field).frame(height: 17).frame(maxWidth: closed ? 0 : .infinity).opacity(closed ? 0 : 1)
                .overlay(alignment: .leading) {
                    if !state.filled && !state.active && !closed {
                        Text(prompt).font(.system(size: 13)).foregroundStyle(.secondary)
                            .padding(.leading, 2).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            if state.filled && !closed {
                Button(action: clear) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel("Clear search").help("Clear search (Esc)")
            } else if !state.active && !closed {
                ShortcutCap("⌘F")
            }
        }
        .padding(.leading, closed ? 9 : 11).padding(.trailing, closed ? 0 : 7).frame(width: width, height: 32, alignment: .leading)
        .background(Color.primary.opacity(state.active ? 0.08 : 0.05), in: shape)
        .overlay(shape.strokeBorder(state.active ? Color.accentColor : Color.primary.opacity(0.09)))
        .contentShape(Rectangle())
        .onTapGesture { if !state.active { focus() } }
        .help(closed && state.filled ? "Searching for “\(field.stringValue)” (⌘F)" : "Search (⌘F)")
        .accessibilityElement(children: .contain)
        .accessibilityAction { if !state.active { focus() } }
    }

    private struct SearchEditor: NSViewRepresentable {
        let field: NSTextField
        func makeNSView(context: Context) -> NSTextField { field }
        func updateNSView(_ view: NSTextField, context: Context) {}
    }
}

struct ShortcutCap: View {
    let key: String
    init(_ key: String) { self.key = key }
    var body: some View {
        Text(key).font(.system(size: 11, weight: .medium)).foregroundStyle(.primary.opacity(0.74))
            .padding(.horizontal, 5).frame(height: 19)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.07)))
    }
}

struct WorkspaceButtonStyle: ButtonStyle {
    var selected = false
    var radius: CGFloat = 7
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        configuration.label
            .foregroundStyle(selected || hovering ? Color.primary : .primary.opacity(0.8))
            .background {
                if selected {
                    shape.fill(scheme == .dark ? Color.white.opacity(0.12) : Color.white)
                        .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                }
                shape.fill(Color.primary.opacity(configuration.isPressed ? 0.13 : hovering ? 0.06 : 0))
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// The same primary control for creating a draft or event, including in inactive windows.
struct WorkspaceCreateStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Color(nsColor: .alternateSelectedControlTextColor))
            .padding(.horizontal, 12).frame(height: 32)
            .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.13)))
            .brightness(configuration.isPressed ? -0.09 : hovering ? 0.05 : 0)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovering = $0 }
    }
}
