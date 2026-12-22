import XCTest
@testable import LauncherCore

final class GoogleCalendarCacheTests: XCTestCase {
    private var folder: URL!
    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent("jevcal-" + UUID().uuidString, isDirectory: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private let range = DateInterval(start: Date(timeIntervalSince1970: 1_796_083_200), duration: 90 * 86_400)
    private func calendar() throws -> GoogleCalendarInfo {
        try JSONDecoder().decode(GoogleCalendarInfo.self, from: Data(##"{"id":"work","summary":"Work","backgroundColor":"#ff0000"}"##.utf8))
    }
    private func events(_ json: String) async throws -> [GoogleCalendarEvent] {
        let api = GoogleCalendarAPI { request in
            (Data(("{\"items\":[" + json + "]}").utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        return try await api.events(in: range, calendars: [calendar()], token: "fixture")
    }

    func testSavedEventsComeBackExactlyInAPrivateFile() async throws {
        let found = try await events(#"{"id":"a","iCalUID":"uid","etag":"\"1\"","summary":"Planning","description":"See <a href=\"https://example.com/x\">notes</a>","start":{"dateTime":"2026-12-22T09:00:00.250Z"},"end":{"dateTime":"2026-12-22T10:00:00Z"},"attendees":[{"email":"sam@example.com","responseStatus":"accepted"}]}"#)
        let snapshot = GoogleCalendarCache.Snapshot(identity: UUID(), enabledIDs: ["work"], range: range, calendars: [try calendar()], events: found)
        let first = GoogleCalendarCache(folder: folder)
        first.save(snapshot, slot: "")
        let same = await first.read(slot: "")
        XCTAssertEqual(same, snapshot)
        let later = GoogleCalendarCache(folder: folder)
        let reopened = await later.read(slot: "")
        XCTAssertEqual(reopened, snapshot)
        XCTAssertEqual(reopened?.events.first?.attachments.first?.title, "notes")
        let other = await later.read(slot: "ab12cd34")
        XCTAssertNil(other, "Each account has its own file")
        let file = folder.appendingPathComponent("google-events.json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        later.remove(slot: "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let gone = await later.read(slot: "")
        XCTAssertNil(gone)
    }

    func testADamagedOrLinkedFileAndABadSlotAreIgnored() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("google-events.json")
        try Data("not json".utf8).write(to: file)
        let damaged = await GoogleCalendarCache(folder: folder).read(slot: "")
        XCTAssertNil(damaged)
        let snapshot = GoogleCalendarCache.Snapshot(identity: UUID(), enabledIDs: [], range: range, calendars: [], events: [])
        let elsewhere = folder.appendingPathComponent("elsewhere.json")
        try JSONEncoder().encode(snapshot).write(to: elsewhere)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        let linked = await GoogleCalendarCache(folder: folder).read(slot: "")
        XCTAssertNil(linked)
        let cache = GoogleCalendarCache(folder: folder)
        cache.save(snapshot, slot: "../out")
        let outside = await cache.read(slot: "../out")
        XCTAssertNil(outside)
    }

    func testEveryDateFormGoogleSendsIsRead() async throws {
        let found = try await events([
            #"{"id":"whole","start":{"dateTime":"2026-12-22T09:00:00Z"},"end":{"dateTime":"2026-12-22T10:00:00Z"}}"#,
            #"{"id":"fraction","start":{"dateTime":"2026-12-22T09:00:00.500Z"},"end":{"dateTime":"2026-12-22T10:00:00.500Z"}}"#,
            #"{"id":"offset","start":{"dateTime":"2026-12-22T10:00:00+01:00"},"end":{"dateTime":"2026-12-22T11:00:00+01:00"}}"#,
            #"{"id":"zone","start":{"dateTime":"2026-12-22T10:00:00","timeZone":"Europe/Paris"},"end":{"dateTime":"2026-12-22T11:00:00","timeZone":"Europe/Paris"}}"#
        ].joined(separator: ","))
        let starts = Dictionary(uniqueKeysWithValues: found.map { ($0.resourceID, $0.start.timeIntervalSince1970) })
        let nine: TimeInterval = 1_797_930_000
        XCTAssertEqual(starts["whole"], nine)
        XCTAssertEqual(try XCTUnwrap(starts["fraction"]), nine + 0.5, accuracy: 0.001)
        XCTAssertEqual(starts["offset"], nine)
        XCTAssertEqual(starts["zone"], nine)
    }

    func testCallLinksAreFoundWhateverTheirCase() {
        XCTAssertEqual(MeetingLink.find(in: [nil, "", "Join: https://US02web.ZOOM.us/j/123456"])?.host?.lowercased(), "us02web.zoom.us")
        XCTAssertNil(MeetingLink.find(in: ["https://example.com/?next=zoom.us/j/1"]), "A link that only mentions a service is not a call")
    }
}
