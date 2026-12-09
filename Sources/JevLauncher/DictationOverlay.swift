import AppKit
import SwiftUI

/// Overlay surface used by `DictationController`, so tests can observe phases without showing panels.
@MainActor
protocol DictationOverlaying: AnyObject {
    func show(_ phase: DictationOverlay.Phase)
    func hide()
}

/// A small pill near the bottom of the screen while dictation records or transcribes.
/// Non-activating, so the app in front keeps focus and receives the paste.
@MainActor
final class DictationOverlay: DictationOverlaying {
    enum Phase: Equatable {
        case recording, transcribing
        case status(String)
        case message(String)
        case error(String)
    }
    private final class State: ObservableObject { @Published var phase: Phase = .recording }
    private let state = State()
    private var panel: NSPanel?
    private var hosting: NSHostingView<Pill>?
    private var hideTask: Task<Void, Never>?

    func show(_ phase: Phase) {
        hideTask?.cancel()
        state.phase = phase
        let panel = self.panel ?? makePanel()
        self.panel = panel
        resize(panel)
        position(panel)
        panel.orderFrontRegardless()
        switch phase {
        case .error, .message:
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                self?.hide()
            }
        case .recording, .transcribing, .status: break
        }
    }

    func hide() {
        hideTask?.cancel()
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let view = NSHostingView(rootView: Pill(state: state))
        hosting = view
        panel.contentView = view
        return panel
    }

    private func resize(_ panel: NSPanel) {
        guard let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        let fit = hosting.fittingSize
        let width = min(max(ceil(fit.width), 140), 560)
        let height = max(ceil(fit.height), 40)
        panel.setContentSize(NSSize(width: width, height: height))
    }

    private func position(_ panel: NSPanel) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.main
            ?? NSScreen.screens.first { $0.frame.contains(pointer) }
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: visible.midX - panel.frame.width / 2, y: visible.minY + 48))
    }

    private struct Pill: View {
        @ObservedObject var state: State
        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(text)
                    .font(.callout)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(minWidth: 140, maxWidth: 560, minHeight: 36)
            .background(.regularMaterial, in: Capsule())
        }
        private var symbol: String {
            switch state.phase {
            case .recording: return "mic.fill"
            case .transcribing: return "waveform"
            case .status: return "arrow.down.circle"
            case .message: return "doc.on.clipboard"
            case .error: return "exclamationmark.triangle.fill"
            }
        }
        private var tint: Color {
            switch state.phase {
            case .recording: return .red
            case .error: return .orange
            default: return .secondary
            }
        }
        private var text: String {
            switch state.phase {
            case .recording: return "Listening…"
            case .transcribing: return "Transcribing…"
            case .status(let text), .message(let text), .error(let text): return text
            }
        }
    }
}
