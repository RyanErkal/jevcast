import SwiftUI
import AppKit

struct LauncherView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var speech: SpeechService
    @ObservedObject var catalogue: AppCatalogue
    let actions: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // One search bar for both, so the field keeps its focus when a view opens or closes.
        VStack(spacing: 0) {
            searchBar
            if let page = model.page { pageBody(page) } else { searchBody }
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// A view such as Mail: the search field filters it, and the view fills the larger panel.
    private func pageBody(_ page: LauncherPage) -> some View {
        VStack(spacing: 0) {
            Divider()
            page.content().id(page.id).frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            PageFooter(page: page, escapeClosesLauncher: model.escapeClosesLauncher)
        }
        .frame(height: LauncherPanel.viewSize(for: page.id).height - LauncherMetrics.searchBarHeight)
    }

    /// An empty query shows the search bar alone.
    private var searchBody: some View {
        VStack(spacing: 0) {
            if let answer = model.aiWritingAnswer {
                Divider()
                AIWritingAnswerView(answer: answer)
            } else if !model.rows.isEmpty {
                Divider()
                results
            } else if showsEmptyMessage {
                Divider()
                emptyMessage
            }
            if let notice = model.notice {
                Divider()
                StatusStrip(notice: notice) { model.perform($0) }
            }
            if showsFooter {
                Divider()
                footer
            }
        }
    }

    private var searchBar: some View {
        // Glyph width and spacing match the row icon column, so query text lines up with row titles.
        HStack(spacing: LauncherMetrics.iconSpacing) {
            if let page = model.page { ViewChip(view: page.id) { model.closeView() } } else { searchGlyph }
            // A view with its own input, such as the terminal, has no filter.
            if let page = model.page, !page.hasFilter { page.header() ?? AnyView(Spacer()) } else { LauncherSearchField(model: model) }
            if model.page == nil {
                HStack(spacing: 4) {
                    if model.query.isEmpty && !speech.isListening && !speech.isStarting {
                        WorkspaceTabs(current: nil) { model.openView?($0.rawValue) }
                            .padding(.trailing, 4)
                        quickButton("Settings", "gearshape") { model.openSettingsTab?("general") }
                    } else if !model.query.isEmpty {
                        quickButton("Clear search", "xmark.circle.fill") {
                            model.updateQuery("", typed: true)
                            model.focusSearch?()
                        }
                    }
                    if speech.permissionsGranted { MicButton(speech: speech) { model.toggleListening() } }
                }
            }
        }
        .padding(.horizontal, LauncherMetrics.gutter)
        .frame(height: LauncherMetrics.searchBarHeight)
    }

    private func quickButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(WorkspaceButtonStyle()).help(title).accessibilityLabel(title)
    }

    private var searchGlyph: some View {
        Image(systemName: speech.isListening ? "waveform" : "magnifyingglass")
            .font(.system(size: LauncherMetrics.searchGlyphSize, weight: .regular))
            .foregroundStyle(speech.isListening ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .frame(width: LauncherMetrics.iconSize)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .accessibilityHidden(true)
    }

    /// The list is exactly as tall as its rows, so the panel follows the result count.
    private var results: some View {
        ResultList(model: model, actions: actions)
            .frame(height: LauncherSections.listHeight(model.rows))
            .padding(.horizontal, LauncherMetrics.listInset)
            .padding(.vertical, LauncherMetrics.listPadding)
    }

    /// The footer appears only when it has something to say: an action for the
    /// selection, listening, or loading. A collapsed panel never shows it.
    private var showsFooter: Bool {
        guard !model.isCollapsed else { return false }
        return model.primaryActionTitle != nil || speech.isListening || speech.isStarting || model.loadingStatus != nil
    }

    /// A typed query with nothing to show, once any search has finished.
    private var showsEmptyMessage: Bool { !model.query.isEmpty && model.loadingStatus == nil }

    private var emptyMessage: some View {
        Text(model.emptyMessage)
            .font(.system(size: 13)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.horizontal, LauncherMetrics.gutter).padding(.vertical, 22)
    }

    /// Left: listening or loading only. Right: what Return does, then the actions menu.
    private var footer: some View {
        HStack(spacing: 10) {
            if speech.isListening || speech.isStarting {
                ListeningIndicator(starting: !speech.isListening)
            } else if let loading = model.loadingStatus {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(loading).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 10)
            if let primary = model.primaryActionTitle {
                Text(primary).lineLimit(1).fontWeight(.medium)
                ShortcutCap("↩")
                Rectangle().fill(.quaternary).frame(width: 1, height: 12).accessibilityHidden(true)
                Button(action: actions) {
                    HStack(spacing: 7) {
                        Text("Actions").fontWeight(.medium)
                        ShortcutCap("⌘K")
                    }.padding(.horizontal, 5).frame(height: 27)
                }
                .buttonStyle(WorkspaceButtonStyle())
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, LauncherMetrics.gutter)
        .frame(height: LauncherMetrics.footerHeight)
    }
}

/// The open view's symbol and name, left of the filter. A click goes back to search.
private struct ViewChip: View {
    let view: ViewID
    let back: () -> Void
    var body: some View {
        Button(action: back) {
            HStack(spacing: 5) {
                Image(systemName: view.symbol)
                Text(view.title)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Capsule().fill(.quaternary))
        }
        .buttonStyle(.plain)
        .help("Back to Search (esc)")
        .accessibilityLabel(view.title + ", back to search")
    }
}

/// A filled dot and a word, so the state does not depend on colour alone.
private struct ListeningIndicator: View {
    let starting: Bool
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(starting ? Color.secondary : Color.green).frame(width: 6, height: 6)
            Text(starting ? "Starting…" : "Listening").foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct MicButton: View {
    @ObservedObject var speech: SpeechService
    let toggle: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: toggle) {
            Image(systemName: speech.isStarting ? "hourglass" : (speech.isListening ? "mic.fill" : "mic"))
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(speech.isListening ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: 28, height: 28)
                .background(Circle().fill(hovering ? Color.primary.opacity(0.08) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
    private var label: String {
        if speech.isStarting { return "Starting microphone. Click to cancel." }
        return speech.isListening ? "Stop listening" : "Start listening"
    }
}

private struct StatusStrip: View {
    let notice: Notice
    let perform: (Notice.Action) -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.symbol).foregroundStyle(notice.tone.symbolStyle).accessibilityHidden(true)
            Text(notice.text).foregroundStyle(notice.tone.textStyle).lineLimit(2)
            Spacer()
            if let action = notice.action { Button(action.title) { perform(action) }.controlSize(.small) }
        }
        .font(.system(size: 12)).padding(.horizontal, LauncherMetrics.gutter).padding(.vertical, 9)
    }
}

/// Tone to style. The model chooses the tone; the symbol carries the meaning as well as the colour.
private extension Notice.Tone {
    var symbolStyle: Color {
        switch self { case .warning: return .orange; case .info: return .secondary }
    }
    var textStyle: HierarchicalShapeStyle {
        switch self { case .warning: return .primary; case .info: return .secondary }
    }
}

extension Notification.Name { static let launcherDidOpen = Notification.Name("launcherDidOpen") }
