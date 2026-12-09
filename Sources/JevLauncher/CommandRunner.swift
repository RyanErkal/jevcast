import Darwin
import Foundation
import LauncherCore

/// Runs built-in commands, the user's own commands, and port lookups off the main thread.
/// Built-in steps run directly with fixed arguments. Only a command the user wrote in
/// Settings runs through a shell. Nothing typed, spoken, or chosen by Jev becomes command text.
enum CommandRunner {
    struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    static let commandTimeout: TimeInterval = 60
    static let lookupTimeout: TimeInterval = 5
    static let shortcutListTimeout: TimeInterval = 10

    /// Runs every step in order and returns the last step's standard output.
    static func run(_ command: SystemCommand) async throws -> String {
        if command.id == "local-ip" {
            return localIPAddress() ?? ""
        }
        if command.output == .background, let step = command.steps.first {
            try launch(step)
            return ""
        }
        // Interactive screenshot waits for the user to select an area; all other commands get a timeout.
        let timeout: TimeInterval? = command.id == "screenshot-area" ? nil : commandTimeout
        var output = ""
        for step in command.steps { output = try await capture(step, timeout: timeout) }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns this Mac's active local IPv4 address across Wi-Fi, Ethernet, and USB-C docks.
    static func localIPAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var candidates: [(rank: Int, name: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            let required = IFF_UP | IFF_RUNNING
            guard (flags & required) == required, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let rawName = current.pointee.ifa_name else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            guard !ip.hasPrefix("169.254.") else { continue }
            let name = String(cString: rawName)
            let rank: Int
            if name == "en0" { rank = 0 }
            else if name.hasPrefix("en") { rank = 1 }
            else if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("bridge") { continue }
            else { rank = 2 }
            candidates.append((rank, name, ip))
        }
        return candidates.min { lhs, rhs in
            lhs.rank != rhs.rank ? lhs.rank < rhs.rank : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }?.address
    }

    /// Rewrites `{input}` placeholders into `"$1"` without double-quoting when the user already wrote `"{input}"` or `'{input}'`.
    static func script(for template: String) -> String {
        let placeholder = CustomCommand.inputPlaceholder
        return template
            .replacingOccurrences(of: "\"\(placeholder)\"", with: "\"$1\"")
            .replacingOccurrences(of: "'\(placeholder)'", with: "\"$1\"")
            .replacingOccurrences(of: placeholder, with: "\"$1\"")
    }

    /// Runs a user's own command in zsh from the home folder and returns its trimmed output.
    /// Typed input never becomes script text: "{input}" becomes "$1", and the input is passed as that argument.
    static func run(_ command: CustomCommand, input: String? = nil) async throws -> String {
        let script = Self.script(for: command.command)
        let output = try await capture(["/bin/zsh", "-lc", script, "jevcast", input ?? ""],
                                       currentDirectory: NSHomeDirectory(), timeout: commandTimeout)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs an Apple Shortcut by the exact name that `shortcuts list` returned.
    static func runShortcut(_ name: String) async throws {
        _ = try await capture(["/usr/bin/shortcuts", "run", name], timeout: commandTimeout)
    }

    /// The names of the user's Shortcuts, or an empty list when the tool is missing.
    static func shortcutNames() async -> [String] {
        let output = (try? await capture(["/usr/bin/shortcuts", "list"], allowFailure: true, timeout: shortcutListTimeout)) ?? ""
        return output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Local TCP listeners owned by this user. Empty when lsof finds none.
    static func listeningPorts() async -> [ListeningPort] {
        let output = (try? await capture(["/usr/sbin/lsof"] + ListeningPorts.lsofArguments, allowFailure: true, timeout: lookupTimeout)) ?? ""
        return ListeningPorts.parse(output)
    }

    /// CPU, memory, uptime, command line, and working folder for each PID, from `ps` and `lsof`.
    static func processDetails(_ pids: [Int32]) async -> [Int32: ProcessSnapshot] {
        guard !pids.isEmpty else { return [:] }
        async let stats = try? capture(["/bin/ps"] + ProcessSnapshots.statsArguments(pids), allowFailure: true, timeout: lookupTimeout)
        async let executables = try? capture(["/bin/ps"] + ProcessSnapshots.executableArguments(pids), allowFailure: true, timeout: lookupTimeout)
        async let commandLines = try? capture(["/bin/ps"] + ProcessSnapshots.commandLineArguments(pids), allowFailure: true, timeout: lookupTimeout)
        async let folders = try? capture(["/usr/sbin/lsof"] + ProcessSnapshots.folderArguments(pids), allowFailure: true, timeout: lookupTimeout)
        return ProcessSnapshots.parse(stats: await stats ?? "", executables: await executables ?? "",
                                      commandLines: await commandLines ?? "", folders: await folders ?? "")
    }

    /// Asks a process to quit with SIGTERM, or ends it at once with SIGKILL when `force` is set.
    static func stop(_ listener: ListeningPort, force: Bool = false) throws {
        guard kill(listener.pid, force ? SIGKILL : SIGTERM) == 0 else {
            throw Failure(text: errno == EPERM
                ? "\(listener.command) belongs to another user and cannot be stopped from here."
                : "\(listener.command) is no longer running.")
        }
    }

    private static func launch(_ step: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: step[0])
        process.arguments = Array(step.dropFirst())
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure(text: "\(step[0]) could not start.") }
    }

    /// Runs one step in its own process group and returns its standard output. Both pipes are read
    /// while the process runs, so a command with a lot of output cannot fill a pipe and stall.
    /// Cancelling the task, or passing `timeout`, stops the entire process group (SIGTERM, then SIGKILL).
    static func capture(_ step: [String], currentDirectory: String? = nil, allowFailure: Bool = false, timeout: TimeInterval? = nil,
                        acceptedExitCodes: Set<Int32> = [0], requireEmptyStderr: Bool = false) async throws -> String {
        guard let executable = step.first, !executable.isEmpty else {
            throw Failure(text: "Command could not start.")
        }
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Plain threads, not DispatchQueue.global. On a small machine with a busy global pool,
                // the pool can accept a block and never start it; the command then never runs and
                // its caller waits for good.
                Thread.detachNewThread {
                    let name = (executable as NSString).lastPathComponent
                    var outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
                    guard pipe(&outPipe) == 0 else {
                        continuation.resume(throwing: Failure(text: "\(name) could not start."))
                        return
                    }
                    guard pipe(&errPipe) == 0 else {
                        close(outPipe[0]); close(outPipe[1])
                        continuation.resume(throwing: Failure(text: "\(name) could not start."))
                        return
                    }
                    _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
                    _ = fcntl(errPipe[0], F_SETFD, FD_CLOEXEC)

                    var actions: posix_spawn_file_actions_t?
                    posix_spawn_file_actions_init(&actions)
                    defer { posix_spawn_file_actions_destroy(&actions) }
                    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
                    posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
                    posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
                    if let currentDirectory {
                        posix_spawn_file_actions_addchdir_np(&actions, currentDirectory)
                    }

                    var attr: posix_spawnattr_t?
                    posix_spawnattr_init(&attr)
                    defer { posix_spawnattr_destroy(&attr) }
                    // Own process group before exec so timeout/cancel stops child processes too.
                    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
                    posix_spawnattr_setpgroup(&attr, 0)

                    guard !box.cancelled else {
                        close(outPipe[0]); close(outPipe[1]); close(errPipe[0]); close(errPipe[1])
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    let env = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
                    var pid: pid_t = 0
                    let spawnStatus = Self.withCStrings(step) { argv in
                        Self.withCStrings(env) { envp in
                            posix_spawn(&pid, executable, &actions, &attr, argv, envp)
                        }
                    }
                    close(outPipe[1]); close(errPipe[1])
                    guard spawnStatus == 0, pid > 0 else {
                        close(outPipe[0]); close(errPipe[0])
                        continuation.resume(throwing: Failure(text: "\(name) could not start."))
                        return
                    }

                    // A cancel that came while spawning found no PID yet; stop the new group immediately.
                    if !box.start(pid) {
                        box.terminateGroup()
                    }

                    let finished = DispatchSemaphore(value: 0)
                    if let timeout {
                        Thread.detachNewThread {
                            guard finished.wait(timeout: .now() + timeout) == .timedOut else { return }
                            box.timeout()
                        }
                    }

                    let outHandle = FileHandle(fileDescriptor: outPipe[0], closeOnDealloc: true)
                    let errHandle = FileHandle(fileDescriptor: errPipe[0], closeOnDealloc: true)
                    let errors = DispatchGroup()
                    nonisolated(unsafe) var errorData = Data()
                    errors.enter()
                    Thread.detachNewThread {
                        errorData = errHandle.readDataToEndOfFile()
                        errors.leave()
                    }
                    let outputData = outHandle.readDataToEndOfFile()
                    errors.wait()

                    var status: Int32 = 0
                    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                    box.markExited()
                    finished.signal()

                    let exitedNormally = (status & 0x7f) == 0
                    let exitCode = (status >> 8) & 0xff
                    let stdout = String(decoding: outputData, as: UTF8.self)
                    if box.cancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if box.timedOut {
                        continuation.resume(throwing: Failure(text: "\(name) took too long and was stopped."))
                    } else if requireEmptyStderr && !errorData.isEmpty {
                        continuation.resume(throwing: Failure(text: "\(name) could not verify the full result."))
                    } else if (exitedNormally && acceptedExitCodes.contains(exitCode)) || allowFailure {
                        continuation.resume(returning: stdout)
                    } else {
                        let line = String(decoding: errorData, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                        continuation.resume(throwing: Failure(text: line.isEmpty ? "\(name) failed with code \(exitCode)." : line))
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        let pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) } + [nil]
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}

/// The running process group of one `capture`, so cancelling or timing out stops the child and its descendants.
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var _exited = false
    private var _cancelled = false
    private var _timedOut = false
    var cancelled: Bool { lock.withLock { _cancelled } }
    var timedOut: Bool { lock.withLock { _timedOut } }

    /// Records the child's PID (and process group ID), or returns false when already cancelled.
    func start(_ pid: pid_t) -> Bool {
        lock.withLock {
            self.pid = pid
            return !_cancelled
        }
    }

    func markExited() {
        lock.withLock { _exited = true }
    }

    func cancel() {
        let shouldTerminate = lock.withLock { () -> Bool in
            _cancelled = true
            return pid > 0 && !_exited
        }
        if shouldTerminate { terminateGroup() }
    }

    func timeout() {
        let shouldTerminate = lock.withLock { () -> Bool in
            guard pid > 0, !_exited, !_cancelled else { return false }
            _timedOut = true
            return true
        }
        if shouldTerminate { terminateGroup() }
    }

    /// Sends SIGTERM to the whole process group, then escalates to SIGKILL if it is still running.
    func terminateGroup() {
        let pgid = lock.withLock { !_exited && pid > 0 ? pid : 0 }
        guard pgid > 0 else { return }
        _ = kill(-pgid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
            let stillAlive = self.lock.withLock { !self._exited && self.pid == pgid }
            if stillAlive { _ = kill(-pgid, SIGKILL) }
        }
    }
}
