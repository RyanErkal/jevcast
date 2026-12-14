import Combine
import ServiceManagement
import XCTest
@testable import JevLauncher

@MainActor
final class LoginItemSettingsTests: XCTestCase {
    private func waitForIdle(_ item: LoginItemSettings) async {
        let idle = expectation(description: "Login requests completed")
        let observation = item.$isBusy.filter { !$0 }.first().sink { _ in idle.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [idle], timeout: 3)
    }

    func testLoginStatusLoadsOnlyOnRefreshAndOffMainThread() async {
        let read = expectation(description: "One login status read")
        read.assertForOverFulfill = true
        let item = LoginItemSettings(read: {
            XCTAssertFalse(Thread.isMainThread)
            read.fulfill()
            return .requiresApproval
        }, write: { _ in XCTFail("Reading login status must not change it") })
        for _ in 0..<5 { _ = LoginItemRows(item: item) }
        XCTAssertNil(item.status)
        XCTAssertFalse(item.isBusy)
        item.refresh()
        item.refresh()
        await fulfillment(of: [read], timeout: 2)
        await waitForIdle(item)
        XCTAssertEqual(item.status, .requiresApproval)
    }

    func testLoginChangeReportsFailureAndReadsActualStatus() async {
        let item = LoginItemSettings(read: { .enabled }, write: { enabled in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertFalse(enabled)
            throw CocoaError(.fileWriteNoPermission)
        })
        item.setEnabled(false)
        await waitForIdle(item)
        XCTAssertNotNil(item.errorMessage)
        XCTAssertEqual(item.status, .enabled)
    }

    func testWriteDuringReadRunsAfterItAndReadsBackTheChange() async {
        let calls = LockedBox<[String]>([])
        let entered = expectation(description: "Status read started")
        let release = DispatchSemaphore(value: 0)
        let item = LoginItemSettings(read: {
            calls.mutate { $0.append("read") }
            if calls.value.count == 1 {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                return .notRegistered
            }
            return .enabled
        }, write: { enabled in
            XCTAssertTrue(enabled)
            calls.mutate { $0.append("write") }
        })
        item.refresh()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertFalse(item.isSaving)
        item.setEnabled(true)
        XCTAssertTrue(item.isSaving)
        release.signal()
        await waitForIdle(item)
        XCTAssertFalse(item.isSaving)
        XCTAssertEqual(calls.value, ["read", "write", "read"])
        XCTAssertEqual(item.status, .enabled)
        XCTAssertNil(item.errorMessage)
    }

    func testExternalChangeDuringRefreshDoesNotReportRedundantWriteAsFailure() async {
        for enabled in [true, false] {
            let target: SMAppService.Status = enabled ? .enabled : .notRegistered
            let entered = expectation(description: "Refresh in flight")
            let release = DispatchSemaphore(value: 0)
            let reads = LockedBox(0)
            let item = LoginItemSettings(read: {
                reads.mutate { $0 += 1 }
                if reads.value == 1 { return enabled ? .notRegistered : .enabled }
                if reads.value == 2 {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                }
                return target
            }, write: { requested in
                XCTAssertEqual(requested, enabled)
                throw CocoaError(.fileWriteUnknown)
            })
            item.refresh()
            await waitForIdle(item)
            item.refresh()
            await fulfillment(of: [entered], timeout: 3)
            item.setEnabled(enabled)
            release.signal()
            await waitForIdle(item)
            XCTAssertEqual(reads.value, 3)
            XCTAssertEqual(item.status, target)
            XCTAssertNil(item.errorMessage)
        }
    }

    func testChangesAreAppliedInOrderAndRefreshUsesTheReadBack() async {
        let writes = LockedBox<[Bool]>([])
        let reads = LockedBox(0)
        let item = LoginItemSettings(read: {
            reads.mutate { $0 += 1 }
            return writes.value.last == true ? .enabled : .notRegistered
        }, write: { enabled in writes.mutate { $0.append(enabled) } })
        item.setEnabled(true)
        item.refresh()
        item.setEnabled(false)
        await waitForIdle(item)
        XCTAssertEqual(writes.value, [true, false])
        XCTAssertEqual(reads.value, 2)
        XCTAssertEqual(item.status, .notRegistered)
        XCTAssertFalse(item.isSaving)
    }

    func testActivationDuringReadChecksAgainForApproval() async {
        await checkApprovalDuringRead(afterFailedWrite: false)
    }

    func testActivationDuringFailedWriteClearsErrorWhenApprovalChanged() async {
        await checkApprovalDuringRead(afterFailedWrite: true)
    }

    private func checkApprovalDuringRead(afterFailedWrite: Bool) async {
        let reads = LockedBox(0)
        let entered = expectation(description: "Reading old approval")
        let release = DispatchSemaphore(value: 0)
        let item = LoginItemSettings(read: {
            reads.mutate { $0 += 1 }
            if reads.value == 1 {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                return .requiresApproval
            }
            return .enabled
        }, write: { enabled in
            XCTAssertTrue(afterFailedWrite && enabled)
            throw CocoaError(.fileWriteNoPermission)
        })
        if afterFailedWrite { item.setEnabled(true) } else { item.refresh() }
        await fulfillment(of: [entered], timeout: 3)
        item.refresh()
        item.refresh()
        release.signal()
        await waitForIdle(item)
        XCTAssertEqual(reads.value, 2)
        XCTAssertEqual(item.status, .enabled)
        XCTAssertNil(item.errorMessage)
    }

    func testRefreshAndSuccessfulRetryClearOldErrors() async {
        let registered = LockedBox(false)
        let allowWrite = LockedBox(false)
        let item = LoginItemSettings(read: { registered.value ? .enabled : .notRegistered }, write: { enabled in
            guard allowWrite.value else { throw CocoaError(.fileWriteNoPermission) }
            registered.mutate { $0 = enabled }
        })
        item.setEnabled(true)
        await waitForIdle(item)
        XCTAssertNotNil(item.errorMessage)
        item.refresh()
        await waitForIdle(item)
        XCTAssertNil(item.errorMessage)
        item.setEnabled(true)
        await waitForIdle(item)
        XCTAssertNotNil(item.errorMessage)
        allowWrite.mutate { $0 = true }
        item.setEnabled(true)
        await waitForIdle(item)
        XCTAssertEqual(item.status, .enabled)
        XCTAssertNil(item.errorMessage)
    }
}
