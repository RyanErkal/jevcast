import Foundation

/// The new UIDs of copied or moved messages, from the server's COPYUID code (RFC 4315 and 6851):
/// the destination's UIDVALIDITY, then both UID sets, which match number by number.
public struct IMAPCopiedUIDs: Equatable, Sendable {
    public let validity: UInt32
    public let uids: [UInt32: UInt32]

    public init(validity: UInt32, uids: [UInt32: UInt32]) { self.validity = validity; self.uids = uids }

    /// UID MOVE sends the code in an untagged OK and UID COPY in its tagged one. Nil when the server
    /// sent none, or one that does not add up.
    init?(_ reply: IMAPClient.Reply) {
        var codes = reply.untagged.compactMap { item -> IMAPResponseCode? in if case .status(let status) = item { return status.code }; return nil }
        if let code = reply.status.code { codes.append(code) }
        guard let code = codes.last(where: { $0.name == "COPYUID" }), code.values.count == 3,
              let validity = code.values[0].number.flatMap(UInt32.init(exactly:)), validity > 0,
              let old = Self.numbers(code.values[1].text), let new = Self.numbers(code.values[2].text), old.count == new.count,
              Set(old).count == old.count, Set(new).count == new.count else { return nil }
        self.init(validity: validity, uids: Dictionary(uniqueKeysWithValues: zip(old, new)))
    }

    /// The set in the order the server wrote it, since the order pairs the two sets.
    private static func numbers(_ text: String?) -> [UInt32]? {
        guard let text else { return nil }
        var numbers: [UInt32] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let ends = part.split(separator: ":", omittingEmptySubsequences: false).map { UInt32($0) }
            guard (1...2).contains(ends.count), let first = ends[0], let last = ends[ends.count - 1] else { return nil }
            let low = min(first, last), high = max(first, last)
            // One command names at most a few hundred messages, so a longer answer is not ours.
            guard numbers.count + Int(high - low) < 10_000 else { return nil }
            numbers += low...high
        }
        return numbers.isEmpty ? nil : numbers
    }
}
