import AppKit
import Darwin
import LauncherCore

/// A child of the GUI, independent of the scheduler. No launch agent or polling.
enum AppExitObserver {
    static func run() {
        let parent = getppid()
        let helper = URL(fileURLWithPath: CommandLine.arguments[0])
        guard parent > 1, let app = NSRunningApplication(processIdentifier: parent),
              let bundle = app.bundleURL, let identifier = app.bundleIdentifier,
              bundle.appendingPathComponent("Contents/MacOS/jevcast-runner").resolvingSymlinksInPath() == helper.resolvingSymlinksInPath(),
              let name = Bundle(url: bundle)?.object(forInfoDictionaryKey: "CFBundleName") as? String else { return }
        let fd = kqueue()
        guard fd >= 0 else { return }
        defer { close(fd) }
        var request = kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                             fflags: UInt32(NOTE_EXIT) | UInt32(NOTE_EXITSTATUS), data: 0, udata: nil)
        guard kevent(fd, &request, 1, nil, 0, nil) == 0 else { return }
        var event = kevent()
        while kevent(fd, nil, 0, &event, 1, nil) < 0 { if errno != EINTR { return } }
        guard event.flags & UInt16(EV_ERROR) == 0, event.fflags & UInt32(NOTE_EXIT) != 0,
              event.data != 0, let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let directory = support.appendingPathComponent(name).appendingPathComponent("Diagnostics")
        let enabled = UserDefaults(suiteName: identifier)?.object(forKey: "restartAfterCrash") as? Bool ?? true
        guard var history = try? AppRecovery.load(from: directory) else { return }
        let restart = history.record(status: Int32(truncatingIfNeeded: event.data), at: Date(), enabled: enabled)
        do { try history.save(to: directory) } catch { return }
        guard restart else { return }
        // Let LaunchServices retire the old process and its windows before reopening the bundle.
        Thread.sleep(forTimeInterval: 2)
        guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).allSatisfy(\.isTerminated),
              Bundle(url: bundle)?.bundleIdentifier == identifier else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: bundle, configuration: config) { _, _ in exit(0) }
        RunLoop.main.run(until: Date().addingTimeInterval(10))
    }
}
