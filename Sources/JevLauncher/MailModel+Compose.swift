import Foundation
import LauncherCore

/// Writing and sending. One draft is open at a time, and a draft with text is never replaced.
/// A sent draft waits for Undo, then goes to Mail after any earlier send. A draft that did not go
/// comes back, or waits in `unsent` while another draft is open.
extension MailModel {
    // MARK: Starting a draft

    /// New messages, replies, and forwards start with the sending account's signature.
    func compose(to address: String = "") { startDraft(Draft(to: address, signsAutomatically: true), generated: true) }

    func reply(all: Bool) {
        guard let message = selected, !refuses(all ? .replyAll : .reply) else { return }
        noteUserAction()
        let subject = message.subject.lowercased().hasPrefix("re:") ? message.subject : "Re: " + message.subject
        startDraft(Draft(mode: .reply(all: all), to: message.senderAddress, subject: subject, original: message, source: loadedSource(message),
                         signsAutomatically: true), generated: true)
    }

    func forward() {
        guard let message = selected, !refuses(.forward) else { return }
        noteUserAction()
        let subject = message.subject.lowercased().hasPrefix("fwd:") ? message.subject : "Fwd: " + message.subject
        if startDraft(Draft(mode: .forward, subject: subject, original: message, source: loadedSource(message), signsAutomatically: true),
                      generated: true) {
            captureForwardAttachments()
        }
    }

    /// Opens `new` in the composer. An open draft you changed stays: a view that hid it shows it
    /// again, with a note. A draft you closed (set aside) never blocks a new one: it stays in
    /// Drafts and the new one opens. Switching editors must not end an earlier send's Undo time.
    /// `generated` is true for a draft Jevcast fills in itself (new, reply, forward, mail link), so
    /// Escape can drop it while you change nothing.
    @discardableResult
    func startDraft(_ new: Draft, generated: Bool = false) -> Bool {
        if let draft, draft.id != new.id {
            if draftSetAside || composeWindow != nil {
                if draft.needsKeeping {
                    // The closed draft is the newest copy: it replaces any older one with its ID.
                    // A draft that did not go keeps its warning; only a draft you closed is quiet.
                    let problem = deliveryProblem(draft)
                    unsent.removeAll { $0.id == draft.id }
                    unsent.append(Unsent(draft: draft, reason: problem ?? "Saved in Drafts.", kept: problem == nil ? true : nil))
                }
            } else if draft.needsKeeping {
                banner = "Finish or discard your open \(draft.noun) first."
                draftNudge += 1
                return false
            }
        }
        var chosen = new
        if chosen.fromAccountID == nil { selectInitialSender(&chosen) }
        chosen.fillRecipients()
        // A draft opened again already has its signature; this changes nothing then.
        applyAutomaticSignature(&chosen)
        // Only a draft Jevcast fills in now may close without a copy. A draft opened again,
        // restored, or imported always counts as changed.
        if generated { chosen.markGenerated() } else { chosen.generated = nil }
        // A kept draft that opens again leaves the saved list; it is the open draft now.
        unsent.removeAll { $0.id == chosen.id && $0.kept == true }
        draft = chosen
        if place == .outbox { place = .drafts }
        return true
    }

    /// The selected message's text, when it is `message` and has loaded.
    private func loadedSource(_ message: MailSummary) -> Draft.Source? {
        guard selectedID == message.rowID, selected?.mailbox == message.mailbox,
              selected?.messageKey == message.messageKey, selected?.date == message.date, let detail else { return nil }
        return Draft.Source(rowID: message.rowID, message: detail, html: detailHTML)
    }

    /// Keeps the answered message's text with its draft once it loads, such as after a quick R.
    func captureSource(_ rowID: Int64) {
        guard let draft, draft.source == nil, draft.original?.rowID == rowID, let message = draft.original,
              let source = loadedSource(message) else { return }
        // Filled in by Jevcast before you changed anything: it still counts as untouched.
        let untouched = draft.isUntouched
        var ready = draft
        ready.source = source
        if !ready.senderWasChosen { selectInitialSender(&ready) }
        ready.fillRecipients()
        applyAutomaticSignature(&ready)
        if untouched { ready.markGenerated() }
        self.draft = ready
        if ready.mode == .forward { captureForwardAttachments() }
    }

    /// The Discard button or ⇧⌘⌫. A draft with text needs a second press, and the footer says so.
    /// Escape never discards; it closes the composer and keeps the draft (`closeDraft`).
    /// Returns true when the draft closed.
    @discardableResult
    func discardDraft() -> Bool {
        guard let draft else { return true }
        // The same rule as Escape: any change, such as a Bcc alone, asks first.
        if draft.needsKeeping, !discardArmed {
            discardArmed = true
            composeNote = "Click Discard or press ⇧⌘⌫ again to discard this \(draft.noun)."
            return false
        }
        self.draft = nil
        serverDrafts.discard(draft)
        Task { do { try await saveCompositionAsync() } catch { banner = error.localizedDescription } }
        return true
    }

    /// Escape on the composer, or a click on another message: closes it and keeps the draft. Only
    /// a draft still exactly as Jevcast filled it in closes without a saved copy; a change to any
    /// field, also To, Bcc, or Subject alone, keeps it.
    func closeDraft() {
        guard let draft, !draftSetAside else { return }
        if draft.needsKeeping { setDraftAside() } else { discardDraft() }
    }

    /// Closes the composer and keeps the draft. It is saved at once; once it is on disk, a note
    /// offers to open it again. A failed write says so, and the draft stays here.
    func setDraftAside() {
        guard let draft, !draftSetAside else { return }
        discardArmed = false
        composeNote = nil
        draftSetAside = true
        guard draft.needsKeeping else { return }
        let id = draft.id, ticket = UUID()
        draftCheckpointTicket = ticket
        draftCheckpoint = Task { @MainActor [weak self] in
            do {
                try await self?.saveCompositionAsync()
                // Opened again or replaced meanwhile: the note has nothing to say.
                if let self, self.draftCheckpointTicket == ticket, self.draftSetAside, self.draft?.id == id,
                   self.draftWriteError == nil, self.compositionRevision == self.savedCompositionRevision {
                    self.draftNote = "Draft saved."
                }
            } catch {
                guard self?.draftCheckpointTicket == ticket else { return }
                self?.draftNote = nil
                self?.banner = "The draft could not be saved: " + error.localizedDescription
            }
            if self?.draftCheckpointTicket == ticket { self?.draftCheckpoint = nil; self?.draftCheckpointTicket = nil }
        }
    }

    /// True while the write of a draft you closed runs.
    var savingDraft: Bool { draftCheckpoint != nil }

    /// For quitting: returns when the newest write of a draft you closed is done.
    func finishDraftCheckpoint() async { await draftCheckpoint?.value }

    /// Shows the kept draft in the composer again, such as from the note's Open button.
    func reopenDraft() {
        draftNote = nil
        guard draft != nil else { return }
        draftSetAside = false
        draftNudge += 1
    }

    /// Drafts that did not go, without the ones you only closed and kept. A draft whose send
    /// failed or may have gone keeps its warning, also when it was closed and kept, and also while
    /// it is the draft you closed with Escape (set aside, not yet in the saved list).
    var notSent: [Unsent] {
        var list = unsent.filter { $0.kept != true || deliveryProblem($0.draft) != nil }
        if let draft, draftSetAside, let problem = deliveryProblem(draft), !list.contains(where: { $0.id == draft.id }) {
            list.append(Unsent(draft: draft, reason: problem))
        }
        return list
    }

    /// Why `draft` did not go, while Outbox records a failed or uncertain send for it. Nil otherwise.
    func deliveryProblem(_ draft: Draft) -> String? {
        let record = deliveries.last { $0.id == draft.id && [.failed, .uncertain].contains($0.state) }
        if draft.uncertainSend { return record?.note ?? "This message may already be sent. Check Sent before resending." }
        return record.map { $0.note ?? "Not sent." }
    }

    /// Brings back the oldest draft that did not go, unless a draft with text is open.
    func showUnsent() {
        guard let first = notSent.first else { return }
        // The draft you closed is this one: it shows again as it is.
        if first.id == draft?.id, draftSetAside { reopenDraft(); return }
        guard startDraft(first.draft) else { return }
        unsent.removeAll { $0.id == first.id }
    }

    // MARK: Sending

    /// Checks the draft, then sends it after the undo time. The draft leaves the screen at once.
    /// Returns why nothing was sent; the composer's footer shows it.
    @discardableResult
    func send() -> String? {
        guard let draft else { return nil }
        if let problem = refusal(draft) {
            composeNote = problem
            return problem
        }
        // A message still in its undo time goes first.
        sendPendingNow()
        recordDelivery(draft, state: .queued)
        unsent.removeAll { $0.id == draft.id }
        queue(draft, box: draft.original.flatMap(actionBox))
        self.draft = nil
        banner = nil
        return nil
    }

    private func refusal(_ draft: Draft) -> String? {
        if attachmentsLoading[draft.id] != nil { return "Wait for the attachments to finish loading." }
        if let delivery = deliveries.last(where: { $0.id == draft.id }) {
            switch delivery.state {
            case .queued, .sending, .sent, .sentCopyPending, .appleMailQueued:
                return "This message was already submitted. Check Outbox before sending another copy."
            case .uncertain:
                return "This message may already be sent. Check Sent before resending."
            case .failed, .undone: break
            }
        }
        if scheduledDraftIsProtected(draft.id) { return "This draft is held in Scheduled. Review or cancel it there before sending." }
        if aiWritingBusy { return "Wait until AI writing finishes." }
        if let problem = draft.sendProblem { return problem }
        if let persistenceProblem { return "Nothing was sent. " + persistenceProblem }
        if draft.backend == MailBackend.jevcast.rawValue, draft.mode == .forward,
           let source = draft.source, !source.message.attachments.isEmpty, source.forwardAttachments == nil {
            return "Wait until the original attachments have loaded."
        }
        if draft.backend != MailBackend.current.rawValue { return "This draft uses another mail source. Select its source in Settings › Mail before sending." }
        guard let sender = senders.first(where: { $0.accountID == draft.fromAccountID && $0.address.caseInsensitiveCompare(draft.fromAddress ?? "") == .orderedSame }) else {
            return "Select an available sending account."
        }
        guard sender.canSend(backend: MailBackend.current) else {
            return "This provider alias is no longer authorized. Choose the account address or a confirmed provider-authorized alias."
        }
        // Jevcast's own accounts answer from the copy kept with the draft, so a message archived
        // during the undo time still gets its reply. Apple Mail needs the message in its mailbox.
        if draft.mode != .new, draft.backend != MailBackend.jevcast.rawValue, draft.original.flatMap(actionBox) == nil {
            return "The message to answer is no longer in the list."
        }
        return nil
    }

    /// Waits for the undo time, then for any earlier send, then sends. Undo takes it back while it waits.
    private func queue(_ draft: Draft, box: MailMailbox?) {
        let ticket = UUID(), delay = undoDelay, action = submitDraft
        pendingSend = draft; pendingTicket = ticket
        sendsAt = Date().addingTimeInterval(delay)
        sendsInFlight += 1
        let timer = Task { if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } }
        undoTimer = timer
        let previous = sendTask
        sendTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var checkpointError: Error?
            do { try await self.saveCompositionAsync() }
            catch { checkpointError = error; timer.cancel() }
            await timer.value
            if self.pendingTicket == ticket { self.pendingSend = nil; self.pendingTicket = nil; self.sendsAt = nil; self.undoTimer = nil }
            // Undone. It still waits for earlier sends, so waiting for the last send waits for all.
            if self.undoneSends.remove(ticket) != nil { await previous?.value; return }
            await previous?.value
            var ready = draft
            var accepted = false
            do {
                if let checkpointError { throw checkpointError }
                guard draft.backend == MailBackend.current.rawValue else { throw LauncherError("The mail source changed. Nothing was sent.") }
                guard self.senders.contains(where: {
                    $0.accountID == draft.fromAccountID && $0.address.caseInsensitiveCompare(draft.fromAddress ?? "") == .orderedSame
                        && $0.canSend(backend: MailBackend.current)
                }) else { throw LauncherError("The sending account changed. Choose it again before sending.") }
                ready = try await self.serverDrafts.prepareForSend(draft)
                self.recordDelivery(ready, state: .sending)
                try await self.saveCompositionAsync()
                let submitted = try await action(ready, box)
                self.recordSubmission(ready, submitted)
                accepted = true
            } catch {
                self.sendFailed(ready, error)
            }
            do {
                try await self.saveCompositionAsync()
                if accepted { await self.serverDrafts.completedSend(ready) }
            } catch { self.banner = "The send result could not be saved. Check Outbox before resending. " + error.localizedDescription }
            self.sendsInFlight -= 1
        }
    }

    /// Ends the undo time of a waiting message, so it goes to Mail now.
    func sendPendingNow() {
        guard pendingSend != nil else { return }
        pendingSend = nil; pendingTicket = nil; sendsAt = nil
        undoTimer?.cancel(); undoTimer = nil
    }

    /// True while a message waits for Undo or is on its way to Mail.
    var sending: Bool { sendsInFlight > 0 }

    /// For quitting: sends a waiting message now and returns when every send is done.
    func finishSends() async {
        sendPendingNow()
        await sendTask?.value
        do { try await saveCompositionAsync() } catch { banner = error.localizedDescription }
    }

    /// Stops a send during its undo time. The draft comes back, or waits in `unsent` while
    /// another draft with text is open.
    func undoSend() {
        guard let pending = pendingSend, let ticket = pendingTicket else { return }
        pendingSend = nil; pendingTicket = nil; sendsAt = nil
        undoneSends.insert(ticket)
        sendsInFlight -= 1
        undoTimer?.cancel(); undoTimer = nil
        recordDelivery(pending, state: .undone)
        if restore(pending) { banner = "Not sent. Your message is back." }
        else { unsent.append(Unsent(draft: pending, reason: "Not sent. Your message is kept.")) }
        Task { do { try await saveCompositionAsync() } catch { banner = error.localizedDescription } }
    }

    /// Nothing typed is lost: the draft comes back with the reason, or waits in `unsent`. When Mail
    /// may have sent it, the note says to check Sent instead of "Not sent".
    private func sendFailed(_ draft: Draft, _ error: Error) {
        var draft = draft
        let uncertain = error is MailMaybeSentError || (error as? MailError) == .deliveryUncertain
        draft.uncertainSend = uncertain
        let reason = uncertain ? error.localizedDescription : "Not sent: " + error.localizedDescription
        recordDelivery(draft, state: uncertain ? .uncertain : .failed, note: reason)
        if restore(draft) { banner = reason } else { unsent.append(Unsent(draft: draft, reason: reason)) }
        onSendFailure?(reason + " Open Mail in Jevcast to see your message.")
    }

    /// Sends a draft through Apple Mail, or through Jevcast's own accounts when they are the mail source.
    nonisolated static func deliver(_ draft: Draft, _ box: MailMailbox?) async throws -> MailSubmission {
        try MailIOPolicy.requireOnline()
        guard draft.backend == MailBackend.current.rawValue else { throw LauncherError("The mail source changed. Nothing was sent.") }
        guard let accountID = draft.fromAccountID, let address = draft.fromAddress else { throw LauncherError("Select a sending account.") }
        let identity: MailSendingIdentity
        if MailBackend.current == .appleMail {
            let available = try await MailSendingIdentity.load(backend: .appleMail)
            guard let selected = available.first(where: { $0.accountID == accountID
                && $0.address.caseInsensitiveCompare(address) == .orderedSame }) else {
                throw LauncherError("The selected sending identity changed. Choose it again before sending.")
            }
            identity = selected
        } else {
            // Drafts are only a snapshot. Read the current account and authorized aliases at the
            // delivery boundary so a removed or revoked alias cannot be used by an old draft.
            let available = try await MailSendingIdentity.load(backend: .jevcast)
            guard let selected = available.first(where: { $0.accountID == accountID
                && $0.address.caseInsensitiveCompare(address) == .orderedSame }) else {
                throw LauncherError("The selected sending identity changed. Choose it again before sending.")
            }
            identity = selected
        }
        guard identity.canSend(backend: MailBackend.current) else {
            throw LauncherError("This provider alias is no longer authorized. Choose the account address or a confirmed provider-authorized alias.")
        }
        guard draft.body.utf8.count <= 1024 * 1024, draft.attachments.reduce(0, { $0 + $1.data.count }) <= MailComposeAttachments.byteLimit else {
            throw LauncherError("This message is too large. Reduce its text or attachments.")
        }
        var html = draft.richText == nil && draft.serverDraftHTMLBody == draft.body
            ? draft.serverDraftHTML.map(MailHTML.clean) ?? MailRichText.html(nil, plain: draft.body)
            : MailRichText.html(draft.richText, plain: draft.body)
        for image in draft.attachments where image.contentID != nil {
            html += "<p><img style=\"max-width:100%\" src=\"cid:" + MailHTML.escape(image.contentID ?? "") + "\" alt=\"" + MailHTML.escape(image.filename) + "\"></p>"
        }
        if NativeMailCenter.isActive {
            guard let engine = NativeMailCenter.activeEngine else { throw LauncherError("Add a mail account in Settings › Mail first.") }
            guard let account = await engine.accounts.first(where: { $0.id == accountID
                && $0.email.caseInsensitiveCompare(identity.accountAddress ?? "") == .orderedSame }) else {
                throw LauncherError("The selected sending account changed. Nothing was sent.")
            }
            let sender = try identity.nativeSender(for: account)
            // The fields as you left them, with names, go out; nothing is worked out again at send time.
            let recipients = NativeMailEngine.Recipients(to: try MailActions.contacts(draft.to), cc: try MailActions.contacts(draft.cc),
                                                         bcc: try MailActions.contacts(draft.bcc))
            let receipt: MailSendReceipt
            switch draft.mode {
            case .new:
                receipt = try await engine.send(from: accountID, to: [], cc: [], subject: draft.subject, body: draft.body, html: html,
                                      attachments: draft.attachments, messageID: draft.sendingMessageID, recipients: recipients,
                                      inReplyTo: draft.serverDraftInReplyTo, references: draft.serverDraftReferences ?? [], sender: sender)
            case .reply(let all):
                guard let original = draft.original, let source = draft.source else { throw LauncherError("Wait until the original message has loaded.") }
                receipt = try await engine.reply(to: original.rowID, text: draft.body, all: all, from: accountID, html: html, attachments: draft.attachments,
                                       messageID: draft.sendingMessageID, expectedMessageID: source.message.header("Message-ID"),
                                       recipients: recipients, subject: draft.subject, quote: draft.includesQuote,
                                       saved: source.message, savedDate: original.date, sender: sender)
            case .forward:
                guard let original = draft.original, let source = draft.source else { throw LauncherError("Wait until the original message has loaded.") }
                receipt = try await engine.forward(original.rowID, text: draft.body, to: [], from: accountID, html: html, attachments: draft.attachments,
                                         messageID: draft.sendingMessageID, expectedMessageID: source.message.header("Message-ID"),
                                         recipients: recipients, subject: draft.subject, saved: source.message, savedDate: original.date,
                                         savedAttachments: source.forwardAttachments, sender: sender)
            }
            return .serverAccepted(receipt)
        }
        switch draft.mode {
        case .new:
            try await MailActions.send(to: MailActions.addresses(draft.to), cc: MailActions.addresses(draft.cc), subject: draft.subject, body: draft.body,
                                       accountID: accountID, address: address, attachments: draft.attachments)
        case .reply(let all):
            guard let original = draft.original, let box else { throw LauncherError("The message to answer is no longer in the list.") }
            try await MailActions.reply(original, in: box, text: draft.body, all: all, accountID: accountID, address: address,
                                        attachments: draft.attachments, expectedMessageID: draft.source?.message.header("Message-ID"))
        case .forward:
            guard let original = draft.original, let box else { throw LauncherError("The message to answer is no longer in the list.") }
            try await MailActions.forward(original, in: box, text: draft.body, to: MailActions.addresses(draft.to), accountID: accountID, address: address,
                                          attachments: draft.attachments, expectedMessageID: draft.source?.message.header("Message-ID"))
        }
        return .appleMailQueued
    }

    /// Puts a draft back in the composer when no draft you changed is open.
    private func restore(_ back: Draft) -> Bool {
        if let draft, draft.needsKeeping { return false }
        var back = back
        // A draft that comes back is always kept on Escape.
        back.generated = nil
        draft = back
        return true
    }

    // MARK: AI writing

    /// Writes the reply body from the instruction in the draft, such as "yes, but next week".
    /// The text goes only into the same draft, and only when its body did not change meanwhile.
    func draftWithAI() {
        guard let current = draft, canUseAIWriting, !aiWritingBusy else { return }
        aiWritingBusy = true
        let id = current.id, body = current.body, source = aiWritingSource(current)
        let instruction = current.instruction
        // An unchanged signature stays below the written text.
        let signature = current.automaticSignature.flatMap { MailSignatureText.typedPart(of: body, signature: $0) == nil ? nil : $0 }
        Task { @MainActor [weak self] in
            defer { self?.aiWritingBusy = false }
            do {
                guard let self, self.canUseAIWriting, self.draft?.id == id else { return }
                guard self.draft?.body == body, self.draft?.instruction == instruction,
                      self.draft?.fromIdentityID == current.fromIdentityID else {
                    self.composeNote = "The AI draft was not used because you changed the message."
                    return
                }
                let reply = try await self.aiWriting(.reply(message: source, instruction: instruction))
                // Sent or discarded meanwhile: the text has no place to go.
                guard self.draft?.id == id, self.canUseAIWriting else { return }
                guard self.draft?.body == body, self.draft?.instruction == instruction,
                      self.draft?.fromIdentityID == current.fromIdentityID else {
                    self.composeNote = "The AI draft was not used because you changed the message."
                    return
                }
                self.draft?.body = signature.map { MailSignatureText.signed(reply.text, signature: $0) } ?? reply.text
                self.draft?.richText = nil
            } catch { self?.banner = error.localizedDescription }
        }
    }

    /// The answered message as the writing model reads it: the text kept with the draft, not the selection.
    private func aiWritingSource(_ draft: Draft) -> String {
        guard let original = draft.original, let message = draft.source?.message else { return "(No original message.)\nSubject: " + draft.subject }
        return "From: \(original.sender) <\(original.senderAddress)>\nSubject: \(original.subject)\nDate: \(original.date.formatted())\n\n"
            + String(message.readableText.prefix(30_000))
    }
}
