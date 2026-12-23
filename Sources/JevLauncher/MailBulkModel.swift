import Foundation
import LauncherCore

extension MailModel {
    var bulkMoveDestinations: [MailMailbox] { moveDestinations(for: selectedMessages) }

    func moveMessage(_ rowID: Int64, to destination: MailMailbox) {
        guard messages.contains(where: { $0.rowID == rowID }) else { return }
        select(rowID, byUser: false)
        move(to: destination)
    }

    var selectedMessages: [MailSummary] {
        let selected = selectedMessageIDs
        return messages.filter { selected.contains($0.rowID) }
    }

    func setSelectedMessageIDs(_ ids: Set<Int64>) {
        let loaded = Set(messages.map(\.rowID))
        let next = ids.intersection(loaded)
        let added = next.subtracting(selectedMessageIDs)
        selectedMessageIDs = next
        if let first = added.first { selectionAnchorID = first }
        else if selectionAnchorID.map(next.contains) != true { selectionAnchorID = next.first }
        if let current = selectedID, next.contains(current) { return }
        select(next.sorted().last, byUser: false)
    }

    func clearSelection() { selectedMessageIDs.removeAll(); selectionAnchorID = nil }

    func toggleMessageSelection(_ rowID: Int64) {
        guard messages.contains(where: { $0.rowID == rowID }) else { return }
        var next = selectedMessageIDs
        if !next.insert(rowID).inserted { next.remove(rowID) }
        selectedMessageIDs = next
        selectionAnchorID = rowID
        select(rowID, byUser: false)
    }

    func selectMessageRange(to rowID: Int64) {
        guard let anchor = selectionAnchorID ?? selectedID,
              let start = messages.firstIndex(where: { $0.rowID == anchor }),
              let end = messages.firstIndex(where: { $0.rowID == rowID }) else {
            toggleMessageSelection(rowID)
            return
        }
        let range = start <= end ? start...end : end...start
        selectedMessageIDs.formUnion(messages[range].map(\.rowID))
        selectionAnchorID = rowID
        select(rowID, byUser: false)
    }

    /// Selects only rows currently loaded in the launcher. It never implies selecting future pages.
    func selectAllLoaded() {
        selectedMessageIDs = Set(messages.map(\.rowID))
        selectionAnchorID = messages.last?.rowID
        select(messages.last?.rowID, byUser: false)
    }

    func bulkSnapshots() -> [MailBulkSnapshot] {
        selectedMessages.compactMap { message in
            guard let source = actionBox(message) else { return nil }
            return MailBulkSnapshot(message: message, sourceMailboxID: source.rowID, accountID: source.accountID,
                                    expectedMessageID: conversationHeaders[message.rowID]?.messageID)
        }
    }

    /// Runs one operation over an immutable reviewed snapshot. No bulk operation passes the
    /// permanent-delete flag; Trash remains reversible by moving back to the reviewed folder.
    func bulk(_ operation: MailBulkOperation) {
        guard !bulkBusy else { return }
        let reviewed = bulkSnapshots()
        guard !reviewed.isEmpty else { banner = "Select one or more messages first."; return }
        if let refusal = bulkRefusal(operation) { banner = refusal; return }
        bulkBusy = true
        bulkResult = nil
        let boxes = mailboxes
        bulkWork = Task { @MainActor [weak self] in
            guard let self else { return }
            var errors: [Int64: Error] = [:]
            for snapshot in reviewed {
                do { try await self.verifyBulkSnapshot(snapshot, boxes: boxes) } catch { errors[snapshot.message.rowID] = error }
            }
            errors.merge(await self.performBulk(operation, on: reviewed.filter { errors[$0.message.rowID] == nil }, boxes: boxes)) { first, _ in first }
            let succeeded = reviewed.filter { errors[$0.message.rowID] == nil }
            let failures = reviewed.compactMap { snapshot in errors[snapshot.message.rowID].map { MailBulkFailure(snapshot: snapshot, reason: $0.localizedDescription) } }
            let result = MailBulkResult(operation: operation, reviewed: reviewed, succeeded: succeeded,
                                        failures: failures, undoable: succeeded)
            self.bulkResult = result
            self.bulkBusy = false
            self.bulkUndoAvailable = !succeeded.isEmpty
            self.selectedMessageIDs.subtract(succeeded.map(\.message.rowID))
            if failures.isEmpty {
                self.banner = "Updated \(succeeded.count) message\(succeeded.count == 1 ? "" : "s")."
            } else {
                self.banner = "Updated \(succeeded.count) of \(reviewed.count) messages. \(failures.count) failed; nothing was retried automatically."
            }
            self.reload(keepSelection: true)
        }
    }

    private func verifyBulkSnapshot(_ snapshot: MailBulkSnapshot, boxes: [MailMailbox]) async throws {
        guard let box = boxes.first(where: { $0.rowID == snapshot.sourceMailboxID }), box.accountID == snapshot.accountID else {
            throw LauncherError("The reviewed mailbox is no longer available.")
        }
        guard let expected = snapshot.expectedMessageID else { return }
        guard case .ready(let root) = MailStore.status(),
              let detail = await Task.detached(priority: .userInitiated, operation: { MailStore.message(root: root, mailbox: box, rowID: snapshot.message.rowID) }).value,
              detail.header("Message-ID") == expected else {
            throw LauncherError("The reviewed message changed. Open it again before changing it.")
        }
    }

    /// Runs the operation on every snapshot, and returns an error for each message it did not change.
    private func performBulk(_ operation: MailBulkOperation, on snapshots: [MailBulkSnapshot], boxes: [MailMailbox]) async -> [Int64: Error] {
        var failures: [Int64: Error] = [:], items: [MailActions.Item] = [], groups: [Int64: (box: MailMailbox, items: [MailActions.Item])] = [:]
        for snapshot in snapshots {
            let row = snapshot.message.rowID
            guard let source = boxes.first(where: { $0.rowID == snapshot.sourceMailboxID }) else {
                failures[row] = LauncherError("The reviewed mailbox is no longer available."); continue
            }
            items.append((snapshot.message, source))
            let destination: MailMailbox
            switch operation {
            case .archive:
                guard let archive = MailMailbox.archive(for: source.accountID, in: boxes), archive.rowID != source.rowID else {
                    failures[row] = LauncherError("This account has no Archive mailbox."); continue
                }
                destination = archive
            case .move(let mailboxID):
                guard let folder = boxes.first(where: { $0.rowID == mailboxID }), folder.accountID == source.accountID else {
                    failures[row] = LauncherError("Messages move only within one account."); continue
                }
                destination = folder
            case .markRead, .flag, .trash: continue
            }
            groups[destination.rowID, default: (destination, [])].items.append((snapshot.message, source))
        }
        switch operation {
        case .markRead(let read): failures.merge(await MailActions.setRead(read, items)) { first, _ in first }
        case .flag(let flagged): failures.merge(await MailActions.setFlagged(flagged, items)) { first, _ in first }
        case .trash: failures.merge(await MailActions.delete(items)) { first, _ in first }
        case .archive, .move:
            for group in groups.values { failures.merge(await MailActions.move(group.items, to: group.box)) { first, _ in first } }
        }
        return failures
    }

    /// Reverses only successful actions from the exact previous result. A later source change
    /// causes an item to fail instead of overwriting newer user work.
    /// `record` is a change's own Undo record; without it, the last bulk action is undone.
    func undoBulk(_ record: MailBulkResult? = nil) {
        guard let result = record ?? bulkResult, !bulkBusy, !result.undoable.isEmpty else { return }
        bulkBusy = true
        let boxes = mailboxes
        bulkWork = Task { @MainActor [weak self] in
            guard let self else { return }
            let failures = await self.undoBulkItems(result.operation, result.undoable.reversed(), boxes: boxes)
            let failed = failures.count
            self.stopHiding(result.undoable.map(\.message.rowID).filter { failures[$0] == nil })
            let restored = result.undoable.count - failed
            self.bulkBusy = false
            if record == nil || self.bulkResult == result { self.bulkUndoAvailable = false }
            self.banner = failed == 0 ? "Undid \(restored) message\(restored == 1 ? "" : "s")." : "Undid \(restored) messages; \(failed) could not be restored safely."
            self.reload(keepSelection: true)
        }
    }

    private func undoBulkItems(_ operation: MailBulkOperation, _ snapshots: [MailBulkSnapshot], boxes: [MailMailbox]) async -> [Int64: Error] {
        var failures: [Int64: Error] = [:], states: [Bool: [MailActions.Item]] = [:]
        var moves: [(snapshot: MailBulkSnapshot, current: MailMailbox, original: MailMailbox)] = []
        for snapshot in snapshots {
            let row = snapshot.message.rowID
            guard let source = boxes.first(where: { $0.rowID == snapshot.sourceMailboxID }) else {
                failures[row] = LauncherError("The original mailbox is unavailable."); continue
            }
            let current: MailMailbox?
            switch operation {
            case .markRead(let read):
                if let back = Self.undoneState(read, was: snapshot.message.read) { states[back, default: []].append((snapshot.message, source)) }
                continue
            case .flag(let flagged):
                if let back = Self.undoneState(flagged, was: snapshot.message.flagged) { states[back, default: []].append((snapshot.message, source)) }
                continue
            case .archive: current = MailMailbox.archive(for: source.accountID, in: boxes)
            case .move(let mailboxID): current = boxes.first { $0.rowID == mailboxID }
            case .trash: current = boxes.first { $0.accountID == source.accountID && $0.role == .trash }
            }
            guard let current else { failures[row] = LauncherError("The mailbox the message moved to is unavailable."); continue }
            moves.append((snapshot, current, source))
        }
        for (value, items) in states {
            if case .markRead = operation { failures.merge(await MailActions.setRead(value, items)) { first, _ in first } }
            else { failures.merge(await MailActions.setFlagged(value, items)) { first, _ in first } }
        }
        if let moveBackAction {
            for move in moves { do { try await moveBackAction(move.snapshot, move.current, move.original) } catch { failures[move.snapshot.message.rowID] = error } }
        } else if !moves.isEmpty {
            failures.merge(await MailActions.moveBack(moves)) { first, _ in first }
        }
        return failures
    }

    /// What Undo of a read or flag change sets on one message: the value it had before, or nil
    /// when the change did not change it, so a message that was already read stays read.
    nonisolated static func undoneState(_ applied: Bool, was previous: Bool) -> Bool? {
        applied == previous ? nil : previous
    }
}
