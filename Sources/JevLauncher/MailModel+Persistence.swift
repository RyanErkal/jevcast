import Foundation
import LauncherCore

extension MailModel {
    /// Coalesce typing, but checkpoint even during a long uninterrupted burst. Take the latest
    /// snapshot when the timer fires, not a fresh copy of the entire journal for every key.
    func persistComposition() {
        guard draftStore != nil else { return }
        compositionRevision &+= 1
        guard persistenceProblem == nil else { return }
        let now = ContinuousClock.now
        let deadline = autosaveDeadline ?? now.advanced(by: .seconds(2))
        autosaveDeadline = deadline
        persistenceWork?.cancel()
        persistenceWork = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(until: min(deadline, now.advanced(by: .milliseconds(250))), clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.persistenceWork = nil
                try await self.saveCompositionAsync()
            } catch { /* saveCompositionAsync reports the failure; cancellation is quiet. */ }
        }
    }

    /// Saves the current composition state after canceling a pending debounce. Capture happens
    /// before the first await, which prevents a concurrent edit from changing a forced send-state
    /// checkpoint. `MailDraftStore` orders this write after any already-admitted autosave.
    func saveCompositionAsync(to store: MailDraftStore? = nil) async throws {
        persistenceWork?.cancel()
        persistenceWork = nil
        autosaveDeadline = nil
        guard let store = store ?? draftStore else { return }
        // A failed load must not overwrite the unread file with a new empty snapshot.
        if let persistenceProblem { throw LauncherError(persistenceProblem) }
        let snapshot = compositionSnapshot()
        let revision = compositionRevision
        do {
            try await store.saveAsync(snapshot)
            if store === draftStore, revision == compositionRevision {
                savedCompositionRevision = revision
                if draftWriteError != nil { draftWriteError = nil }
            }
        } catch {
            if store === draftStore, revision == compositionRevision, !(error is CancellationError) {
                draftWriteError = error.localizedDescription
            }
            throw error
        }
    }

    var needsQuitCheckpoint: Bool {
        savingDraft || sending || (draftStore != nil && savedCompositionRevision != compositionRevision)
    }

    /// Flush the open editor too, including edits made while a preceding write was in flight.
    /// An unsuccessful or obsolete write cannot authorize termination.
    func prepareMailForQuit() async -> Bool {
        await finishDraftCheckpoint()
        guard needsQuitCheckpoint else { return true }
        do {
            try await saveCompositionAsync()
            return !needsQuitCheckpoint
        } catch {
            banner = "Mail could not save your changes. " + error.localizedDescription
            return false
        }
    }

    /// Synchronous save retained for deterministic startup and existing non-async callers. New
    /// production send/close paths should use `saveCompositionAsync`.
    func saveComposition(to store: MailDraftStore? = nil) throws {
        persistenceWork?.cancel(); persistenceWork = nil
        guard let store = store ?? draftStore else { return }
        // A failed load must not overwrite the unread file with a new empty snapshot.
        if let persistenceProblem { throw LauncherError(persistenceProblem) }
        try store.save(compositionSnapshot())
    }

    private func compositionSnapshot() -> MailDraftStore.Snapshot {
        .init(active: draft, unsent: unsent, deliveries: deliveries, activeSetAside: draft != nil && draftSetAside ? true : nil)
    }

    func recordDelivery(_ draft: Draft, state: MailDelivery.State, note: String? = nil) {
        if let index = deliveries.firstIndex(where: { $0.id == draft.id }) {
            deliveries[index].state = state; deliveries[index].note = note
            if state == .queued {
                deliveries[index].subject = draft.subject
                deliveries[index].recipient = draft.to
                deliveries[index].date = Date()
            }
            deliveries[index].draft = [.sent, .sentCopyPending, .appleMailQueued, .undone].contains(state) ? nil : draft
        } else {
            deliveries.append(.init(id: draft.id, draft: [.sent, .sentCopyPending, .appleMailQueued, .undone].contains(state) ? nil : draft, subject: draft.subject, recipient: draft.to,
                                    date: Date(), state: state, note: note))
        }
        // An accepted delivery may be the only durable cleanup pointer after a journal failure.
        // Keep it until every exact server-draft reference has been cleared.
        let completed = deliveries.filter {
            [.sent, .undone].contains($0.state) && ($0.serverDraftCleanupReferences?.isEmpty ?? true)
        }
        if completed.count > 30 {
            let old = Set(completed.prefix(completed.count - 30).map(\.id))
            deliveries.removeAll { old.contains($0.id) }
        }
    }

    /// Open Draft and Allow Resend in Outbox. They open the newest local copy of the draft (open,
    /// set aside, or saved), so edits made after the failed send stay; the copy the send kept is
    /// used only when there is no other. Allow Resend applies to that newest copy.
    func restoreDelivery(_ delivery: MailDelivery, allowResend: Bool = false) {
        guard let current = deliveries.first(where: { $0.id == delivery.id }),
              current.date == delivery.date, current.state == delivery.state,
              [.failed, .uncertain].contains(current.state), current.state != .uncertain || allowResend,
              let kept = current.draft else { return }
        var recovered = latestLocalDraft(delivery.id) ?? kept
        if allowResend { recovered.uncertainSend = false }
        if draft?.id == recovered.id {
            draft = recovered
            reopenDraft()
        } else {
            guard startDraft(recovered) else { return }
        }
        unsent.removeAll { $0.id == recovered.id }
        if allowResend { recordDelivery(recovered, state: .failed, note: "You confirmed this message was not sent.") }
    }

    /// The newest copy of a draft on this Mac, by its ID: the open or set-aside draft, then a
    /// saved one. Nil when only Outbox's copy is left.
    func latestLocalDraft(_ id: UUID) -> Draft? {
        if let draft, draft.id == id { return draft }
        return unsent.last { $0.id == id }?.draft
    }
}
