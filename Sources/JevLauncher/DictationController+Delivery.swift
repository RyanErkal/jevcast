import AppKit
import LauncherCore

extension DictationController {
    struct DeliveryNotice {
        let message: String
        var text: String?
        var error = false
    }

    /// Run recognition and optional cleanup concurrently with the next recording. Only the
    /// insertion is ordered. A late or cancelled result must never touch the next recording.
    func enqueue(_ current: Recording, session: Task<String, Error>, duration: TimeInterval, engineName: String) {
        let previous = lastDelivery
        let id = UUID()
        let timing = PerformanceTrace.start("DictationFinish")
        let delivery = Task { @MainActor [weak self] in
            defer {
                PerformanceTrace.end("DictationFinish", timing)
                self?.completeDelivery(id)
            }
            guard let self, !Task.isCancelled else { session.cancel(); return }
            do {
                let result = try await DictationDeadline.value(of: session, within: self.finishTimeout, message: "Transcription timed out.")
                try Task.checkCancellation()
                let raw = current.prefix + result
                let destination = current.destination
                let focused = await destination.stillFocused(front: self.frontmostApp)
                try Task.checkCancellation()
                let cleaned = focused ? await self.model.cleanDictation(raw, options: current.options, singleLine: destination.singleLine) :
                    LauncherModel.CleanedDictation(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), usedAIWriting: false)
                await previous?.value
                try Task.checkCancellation()
                let text = cleaned.text
                guard !text.isEmpty else {
                    if raw.isEmpty, !current.recovered.isEmpty {
                        self.notices.append(.init(message: "No final transcript. Copy partial text.", text: current.recovered))
                    } else { self.notices.append(.init(message: "No speech heard.")) }
                    return
                }
                let name = engineName + (cleaned.usedAIWriting ? AIWritingStorageKeys.transcriptEngineSuffix : "")
                let entry = Transcript(text: text, date: Date(), duration: duration, target: destination.app.bundleID, engine: name)
                let retention = self.preferences.dictationRetention
                let saved = await self.store.record(entry, retention: retention)
                try Task.checkCancellation()
                // Posting ⌘V during another hold would turn that hold into a shortcut. A new
                // hold can begin even during an AX query, so check again after every suspension.
                let gap = 0.18 - (ProcessInfo.processInfo.systemUptime - self.lastPaste)
                if gap > 0 { try await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000)) }
                repeat {
                    try await self.waitForRelease()
                    guard focused, await destination.stillFocused(front: self.frontmostApp) else {
                        guard !Task.isCancelled else { return }
                        let message = saved ? "Not pasted: app changed. Saved to dictation history." : "Not pasted: the app in front changed."
                        self.notices.append(.init(message: message, text: text))
                        return
                    }
                    try Task.checkCancellation()
                } while self.recording != nil
                switch destination.insert(text, external: self.insertText) {
                case .pasted:
                    if destination.usesClipboard { self.lastPaste = ProcessInfo.processInfo.systemUptime }
                    // Let the pill fade during the caret check. A missed paste still offers Copy.
                    if self.deliveries.count == 1, self.notices.isEmpty, self.recording == nil {
                        self.overlay.show(.completed)
                    }
                    if try await destination.pasteAppearsMissed() { self.notices.append(.init(message: "Paste not confirmed.", text: text)) }
                    else if !saved && retention != .none { self.notices.append(.init(message: "Could not save dictation history.", text: text)) }
                    else if current.retries > 0 { self.notices.append(.init(message: "Microphone changed. Check the text.", text: text)) }
                case .onClipboard: self.notices.append(.init(message: "Copied. Allow Accessibility to paste."))
                case .failed: self.notices.append(.init(message: "Could not insert text.", text: text))
                }
            } catch {
                guard !Task.isCancelled else { return }
                await previous?.value
                guard !Task.isCancelled else { return }
                let partial = current.recovered
                if !partial.isEmpty {
                    let entry = Transcript(text: partial, date: Date(), duration: duration, target: current.destination.app.bundleID, engine: engineName)
                    _ = await self.store.record(entry, retention: self.preferences.dictationRetention)
                }
                guard !Task.isCancelled else { return }
                let message = error is CancellationError ? "Transcription interrupted." : error.localizedDescription
                if partial.isEmpty { self.notices.append(.init(message: message, error: true)) }
                else { self.notices.append(.init(message: message + " Copy partial text.", text: partial)) }
            }
            try? await self.waitForRelease()
        }
        deliveries[id] = delivery
        lastDelivery = delivery
    }

    private func waitForRelease() async throws {
        while recording != nil {
            try Task.checkCancellation()
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        try Task.checkCancellation()
    }

    private func completeDelivery(_ id: UUID) {
        guard deliveries.removeValue(forKey: id) != nil, deliveries.isEmpty else { return }
        lastDelivery = nil
        guard recording == nil else { return }
        presentDeliveryNotices()
    }

    func presentDeliveryNotices() {
        defer { notices.removeAll() }
        guard let first = notices.first else { return }
        let text = notices.compactMap(\.text).joined(separator: "\n")
        let message = notices.count == 1 ? first.message : "\(notices.count) dictations need attention. " + first.message
        if !text.isEmpty { overlay.offerCopy(text, message: message) }
        else { overlay.show(first.error ? .error(message) : .message(message)) }
    }
}
