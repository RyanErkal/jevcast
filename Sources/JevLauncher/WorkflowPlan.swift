import Foundation
import LauncherCore

extension Workflow {
    var commandsToConfirm: [String] {
        steps.compactMap { step in
            guard step.kind == .command, let command = SystemCommands.command(id: step.value), command.confirm else { return nil }
            return command.title
        }
    }
}

struct WorkflowPlan: Equatable {
    enum Step: Equatable {
        case app(AppEntry), settings(URL), window(WindowAction), command(SystemCommand)
        case custom(CustomCommand), shortcut(String), wait(TimeInterval)
    }

    let name: String
    let steps: [Step]

    init(_ workflow: Workflow, apps: [AppEntry], commands: [CustomCommand],
         exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) throws {
        name = workflow.name
        guard !workflow.steps.isEmpty else { throw LauncherError("\(workflow.name) has no steps.") }
        steps = try workflow.steps.enumerated().map { index, step in
            func invalid(_ reason: String) -> LauncherError {
                LauncherError("\(workflow.name), step \(index + 1): \(reason)")
            }
            switch step.kind {
            case .app:
                guard let app = apps.first(where: { $0.id == step.value }) else { throw invalid("App not found.") }
                if let pane = app.launchURL {
                    guard let url = URL(string: pane) else { throw invalid("Invalid settings pane.") }
                    return .settings(url)
                }
                guard exists(app.path) else { throw invalid("\(app.name) moved or was removed.") }
                return .app(app)
            case .window:
                guard let action = WindowAction(rawValue: step.value) else { throw invalid("Unknown window action.") }
                return .window(action)
            case .command:
                guard let command = SystemCommands.command(id: step.value) else { throw invalid("Built-in command not found.") }
                return .command(command)
            case .custom:
                guard let command = commands.first(where: { $0.id == step.value }),
                      !command.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw invalid("Custom command not found or empty.")
                }
                return .custom(command)
            case .shortcut:
                let name = step.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw invalid("Missing Shortcut name.") }
                return .shortcut(name)
            case .wait:
                guard let seconds = Double(step.value.trimmingCharacters(in: .whitespacesAndNewlines)),
                      (0...30).contains(seconds) else { throw invalid("Wait must be 0 to 30 seconds.") }
                return .wait(seconds)
            }
        }
    }

    @MainActor func run(shortcutNames: () async -> [String] = CommandRunner.shortcutNames,
                        perform: (Step) async throws -> Void) async throws {
        var shortcuts: Set<String>?
        for (index, step) in steps.enumerated() {
            guard case .shortcut(let shortcut) = step else { continue }
            if shortcuts == nil { shortcuts = Set(await shortcutNames()) }
            guard shortcuts?.contains(shortcut) == true else {
                throw LauncherError("\(name), step \(index + 1): Shortcut “\(shortcut)” is unavailable.")
            }
        }
        for (index, step) in steps.enumerated() {
            do { try await perform(step) }
            catch { throw LauncherError("\(name) stopped at step \(index + 1): \(error.localizedDescription)") }
        }
    }
}
