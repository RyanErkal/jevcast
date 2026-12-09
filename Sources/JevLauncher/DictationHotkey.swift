import AppKit
import Carbon
import LauncherCore

/// Watches Right Command for hold-to-dictate. The decisions live in `DictationHold`.
/// Global key monitors need Accessibility; without it only the app's own windows are seen.
@MainActor
final class DictationHotkey {
    private var machine = DictationHold()
    private var monitors: [Any] = []
    private var releaseCheck: Timer?
    private let onOutput: (DictationHold.Output) -> Void
    private let isAppActive: () -> Bool
    private let isSecureInput: () -> Bool
    /// NX_DEVICELCMDKEYMASK: set while the left Command key is down.
    static let leftCommandMask: UInt = 0x08
    /// NX_DEVICERCMDKEYMASK: set while the right Command key is down.
    static let rightCommandMask: UInt = 0x10
    /// Modifiers that turn a Right Command press into a shortcut chord instead of dictation.
    private static let chordModifiers: NSEvent.ModifierFlags = [.shift, .control, .option]

    init(isAppActive: (@MainActor () -> Bool)? = nil,
         isSecureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
         onOutput: @escaping (DictationHold.Output) -> Void) {
        self.isAppActive = isAppActive ?? { NSApp.isActive }
        self.isSecureInput = isSecureInput
        self.onOutput = onOutput
    }

    var isRunning: Bool { !monitors.isEmpty }

    func start() {
        guard monitors.isEmpty else { return }
        // A click counts as a chord too, so ⌘-click selects without recording.
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event); return event
        }) { monitors.append(local) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        releaseCheck?.invalidate(); releaseCheck = nil
        if machine.isHolding { onOutput(.cancel) }
        machine = DictationHold()
    }

    func handle(_ event: NSEvent) {
        // Only key events have a key code. Asking a mouse event for one raises an exception, and
        // an exception in the local monitor drops the click before any Jevcast window gets it.
        let isKey = event.type == .flagsChanged || event.type == .keyDown
        handleEvent(type: event.type, keyCode: isKey ? event.keyCode : 0, modifierFlags: event.modifierFlags, timestamp: event.timestamp)
    }

    func handleEvent(type: NSEvent.EventType, keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        if type == .flagsChanged, keyCode == DictationHold.rightCommandKeyCode {
            let down = modifierFlags.rawValue & Self.rightCommandMask != 0
            if down {
                // Another modifier already down (such as ⇧⌘ or ⌥⌘), or Secure Input hiding keyDown events in another app.
                let hasOtherModifier = !modifierFlags.intersection(Self.chordModifiers).isEmpty
                    || (modifierFlags.rawValue & Self.leftCommandMask) != 0
                if hasOtherModifier || (!isAppActive() && isSecureInput()) {
                    deliver(.otherKey)
                    return
                }
            }
            deliver(.rightCommand(down: down, at: timestamp))
        } else {
            deliver(.otherKey)
        }
    }

    private func deliver(_ input: DictationHold.Event) {
        if let output = machine.handle(input) { onOutput(output) }
        watchRelease()
    }

    /// Monitors miss the release in some cases, such as while another app uses secure input.
    /// While a hold records, check the keyboard itself: no Command key down means it ended.
    private func watchRelease() {
        guard machine.isHolding else { releaseCheck?.invalidate(); releaseCheck = nil; return }
        guard releaseCheck == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // The current keys, read from the window server whichever app is in front.
                self?.checkRelease(commandDown: NSEvent.modifierFlags.contains(.command), now: ProcessInfo.processInfo.systemUptime)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        releaseCheck = timer
    }

    func checkRelease(commandDown: Bool, now: TimeInterval) {
        guard machine.isHolding, !commandDown else { return }
        // During Secure Input, keyDown chords were hidden and the 0.25 s timer exceeds minimumHold: cancel instead of pasting.
        if !isAppActive() && isSecureInput() {
            deliver(.otherKey)
        } else {
            deliver(.rightCommand(down: false, at: now))
        }
    }
}
