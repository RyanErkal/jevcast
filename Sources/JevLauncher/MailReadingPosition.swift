import CryptoKit
import Foundation
import LauncherCore

/// The mailbox Mail opens on after a restart. Only a stable fingerprint goes into preferences, so
/// a recreated mailbox never restores the wrong one.
struct MailReadingPosition: Codable, Sendable {
    private let folder: String

    static func key(_ backend: MailBackend) -> String { "mailReadingPosition." + backend.rawValue }

    private static func fingerprint(_ parts: [String]) -> String {
        let data = parts.map { "\($0.utf8.count):" + $0 }.joined()
        return Data(SHA256.hash(data: Data(data.utf8))).base64EncodedString()
    }

    init?(place: MailModel.Place, boxes: [Int64: MailMailbox]) {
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

    func readPlace(root: String) -> MailModel.Place? {
        (try? MailStore.mailboxes(root: root)).flatMap { place(in: $0) }
    }
}

extension MailModel {
    func rememberPosition() {
        guard !isDemo, root != nil, let mailDefaults,
              let position = MailReadingPosition(place: place, boxes: mailboxIndex),
              let data = try? JSONEncoder().encode(position) else { return }
        mailDefaults.set(data, forKey: MailReadingPosition.key(MailBackend.current))
    }
}
