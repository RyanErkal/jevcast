import LauncherCore

/// Bound the retained payload, including both embedded data and its HTML representation.
/// A larger message can still be read, but only the active reader keeps it alive.
struct MailBodyCache {
    typealias Body = MailModel.Body
    private let limit: Int
    private var entries: [Int64: (body: Body, bytes: Int)] = [:]
    private var order: [Int64] = []
    private var bytes = 0

    init(limit: Int = 48 * 1024 * 1024) { self.limit = limit }

    subscript(_ id: Int64) -> Body? { entries[id]?.body }

    mutating func read(_ id: Int64) -> Body? {
        guard let body = self[id] else { return nil }
        order.removeAll { $0 == id }
        order.append(id)
        return body
    }

    mutating func remove(_ id: Int64) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        bytes -= entry.bytes
        order.removeAll { $0 == id }
    }

    mutating func removeAll() { self = Self(limit: limit) }

    mutating func insert(_ body: Body, for id: Int64, prefetched: Bool = false) {
        let message = body.message
        var size = [message.plainText, message.html, message.calendarText, body.html]
            .reduce(0) { $0 + ($1?.utf8.count ?? 0) }
        for (name, value) in message.headers { size += name.utf8.count + value.utf8.count }
        for (cid, image) in message.inlineImages { size += cid.utf8.count + image.data.count + image.mimeType.utf8.count }
        for file in message.attachments { size += file.name.utf8.count + file.mimeType.utf8.count }
        if prefetched && (size > limit / 4 || entries[id] != nil) { return }
        remove(id)
        guard size <= limit else { return }
        while (entries.count >= 24 || bytes + size > limit), let oldest = order.first { remove(oldest) }
        entries[id] = (body, size)
        order.append(id)
        bytes += size
    }
}
