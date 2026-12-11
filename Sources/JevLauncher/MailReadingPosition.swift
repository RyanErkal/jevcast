import CryptoKit
import Foundation
import LauncherCore

/// Only stable fingerprints go into preferences. Do not put subjects, addresses or search
/// terms there. A reused row ID or a recreated mailbox must never restore the wrong message.
struct MailReadingPosition: Codable, Sendable {
    private let folder: String
    private let message: String?
    private let row: Int64?

    static func key(_ backend: MailBackend) -> String { "mailReadingPosition." + backend.rawValue }

    private static func fingerprint(_ parts: [String]) -> String {
        let data = parts.map { "\($0.utf8.count):" + $0 }.joined()
        return Data(SHA256.hash(data: Data(data.utf8))).base64EncodedString()
    }

    private static func identity(_ message: MailSummary, _ mailbox: MailMailbox) -> String {
        fingerprint([mailbox.url, message.messageKey, message.senderAddress, message.subject,
                     String(message.date.timeIntervalSince1970)])
    }

    init?(place: MailModel.Place, selected: MailSummary?, boxes: [Int64: MailMailbox]) {
        switch place {
        case .inbox: folder = "inbox"
        case .allMail: folder = "all"
        case .unread: folder = "unread"
        case .flagged: folder = "flagged"
        case .sent: folder = "sent"
        case .drafts: folder = "drafts"
        case .outbox: folder = "outbox"
        case .mailbox(let id):
            guard let box = boxes[id] else { return nil }
            folder = Self.fingerprint([box.url])
        }
        row = selected?.rowID
        if let selected, let box = boxes[selected.mailbox] { message = Self.identity(selected, box) }
        else { message = nil }
    }

    func place(in boxes: [MailMailbox]) -> MailModel.Place? {
        switch folder {
        case "inbox": return .inbox
        case "all": return .allMail
        case "unread": return .unread
        case "flagged": return .flagged
        case "sent": return .sent
        case "drafts": return .drafts
        case "outbox": return .outbox
        default: return boxes.first { Self.fingerprint([$0.url]) == folder }.map { .mailbox($0.rowID) }
        }
    }

    func matches(_ candidate: MailSummary, in boxes: [MailMailbox], place: MailModel.Place) -> Bool {
        guard row == candidate.rowID, let owner = boxes.first(where: { $0.rowID == candidate.mailbox }),
              message == Self.identity(candidate, owner) else { return false }
        let query = MailModel.query(place, "", boxes)
        return !Set(query.mailboxes).isDisjoint(with: candidate.mailboxes)
            && (!query.unreadOnly || !candidate.read) && (!query.flaggedOnly || candidate.flagged)
    }

    func read(root: String) -> (MailModel.Place, MailSummary?)? {
        guard let boxes = try? MailStore.mailboxes(root: root), let place = place(in: boxes) else { return nil }
        guard let row, let found = try? MailStore.messages(root: root, .init(mailboxes: [], rowIDs: [row])).first,
              matches(found, in: boxes, place: place) else { return (place, nil) }
        return (place, found)
    }
}

extension MailModel {
    func rememberPosition() {
        guard !isDemo, root != nil, search.isEmpty, filter.isEmpty, let mailDefaults,
              let position = MailReadingPosition(place: place, selected: selected, boxes: mailboxIndex),
              let data = try? JSONEncoder().encode(position) else { return }
        mailDefaults.set(data, forKey: MailReadingPosition.key(MailBackend.current))
    }
}
