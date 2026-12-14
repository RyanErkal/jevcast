import Combine
import Foundation
import ServiceManagement

/// Settings and Welcome share one request at a time. Even reading the status can block on launchd.
@MainActor
final class LoginItemSettings: ObservableObject {
    @Published private(set) var status: SMAppService.Status?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isBusy = false
    @Published private(set) var isSaving = false

    private var pendingWrites: [Bool] = []
    private var needsRefresh = false

    private let read: @Sendable () -> SMAppService.Status
    private let write: @Sendable (Bool) throws -> Void

    init(read: @escaping @Sendable () -> SMAppService.Status = { SMAppService.mainApp.status },
         write: @escaping @Sendable (Bool) throws -> Void = { enabled in
             if enabled { try SMAppService.mainApp.register() }
             else { try SMAppService.mainApp.unregister() }
         }) {
        self.read = read
        self.write = write
    }

    func refresh() {
        if errorMessage != nil { errorMessage = nil }
        needsRefresh = true
        startIfIdle()
    }

    func setEnabled(_ enabled: Bool) {
        pendingWrites.append(enabled)
        isSaving = true
        startIfIdle()
    }

    private func startIfIdle() {
        guard !isBusy else { return }
        isBusy = true
        Task {
            while needsRefresh || !pendingWrites.isEmpty {
                // Each write reads back the status. Only requests arriving after this point need another read.
                needsRefresh = false
                let enabled = pendingWrites.isEmpty ? nil : pendingWrites.removeFirst()
                let result = await Task.detached(priority: .userInitiated) { [read, write] in
                    var message: String?
                    if let enabled {
                        do { try write(enabled) }
                        catch { message = error.localizedDescription }
                    }
                    return (status: read(), error: message)
                }.value
                if let enabled {
                    // System Settings may have already applied the change while a read was pending.
                    let target: SMAppService.Status = enabled ? .enabled : .notRegistered
                    errorMessage = result.status == target ? nil : result.error
                } else if status != result.status {
                    errorMessage = nil
                }
                status = result.status
                if enabled != nil { isSaving = !pendingWrites.isEmpty }
            }
            isBusy = false
        }
    }
}
