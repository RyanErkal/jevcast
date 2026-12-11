import AppKit
import Foundation
import LauncherCore

// jevcast-runner: the background scheduler launchd keeps alive. See docs/plans/2026-09-26-automations.md (B3).
// `--root <dir>` uses another store folder (for manual checks).
// `--fetch-tool <spec>` serves a staged fetch worker's one tool over stdio, then exits.
// `--configure <file> [--check]` creates or updates paused automations from a reviewed definition file, then exits.

if CommandLine.arguments.dropFirst().elementsEqual(["--observe-app-exit"]) {
    AppExitObserver.run()
    exit(0)
}

var root = AutomationStore.defaultRoot
let args = CommandLine.arguments
if let i = args.firstIndex(of: "--root"), i + 1 < args.count { root = URL(fileURLWithPath: args[i + 1], isDirectory: true) }

if let i = args.firstIndex(of: "--fetch-tool") {
    exit(RunnerTools.serveFetchTool(specPath: i + 1 < args.count ? args[i + 1] : ""))
}
if let i = args.firstIndex(of: "--configure") {
    exit(RunnerTools.configure(file: i + 1 < args.count ? args[i + 1] : "", root: root, check: args.contains("--check")))
}

guard let lockFD = SingleInstance.acquire(root: root) else {
    log("Another runner is active. Exiting.")
    // KeepAlive is true, so launchd starts this copy again after any exit. The sleep keeps those
    // restarts to about one each 10 seconds while the other copy holds the lock. When the lock
    // frees, the next start takes over.
    sleep(10)
    exit(0)
}

let runner = Runner(store: AutomationStore(root: root))
let signalObserver = AutomationSignal.observe { runner.poke() }
let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
    runner.poke()
}

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let stopSources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        runner.shutdown {
            _ = lockFD
            exit(0)
        }
    }
    source.resume()
    return source
}

runner.start()
withExtendedLifetime((signalObserver, wakeObserver, stopSources)) {
    RunLoop.main.run()
}
