import Foundation

/// The events a Google account showed last, in one owner-only file per account, so Calendar opens
/// with them while the current ones load. It holds no token. Signing out removes the file.
public final class GoogleCalendarCache: @unchecked Sendable {
    public struct Snapshot: Codable, Equatable, Sendable {
        /// The sign-in the events belong to. Another sign-in never sees them.
        public let identity: UUID
        /// The calendars that were turned on. A different choice needs its own events.
        public let enabledIDs: Set<String>
        public let start: Date
        public let end: Date
        public let calendars: [GoogleCalendarInfo]
        public let events: [GoogleCalendarEvent]
        /// All-day events are saved as moments in this time zone, so another one would move their day.
        public let timeZone: String

        public init(identity: UUID, enabledIDs: Set<String>, range: DateInterval, calendars: [GoogleCalendarInfo], events: [GoogleCalendarEvent],
                    timeZone: TimeZone = .current) {
            self.identity = identity; self.enabledIDs = enabledIDs; start = range.start; end = range.end
            self.calendars = calendars; self.events = events; self.timeZone = timeZone.identifier
        }

        public func covers(_ range: DateInterval, in timeZone: TimeZone = .current) -> Bool {
            start <= range.start && end >= range.end && self.timeZone == timeZone.identifier
        }
    }

    static let maxBytes = 32 * 1024 * 1024
    private let folder: URL
    /// One queue keeps a save, a read, and a removal in the order they were asked for.
    private let queue = DispatchQueue(label: "calendar.google.cache", qos: .userInitiated)
    private var saved: [String: Snapshot] = [:]

    public init(folder: URL) { self.folder = folder }

    /// `slot` is empty for the first account, and a short ID made here for another.
    private func file(_ slot: String) -> URL? {
        guard slot.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return folder.appendingPathComponent("google-events" + (slot.isEmpty ? "" : "-" + slot) + ".json")
    }

    public func read(slot: String) async -> Snapshot? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.load(slot)) }
        }
    }

    private func load(_ slot: String) -> Snapshot? {
        if let known = saved[slot] { return known }
        guard let file = file(slot), let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) <= Self.maxBytes,
              let data = try? Data(contentsOf: file), let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
        saved[slot] = snapshot
        return snapshot
    }

    public func save(_ snapshot: Snapshot, slot: String) {
        queue.async { [self] in
            guard load(slot) != snapshot, let file = file(slot) else { return }
            saved[slot] = snapshot
            let manager = FileManager.default
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let attributes = try manager.attributesOfItem(atPath: folder.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory,
                      (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { return }
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                let data = try JSONEncoder().encode(snapshot)
                guard data.count <= Self.maxBytes else { try? manager.removeItem(at: file); return }
                try data.write(to: file, options: .atomic)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch { NSLog("Calendar could not save its copy of Google events.") }
        }
    }

    /// Returns once the file is gone, so events never outlive the sign-in they came from.
    public func remove(slot: String) { queue.sync { clear(slot) } }

    /// Removes the file in turn, for events that changed rather than ones that must be gone.
    public func removeSoon(slot: String) { queue.async { self.clear(slot) } }

    private func clear(_ slot: String) {
        saved[slot] = nil
        if let file = file(slot) { try? FileManager.default.removeItem(at: file) }
    }
}
