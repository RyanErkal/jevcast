import XCTest
import LauncherCore

final class AppRecoveryTests: XCTestCase {
    func testUserQuitAndForcedExitNeverLaunchAnotherCopy() {
        var history = AppRecovery()
        let now = Date()
        for status: Int32 in [0, SIGKILL, SIGTERM, SIGINT, 1 << 8] {
            XCTAssertFalse(history.record(status: status, at: now, enabled: true))
        }
        XCTAssertFalse(history.record(status: SIGSEGV, at: now, enabled: false))
        XCTAssertEqual(history.exits.count, 5)
        XCTAssertTrue(history.exits.allSatisfy { !$0.requestedRestart })
    }

    func testCrashLimitPersistsAcrossRestartsAndExpires() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try AppRecovery.load(from: root)
        let now = Date()
        XCTAssertTrue(history.record(status: SIGSEGV | 0x80, at: now, enabled: true))
        try history.save(to: root)
        history = try AppRecovery.load(from: root)
        XCTAssertTrue(history.record(status: SIGABRT, at: now.addingTimeInterval(5), enabled: true))
        XCTAssertFalse(history.record(status: SIGTRAP, at: now.addingTimeInterval(15), enabled: true))
        XCTAssertTrue(history.record(status: SIGILL, at: now.addingTimeInterval(601), enabled: true))
        let file = root.appendingPathComponent("exits.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }
}
