import AppKit
import LauncherCore
import Security

enum UpdateInstallError: Error, LocalizedError, Equatable {
    case noArchive
    case requestFailed(statusCode: Int)
    case notSignedByJevcast
    case wrongVersion(String)
    case notWritable(String)
    case appChanged(String)
    case replaceFailed(String)

    var errorDescription: String? {
        switch self {
        case .noArchive: return "The release has no app to install."
        case .requestFailed(let code): return "GitHub returned HTTP status \(code)."
        case .notSignedByJevcast: return "The download is damaged or not signed by Jevcast's developer, so it was not installed."
        case .wrongVersion(let found): return "The release contains version \(found), so it was not installed."
        case .notWritable(let folder): return "\(AppIdentity.name) cannot change the app in \(folder)."
        case .appChanged(let folder): return "The app in \(folder) changed while the update waited, so it was left as it is."
        case .replaceFailed(let reason): return "macOS did not let \(AppIdentity.name) replace itself: \(reason)."
        }
    }
}

/// A checked new app that waits for the quit.
struct StagedUpdate: Equatable, Sendable {
    let app: URL
    let version: String
    /// The files of the installed app it replaces. A reinstall by hand makes new files, also for the same version.
    let replaces: [UInt64]
}

/// Downloads a release, checks it, and replaces the running app with it. Nothing in the
/// download runs before its signature matches the release team.
struct UpdateInstaller: Sendable {
    /// True when this copy can replace itself.
    var isSupported: @Sendable () -> Bool
    /// Returns the checked new app, on the same volume as the running one.
    var prepare: @Sendable (AppRelease) async throws -> StagedUpdate
    var quit: @MainActor @Sendable () -> Void
    /// Checks the waiting app again, then puts it in place.
    var replace: @Sendable (StagedUpdate) throws -> Void
    var reopen: @Sendable () -> Void
    var report: @MainActor @Sendable (String, String) -> Void

    static let live = UpdateInstaller(
        isSupported: {
            let app = Bundle.main.bundleURL
            return app.pathExtension == "app" && isWritable(app) && (try? check(app)) != nil
        },
        prepare: { try await prepare($0, replacing: Bundle.main.bundleURL) },
        quit: {
            // From the run loop, not the main queue: quitting waits for main-queue work such as saving mail.
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        },
        replace: {
            try replace(Bundle.main.bundleURL, running: AppIdentity.version, with: $0)
            // Wakes the background runner, so it starts its handover now and not at its next check.
            AutomationSignal.post()
        },
        reopen: { reopen(Bundle.main.bundleURL) },
        report: { title, text in
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            alert.alertStyle = .warning
            alert.runModal()
        }
    )

    static func prepare(_ release: AppRelease, replacing app: URL, session: URLSession = .shared,
                        check: (URL) throws -> Void = { try UpdateInstaller.check($0) }) async throws -> StagedUpdate {
        guard let archive = release.archive else { throw UpdateInstallError.noArchive }
        let files = FileManager.default
        guard isWritable(app) else { throw UpdateInstallError.notWritable(app.deletingLastPathComponent().path) }

        let installed = fileIDs(of: app)
        var request = URLRequest(url: archive)
        request.setValue("Jevcast/\(AppIdentity.version)", forHTTPHeaderField: "User-Agent")
        let (download, response) = try await session.download(for: request, delegate: GitHubRedirects())
        defer { try? files.removeItem(at: download) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateInstallError.requestFailed(statusCode: status) }

        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        do {
            _ = try await CommandRunner.capture(["/usr/bin/ditto", "-x", "-k", download.path, folder.path], timeout: 120)
            let staged = folder.appendingPathComponent(AppIdentity.name + ".app")
            try check(staged)
            try checkVersion(of: staged, is: release.version)
            return StagedUpdate(app: staged, version: release.version, replaces: installed)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    /// False on a mounted disk image or in a folder this user cannot change.
    static func isWritable(_ app: URL) -> Bool {
        [app, app.deletingLastPathComponent()].allSatisfy { FileManager.default.isWritableFile(atPath: $0.path) }
    }

    /// Accepts only an intact app with Jevcast's bundle ID, signed by the release team.
    static func check(_ app: URL) throws {
        let rule = "anchor apple generic and identifier \"\(AppIdentity.bundleID)\" and certificate leaf[subject.OU] = \"\(AppIdentity.releaseTeam)\""
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw UpdateInstallError.notSignedByJevcast }
    }

    private static func checkVersion(of app: URL, is expected: String) throws {
        let found = version(of: app) ?? "unknown"
        guard found == expected else { throw UpdateInstallError.wrongVersion(found) }
    }

    private static func fileIDs(of app: URL) -> [UInt64] {
        [app, app.appendingPathComponent("Contents/Info.plist")].map {
            ((try? FileManager.default.attributesOfItem(atPath: $0.path))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
    }

    /// Read from disk: `Bundle` can return an earlier app's cached values for the same path.
    private static func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    /// Swaps the two apps in one step, so there is always a whole app at `app`. The old one goes to the Trash.
    /// After a cancelled quit the update can wait for days, so it is checked again, and an app someone
    /// installed by hand in the meantime is left alone.
    static func replace(_ app: URL, running: String, with update: StagedUpdate,
                        check: (URL) throws -> Void = { try UpdateInstaller.check($0) },
                        discard: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        guard version(of: app) == running, fileIDs(of: app) == update.replaces else { throw UpdateInstallError.appChanged(app.deletingLastPathComponent().path) }
        try check(update.app)
        try checkVersion(of: update.app, is: update.version)
        guard renamex_np(update.app.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateInstallError.replaceFailed(String(cString: strerror(errno)))
        }
        // The new app is in place. An old copy left in the temporary folder is not a failed update.
        try? discard(update.app)
    }

    /// Opens the app once this process has ended. The script is fixed; the process ID and path are arguments.
    private static func reopen(_ app: URL) {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; sleep 1; open -g \"$2\" || { sleep 3; open -g \"$2\"; }",
                            "sh", String(ProcessInfo.processInfo.processIdentifier), app.path]
        try? helper.run()
    }
}

/// GitHub sends a release download on to its own file host. Nothing else is followed.
final class GitHubRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        Self.allows(request.url) ? request : nil
    }
    static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }
}
