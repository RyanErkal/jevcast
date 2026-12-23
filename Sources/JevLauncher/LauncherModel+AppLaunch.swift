import Foundation

extension LauncherModel {
    /// Opens the app and closes the launcher at once: starting an app can take macOS a second or
    /// more. A failure opens the launcher again with the reason, unless you are already using it for
    /// something else.
    func launchApplication(_ app: AppEntry, result: LauncherResult) {
        let token = UUID(), session = visibleSession, searchRevision = revision
        applicationLaunchToken = token; latestLaunch = token; launchingAppID = app.id
        let input = query
        let learnsIntent = shouldLearnFromExecution(result)
        applicationLauncher.open(app) { [weak self] outcome in
            guard let self else { return }
            if self.applicationLaunchToken == token { self.applicationLaunchToken = nil; self.launchingAppID = nil }
            let latest = self.latestLaunch == token
            switch outcome {
            case .failure(let error):
                guard latest, !self.visible || (self.visibleSession == session && self.revision == searchRevision) else { return }
                self.showFailure(error.localizedDescription)
            case .success:
                if latest && learnsIntent { self.preferences.learn(input, id: result.id) }
                if result.learnsFromUse && Self.prefix(for: input) == nil {
                    // A superseded launch counts as use, but cannot change a newer query choice.
                    self.preferences.record(result.id, query: latest ? input : "")
                }
            }
        }
        onClose?(false)
    }
}
