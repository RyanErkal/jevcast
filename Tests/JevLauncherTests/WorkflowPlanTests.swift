import XCTest
import LauncherCore
@testable import JevLauncher

final class WorkflowPlanTests: XCTestCase {
    func testRejectsMissingOrInvalidStepsBeforeExecution() throws {
        let app = AppEntry(path: "/missing", name: "Example", bundleID: nil)
        let invalid: [Workflow.Step] = [
            .init(kind: .app, value: "unknown"), .init(kind: .app, value: app.id),
            .init(kind: .command, value: "unknown"), .init(kind: .custom, value: "unknown"),
            .init(kind: .window, value: "unknown"), .init(kind: .shortcut, value: "  ")
        ] + ["", "-1", "nan", "inf", "31"].map { Workflow.Step(kind: .wait, value: $0) }
        for step in invalid {
            let workflow = Workflow(name: "Check", steps: [.init(kind: .wait, value: "1"), step])
            XCTAssertThrowsError(try WorkflowPlan(workflow, apps: [app], commands: [], exists: { _ in false })) { error in
                XCTAssertTrue(error.localizedDescription.contains("Check, step 2"))
            }
        }
        XCTAssertThrowsError(try WorkflowPlan(Workflow(name: "Empty", steps: []), apps: [], commands: []))
    }

    @MainActor func testMissingShortcutStopsBeforeFirstStep() async throws {
        let workflow = Workflow(name: "Morning", steps: [
            .init(kind: .wait, value: "0.5"), .init(kind: .shortcut, value: "First"), .init(kind: .shortcut, value: "Gone")
        ])
        let plan = try WorkflowPlan(workflow, apps: [], commands: [])
        var reads = 0
        do {
            try await plan.run(shortcutNames: { reads += 1; return ["First"] }) { _ in XCTFail("Unexpected action") }
            XCTFail("Missing Shortcut accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("step 3")) }
        XCTAssertEqual(reads, 1)
    }

    @MainActor func testFirstExecutionFailureStopsRemainingSteps() async throws {
        let app = AppEntry(path: "/example", name: "Example", bundleID: nil)
        let workflow = Workflow(name: "Layout", steps: [
            .init(kind: .app, value: app.id), .init(kind: .window, value: WindowAction.leftHalf.rawValue),
            .init(kind: .wait, value: "1")
        ])
        let plan = try WorkflowPlan(workflow, apps: [app], commands: [], exists: { _ in true })
        var seen: [WorkflowPlan.Step] = []
        do {
            try await plan.run(shortcutNames: { XCTFail("Unexpected shortcut lookup"); return [] }) { step in
                seen.append(step)
                if case .window = step { throw LauncherError("No window") }
            }
            XCTFail("Failure ignored")
        } catch { XCTAssertTrue(error.localizedDescription.contains("step 2: No window")) }
        XCTAssertEqual(seen, [.app(app), .window(.leftHalf)])
    }
}
