import AppKit
import SwiftUI

@MainActor
protocol DictationOverlaying: AnyObject {
    func show(_ phase: DictationOverlay.Phase, meter: DictationMeter?)
    func offerCopy(_ text: String, message: String)
    func hide()
}

extension DictationOverlaying {
    func show(_ phase: DictationOverlay.Phase) { show(phase, meter: nil) }
    func offerCopy(_ text: String, message: String) { show(.message(message)) }
}

/// The bottom panel is always click-through. Only a recovery notice above can offer a button.
@MainActor
final class DictationOverlay: DictationOverlaying {
    enum Phase: Equatable {
        case starting, recording, transcribing, completed
        case status(String), message(String), error(String)
    }

    private var playback: DictationPillPlayback?
    private var panel: NSPanel?
    private var hosting: NSHostingView<LiveDictationPill>?
    private var notice: NSPanel?
    private var hideTask: Task<Void, Never>?

    func show(_ phase: Phase, meter: DictationMeter?) {
        let now = ProcessInfo.processInfo.systemUptime
        switch phase {
        case .starting:
            present(.init(phase: .starting, since: now))
        case .recording:
            present(.init(phase: .recording, since: now, meter: meter))
        case .transcribing:
            present(.init(phase: .processing, since: now, meter: playback?.meter))
        case .completed:
            guard var current = playback, current.phase == .processing else { return }
            let duration = current.complete(at: now)
            present(current)
            hide(after: duration)
        case .status(let message):
            showNotice(message, symbol: "arrow.down.circle")
        case .message(let message), .error(let message):
            hide()
            showNotice(message, symbol: phase == .error(message) ? "exclamationmark.triangle.fill" : "doc.on.clipboard")
            hide(after: 2.5)
        }
    }

    func offerCopy(_ text: String, message: String) {
        hide()
        showNotice(message, symbol: "doc.on.clipboard") { [weak self] in
            copyText(text)
            self?.show(.message("Copied."))
        }
        hide(after: 12)
    }

    func hide() {
        clearNotice()
        panel?.orderOut(nil)
        hosting?.rootView = LiveDictationPill(playback: nil)
        playback = nil
    }

    private func clearNotice() {
        hideTask?.cancel()
        hideTask = nil
        notice?.orderOut(nil)
        notice = nil
    }

    private func hide(after delay: TimeInterval) {
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private func present(_ next: DictationPillPlayback) {
        clearNotice()
        let view = LiveDictationPill(playback: next)
        if let hosting {
            hosting.rootView = view
        } else {
            let hosting = NSHostingView(rootView: view)
            let panel = makePanel(size: DictationPill.size)
            hosting.sizingOptions = []
            panel.contentView = hosting
            self.hosting = hosting
            self.panel = panel
        }
        playback = next
        guard let panel else { return }
        if !panel.isVisible || next.phase == .starting {
            if let frame = visibleFrame {
                // Place the capsule 24 points above the Dock, excluding the shadow margin.
                let origin = NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 24 - (panel.frame.height - 34) / 2)
                panel.setFrameOrigin(origin)
            }
            panel.orderFrontRegardless()
        }
    }

    private var visibleFrame: NSRect? {
        let screen = NSScreen.main ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        return (screen ?? NSScreen.screens.first)?.visibleFrame
    }

    private func makePanel(size: NSSize) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return panel
    }

    private func showNotice(_ message: String, symbol: String, copy: (() -> Void)? = nil) {
        clearNotice()
        let content = NSHostingView(rootView: HStack(spacing: 8) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420)
            if let copy { Button("Copy", action: copy).controlSize(.small) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15)))
        let panel = makePanel(size: content.fittingSize)
        panel.contentView = content
        panel.hasShadow = true
        panel.ignoresMouseEvents = copy == nil
        if let frame = visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - panel.frame.height - 24))
        }
        notice = panel
        panel.orderFrontRegardless()
    }
}
