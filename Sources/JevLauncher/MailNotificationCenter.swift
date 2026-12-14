import Foundation
import SwiftUI
import LauncherCore

/// Delivers mail notices through the existing notch. The root owns the `onAction` bridge and can
/// open a message in the launcher page; this type never creates a window or calls UserNotifications.
@MainActor
final class MailNotificationCenter: ObservableObject {
    static let alertPrefix = "mail-notification:"
    static let openActionPrefix = "mail-open:"

    @Published private(set) var settings: MailNotificationSettings
    @Published private(set) var settingsError: String?
    @Published private(set) var lastSuppression: MailNotificationSuppression?
    @Published private(set) var lastNotice: MailNotificationNotice?
    @Published private(set) var persistenceError: String?

    private let ledger: Task<MailNotificationLedger, Never>
    private let defaults: UserDefaults?
    private let showOnNotch: @MainActor (NotchAlert) -> Void
    private let openMessage: (String) -> Void
    private var displayed: [String] = []

    init(ledgerURL: URL = MailNotificationLedger.defaultURL,
         load: @escaping @Sendable (URL) -> MailNotificationLedger = { MailNotificationLedger(url: $0) },
         defaults: UserDefaults? = .standard,
         showOnNotch: @escaping @MainActor (NotchAlert) -> Void = { NotchAlertController.shared.show($0) },
         openMessage: @escaping (String) -> Void = { _ in }) {
        ledger = Task.detached(priority: .utility) { load(ledgerURL) }
        self.defaults = defaults
        self.showOnNotch = showOnNotch
        self.openMessage = openMessage
        if let data = defaults?.data(forKey: "mailNotificationSettings") {
            do {
                let decoded = try JSONDecoder().decode(MailNotificationSettings.self, from: data)
                guard decoded.validates() else { throw MailNotificationStoreError.unreadable("Saved notification settings are invalid.") }
                settings = decoded
                settingsError = nil
            } catch { settings = MailNotificationSettings(); settingsError = error.localizedDescription }
        } else {
            settings = MailNotificationSettings(); settingsError = nil
        }
        Task { [weak self, ledger] in
            if let error = await ledger.value.loadError { self?.persistenceError = error }
        }
    }

    static var defaultLedgerURL: URL { MailNotificationLedger.defaultURL }

    func setAccount(_ accountID: String, enabled: Bool) {
        var next = settings
        if enabled { next.enabledAccounts.insert(accountID) } else { next.enabledAccounts.remove(accountID) }
        saveSettings(next)
    }

    func setPrivatePreviews(_ privatePreviews: Bool) {
        var next = settings; next.privatePreviews = privatePreviews; saveSettings(next)
    }

    func setUnreadOnly(_ account: String, enabled: Bool) {
        var next = settings, ids = settings.unreadOnlyAccounts ?? []
        if enabled { ids.insert(account) } else { ids.remove(account) }
        next.unreadOnlyAccounts = ids
        saveSettings(next)
    }

    func setQuietHours(startMinute: Int?, endMinute: Int?) {
        var next = settings; next.quietStartMinute = startMinute; next.quietEndMinute = endMinute
        guard next.validates() else { return }
        saveSettings(next)
    }

    /// Root calls this after a sync batch. `initialLoad` must be true for the first or history batch
    /// of an account so old mail becomes a durable baseline instead of a notification flood.
    func observe(_ messages: [MailNotificationMessage], initialLoad: Bool = false, accounts: Set<String> = [],
                 now: Date = Date(), calendar: Calendar = .current) async {
        guard initialLoad || !messages.isEmpty else { return }
        let ledger = await ledger.value, policy = settings
        guard !Task.isCancelled else { return }
        // MailFeatureCenter serializes refreshes. Never hold the UI thread during a durable write.
        let decisions = await Task.detached(priority: .utility) { () -> [MailNotificationDecision] in
            if initialLoad {
                var batches = Dictionary(grouping: messages, by: \.accountID)
                for account in accounts where batches[account] == nil { batches[account] = [] }
                batches[""] = nil
                let saved = ledger.establishBaselines(batches, at: now)
                return [.suppress(saved ? .initialHistory : .persistenceFailure)]
            }
            return ledger.decideBatch(messages, settings: policy, now: now, calendar: calendar)
        }.value
        guard !Task.isCancelled else { return }
        for var decision in decisions {
            // Settings may have changed during the write, including the private preview switch.
            if settings != policy, case .deliver(let notice) = decision {
                decision = settings.decision(for: notice.source, now: now, calendar: calendar)
            }
            switch decision {
            case .deliver(let notice):
                displayed.append(notice.id)
                if displayed.count > 128 { displayed.removeFirst() }
                lastNotice = notice
                var alert = NotchAlert(id: Self.alertPrefix + notice.id, kind: .info, symbol: "envelope.badge",
                                       title: notice.title, message: notice.message,
                                       actions: [.init("Open Mail", id: Self.openActionPrefix + notice.id, primary: true),
                                                 .init("Dismiss", id: NotchAlert.dismissAction)])
                alert.minimized = true
                showOnNotch(alert)
            case .suppress(let reason):
                lastSuppression = reason
                if reason == .persistenceFailure { persistenceError = ledger.persistenceError ?? ledger.loadError }
            }
        }
    }

    /// Returns true when the action belongs to this center. Root may chain this before automation
    /// action handling without allowing a late notch button to target another card.
    @discardableResult func handle(alert: NotchAlert, action: String) -> Bool {
        guard alert.id.hasPrefix(Self.alertPrefix) else { return false }
        if action == NotchAlert.dismissAction { return true }
        guard action.hasPrefix(Self.openActionPrefix) else { return false }
        let id = String(action.dropFirst(Self.openActionPrefix.count))
        guard alert.id == Self.alertPrefix + id, displayed.contains(id) else { return false }
        openMessage(id)
        return true
    }

    private func saveSettings(_ next: MailNotificationSettings) {
        guard next.validates() else { return }
        guard settingsError == nil else { persistenceError = settingsError; return }
        settings = next
        guard let defaults else { return }
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: "mailNotificationSettings") }
    }
}
