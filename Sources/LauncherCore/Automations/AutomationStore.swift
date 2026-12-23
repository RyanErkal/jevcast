import Foundation

/// Files under `~/Library/Application Support/Jevcast/Automations`. Shared by the app and the runner.
///
/// Thread safety: every public method takes an internal lock, so one instance may be used from any thread.
/// Between processes, each file is replaced atomically (temp file + rename); readers always see a whole file.
public final class AutomationStore: @unchecked Sendable {
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Jevcast/Automations", isDirectory: true)
    }

    public let root: URL
    private let lock = NSLock()
    /// Run records already read, by automation and run, each with the file it came from. A finished run never changes, and the runner looks at the same ones every 30 seconds.
    private var records: [String: [String: (file: SecureFile.Mark, run: RunRecord)]] = [:]

    /// Working folders for staged runs, beside the store and never inside it, so an agent that may write
    /// its staging folder can never reach automation state.
    public var stagingRoot: URL { root.deletingLastPathComponent().appendingPathComponent("AutomationStaging", isDirectory: true) }

    public init(root: URL = AutomationStore.defaultRoot) { self.root = root }

    // MARK: Automations

    public func loadAutomations() -> (automations: [Automation], problems: [String: String]) {
        locked {
            var list: [Automation] = [], problems: [String: String] = [:]
            for name in automationFolderNames() {
                do {
                    guard let data = try SecureFile.read(folder(name).appendingPathComponent("automation.json"), maxBytes: SecureFile.maxJSON)
                    else { problems[name] = "automation.json is missing."; continue }
                    let a = try AutomationJSON.decoder().decode(Automation.self, from: data)
                    guard a.id == name else { problems[name] = "The ID inside does not match the folder."; continue }
                    guard a.version == Automation.formatVersion else { problems[name] = "Made by a newer Jevcast."; continue }
                    list.append(a)
                } catch { problems[name] = "\(error)" }
            }
            return (list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, problems)
        }
    }

    public func automation(id: String) -> Automation? {
        guard AutomationID.isValid(id) else { return nil }
        return locked {
            guard let dir = try? automationDir(id, create: false),
                  let data = try? SecureFile.read(dir.appendingPathComponent("automation.json"), maxBytes: SecureFile.maxJSON),
                  let automation = try? AutomationJSON.decoder().decode(Automation.self, from: data),
                  automation.id == id, automation.version == Automation.formatVersion else { return nil }
            return automation
        }
    }

    /// Writes the definition as given. The caller manages `revision` and `updated`.
    public func save(_ automation: Automation) throws {
        try locked {
            let dir = try automationDir(automation.id, create: true)
            try SecureFile.write(try AutomationJSON.encoder().encode(automation), to: dir.appendingPathComponent("automation.json"))
        }
    }

    /// Moves the automation's folder, with its runs, to the Trash.
    public func remove(id: String) throws {
        try locked {
            let dir = try automationDir(id, create: false)
            try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        }
    }

    public func state(for id: String) -> AutomationState {
        guard AutomationID.isValid(id) else { return AutomationState() }
        return locked {
            guard let data = try? SecureFile.read(folder(id).appendingPathComponent("state.json"), maxBytes: SecureFile.maxJSON),
                  let s = try? AutomationJSON.decoder().decode(AutomationState.self, from: data) else { return AutomationState() }
            return s
        }
    }

    public func saveState(_ state: AutomationState, for id: String) throws {
        try locked {
            let dir = try automationDir(id, create: true)
            try SecureFile.write(try AutomationJSON.encoder().encode(state), to: dir.appendingPathComponent("state.json"))
        }
    }

    // MARK: Runs

    /// Newest first.
    public func runs(for id: String, limit: Int) -> [RunRecord] {
        guard AutomationID.isValid(id), limit > 0 else { return [] }
        return locked { loadRuns(id, limit: limit) }
    }

    /// Newest first across every automation.
    public func allRecentRuns(limit: Int) -> [RunRecord] {
        guard limit > 0 else { return [] }
        return locked {
            let all = automationFolderNames().flatMap { loadRuns($0, limit: limit) }
            return Array(all.sorted { ($0.queued, $0.id) > ($1.queued, $1.id) }.prefix(limit))
        }
    }

    public func run(automationID: String, runID: String) -> RunRecord? {
        guard AutomationID.isValid(automationID), RunID.isValid(runID) else { return nil }
        return locked { loadRun(automationID, runID) }
    }

    public func saveRun(_ run: RunRecord) throws {
        try locked {
            let dir = try runDir(run.automationID, run.id, create: true)
            try SecureFile.write(try AutomationJSON.encoder().encode(run), to: dir.appendingPathComponent("run.json"))
        }
    }

    /// Writes a new run only when no run with this ID exists. Returns false, and writes nothing, when one does.
    /// Only the runner (one process, under `runner.lock`) creates runs, so check and write do not race.
    public func createRun(_ run: RunRecord) throws -> Bool {
        try locked {
            if loadRun(run.automationID, run.id) != nil { return false }
            let dir = try runDir(run.automationID, run.id, create: true)
            let file = dir.appendingPathComponent("run.json")
            // A run.json that exists but cannot be read still claims the ID.
            if SafeFS.lstatPath(file.path) != nil { return false }
            try SecureFile.write(try AutomationJSON.encoder().encode(run), to: file)
            return true
        }
    }

    /// The run's folder. Not created. Returns a path under a placeholder when the IDs are invalid, so callers cannot escape the root.
    public func runFolder(automationID: String, runID: String) -> URL {
        guard AutomationID.isValid(automationID), RunID.isValid(runID) else { return root.appendingPathComponent("invalid", isDirectory: true) }
        return folder(automationID).appendingPathComponent("runs", isDirectory: true).appendingPathComponent(runID, isDirectory: true)
    }

    public func readOutput(_ run: RunRecord) -> String? {
        guard let name = run.outputFile,
              let data = try? readRunFile(automationID: run.automationID, runID: run.id, name: name, maxBytes: SecureFile.maxOutput)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Writes one file (0600) inside the run folder, creating the folder.
    public func writeRunFile(automationID: String, runID: String, name: String, data: Data) throws {
        guard SecureFile.isSafeName(name) else { throw AutomationStoreError.invalidID(name) }
        try locked {
            let dir = try runDir(automationID, runID, create: true)
            try SecureFile.write(data, to: dir.appendingPathComponent(name))
        }
    }

    /// Names of the files in a run folder, sorted. Empty when the folder is missing.
    public func runFileNames(automationID: String, runID: String) -> [String] {
        locked {
            guard let dir = try? runDir(automationID, runID, create: false),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
            return names.filter(SecureFile.isSafeName).sorted()
        }
    }

    public func readRunFile(automationID: String, runID: String, name: String, maxBytes: Int = 2 * 1024 * 1024) throws -> Data? {
        guard SecureFile.isSafeName(name) else { throw AutomationStoreError.invalidID(name) }
        return try locked {
            let dir = try runDir(automationID, runID, create: false)
            return try SecureFile.read(dir.appendingPathComponent(name), maxBytes: maxBytes)
        }
    }

    // MARK: Requests

    public func submit(_ request: RunnerRequest) throws {
        guard RunID.isValid(request.id) else { throw AutomationStoreError.invalidID(request.id) }
        try locked {
            let dir = try requestsDir(create: true)
            try SecureFile.write(try AutomationJSON.encoder().encode(request), to: dir.appendingPathComponent(request.id + ".json"))
        }
    }

    /// Oldest first. Unreadable files are skipped and left for `removeRequest`.
    public func pendingRequests() -> [RunnerRequest] {
        locked {
            guard let dir = try? requestsDir(create: false),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
            let list: [RunnerRequest] = names.prefix(1000).compactMap { name in
                guard name.hasSuffix(".json"), RunID.isValid(String(name.dropLast(5))),
                      let data = try? SecureFile.read(dir.appendingPathComponent(name), maxBytes: 64 * 1024),
                      let r = try? AutomationJSON.decoder().decode(RunnerRequest.self, from: data),
                      r.id + ".json" == name else { return nil }
                return r
            }
            return list.sorted { ($0.created, $0.id) < ($1.created, $1.id) }
        }
    }

    /// IDs of request files that could not be read, so the runner can drop them.
    public func unreadableRequestIDs() -> [String] {
        locked {
            guard let dir = try? requestsDir(create: false),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
            return names.sorted().prefix(1000).compactMap { name in
                guard name.hasSuffix(".json"), RunID.isValid(String(name.dropLast(5))) else { return nil }
                if let data = try? SecureFile.read(dir.appendingPathComponent(name), maxBytes: 64 * 1024),
                   let request = try? AutomationJSON.decoder().decode(RunnerRequest.self, from: data),
                   request.id + ".json" == name { return nil }
                return String(name.dropLast(5))
            }
        }
    }

    public func removeRequest(id: String) {
        guard RunID.isValid(id) else { return }
        locked {
            guard let dir = try? requestsDir(create: false) else { return }
            unlink(dir.appendingPathComponent(id + ".json").path)
        }
    }

    // MARK: Settings and heartbeat

    public func loadSettings() -> AutomationSettings {
        locked { decodeTop("settings.json") ?? AutomationSettings() }
    }

    public func saveSettings(_ settings: AutomationSettings) throws {
        try locked { try encodeTop(settings, "settings.json") }
    }

    public func readHeartbeat() -> RunnerHeartbeat? { locked { decodeTop("runner.json") } }

    public func writeHeartbeat(_ heartbeat: RunnerHeartbeat) throws {
        try locked { try encodeTop(heartbeat, "runner.json") }
    }

    // MARK: Other files in the root

    /// Reads a small JSON file directly in the root. Nil when missing or unreadable.
    public func readTopFile<T: Decodable>(_ type: T.Type, name: String) -> T? {
        guard SecureFile.isSafeName(name) else { return nil }
        return locked { decodeTop(name) }
    }

    /// Writes a JSON file (0600) directly in the root, creating the root.
    public func writeTopFile<T: Encodable>(_ value: T, name: String) throws {
        guard SecureFile.isSafeName(name), !["settings.json", "runner.json"].contains(name) else { throw AutomationStoreError.invalidID(name) }
        try locked { try encodeTop(value, name) }
    }

    /// The raw bytes of a small file directly in the root. Nil when missing or unreadable.
    public func readTopData(_ name: String) -> Data? {
        guard SecureFile.isSafeName(name) else { return nil }
        return locked { (try? SecureFile.read(root.appendingPathComponent(name), maxBytes: SecureFile.maxJSON)) ?? nil }
    }

    /// True when a file with this name exists directly in the root.
    public func hasTopFile(_ name: String) -> Bool {
        guard SecureFile.isSafeName(name) else { return false }
        return locked { (try? SecureFile.read(root.appendingPathComponent(name), maxBytes: SecureFile.maxJSON)) != nil }
    }

    /// Creates the root folder (0700) when it is missing.
    public func ensureRoot() throws {
        try locked { try createParentsOfRoot(); try SecureFile.ensureDirectory(root) }
    }

    /// The caller must hold this descriptor for the runner's entire lifetime and never unlink it.
    public func acquireRunnerLock() throws -> Int32? {
        try ensureRoot()
        return try SecureFile.acquireLock(in: root)
    }

    // MARK: Prune

    /// Deletes finished runs beyond each automation's `keepRuns` or older than `historyDays`.
    /// Active runs, runs waiting for the user, and runs that still hold evidence (see `keepsEvidence`)
    /// are never removed. Returns how many were removed.
    @discardableResult
    public func prune(now: Date, settings: AutomationSettings) -> Int {
        locked {
            var removed = 0
            let cutoff = now.addingTimeInterval(-Double(max(settings.historyDays, 1)) * 86400)
            for id in automationFolderNames() {
                let keep: Int = {
                    guard let data = try? SecureFile.read(folder(id).appendingPathComponent("automation.json"), maxBytes: SecureFile.maxJSON),
                          let a = try? AutomationJSON.decoder().decode(Automation.self, from: data) else { return Policy().keepRuns }
                    return max(a.policy.keepRuns, 1)
                }()
                var offered = Set<String>()
                for (index, run) in loadRuns(id, limit: 100_000).enumerated() {
                    let evidence = keepsEvidence(id, run, newerOffers: &offered)
                    guard run.state.isFinished, !evidence else { continue }
                    let old = (run.finished ?? run.queued) < cutoff
                    guard index >= keep || old else { continue }
                    if (try? FileManager.default.removeItem(at: runFolder(automationID: id, runID: run.id))) != nil { removed += 1 }
                }
            }
            return removed
        }
    }

    /// Deletes every finished run folder now, for "Delete finished history". Active runs and runs
    /// waiting for the user stay. Returns how many were removed.
    @discardableResult
    public func removeFinishedRuns() -> Int {
        locked {
            var removed = 0
            for id in automationFolderNames() {
                var offered = Set<String>()
                for run in loadRuns(id, limit: 100_000) {
                    let evidence = keepsEvidence(id, run, newerOffers: &offered)
                    guard run.state.isFinished, !evidence else { continue }
                    if (try? FileManager.default.removeItem(at: runFolder(automationID: id, runID: run.id))) != nil { removed += 1 }
                }
            }
            return removed
        }
    }

    // MARK: Private helpers (call with the lock held)

    /// True when the run's files are still needed: a program it started that may still run (its record is
    /// what blocks later work), or a report it offered that is shown and waits for its posting receipt, or
    /// that no newer run offers again. Call newest run first; `newerOffers` collects what newer runs offered,
    /// so a report offered again later lets the older offer go.
    private func keepsEvidence(_ id: String, _ run: RunRecord, newerOffers: inout Set<String>) -> Bool {
        let dir = runFolder(automationID: id, runID: run.id)
        var keep = run.orphanPGID != nil && OrphanRecovery.groupMayRun(pgid: run.orphanPGID, start: run.orphanStart)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasSuffix("-fetch-child.json") {
            let child = (try? SecureFile.read(dir.appendingPathComponent(name), maxBytes: 64 * 1024)).flatMap { $0 }
                .flatMap { try? AutomationJSON.decoder().decode(FetchToolChild.self, from: $0) } ?? FetchToolChild(pgid: 0, start: nil)
            if child.pgid <= 1 || OrphanRecovery.groupMayRun(pgid: child.pgid, start: child.start) { keep = true }
        }
        if let data = (try? SecureFile.read(dir.appendingPathComponent(PublicationRecord.fileName), maxBytes: SecureFile.maxJSON)).flatMap({ $0 }),
           let record = try? JSONDecoder().decode(PublicationRecord.self, from: data) {
            let pending = record.items.filter { $0.state == .pending }
            if !pending.isEmpty {
                if names.contains(PresentationProof.fileName) { keep = true }
                else if pending.contains(where: { !newerOffers.contains($0.job + "|" + $0.periodKey) }) { keep = true }
            }
            for item in record.items { newerOffers.insert(item.job + "|" + item.periodKey) }
        }
        return keep
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    private func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    private func automationDir(_ id: String, create: Bool) throws -> URL {
        guard AutomationID.isValid(id) else { throw AutomationStoreError.invalidID(id) }
        let dir = folder(id)
        if create {
            try createParentsOfRoot()
            try SecureFile.ensureDirectory(root)
            try SecureFile.ensureDirectory(dir)
        } else {
            guard try SecureFile.isDirectory(root), try SecureFile.isDirectory(dir) else { throw AutomationStoreError.io("No automation \(id)") }
        }
        return dir
    }

    private func runDir(_ automationID: String, _ runID: String, create: Bool) throws -> URL {
        guard RunID.isValid(runID) else { throw AutomationStoreError.invalidID(runID) }
        let base = try automationDir(automationID, create: create)
        let runs = base.appendingPathComponent("runs", isDirectory: true)
        let dir = runs.appendingPathComponent(runID, isDirectory: true)
        if create {
            try SecureFile.ensureDirectory(runs); try SecureFile.ensureDirectory(dir)
        } else {
            guard try SecureFile.isDirectory(runs), try SecureFile.isDirectory(dir) else { throw AutomationStoreError.io("No run \(runID)") }
        }
        return dir
    }

    private func requestsDir(create: Bool) throws -> URL {
        let dir = root.appendingPathComponent("requests", isDirectory: true)
        if create {
            try createParentsOfRoot(); try SecureFile.ensureDirectory(root); try SecureFile.ensureDirectory(dir)
        } else {
            guard try SecureFile.isDirectory(root), try SecureFile.isDirectory(dir) else { throw AutomationStoreError.io("No requests") }
        }
        return dir
    }

    /// `Application Support/Jevcast` may not exist yet. Parents are created normally; the root itself is checked.
    private func createParentsOfRoot() throws {
        try SecureFile.ensureParents(of: root)
    }

    private func automationFolderNames() -> [String] {
        guard (try? SecureFile.isDirectory(root)) == true,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter { AutomationID.isValid($0) && $0 != "requests" && $0 != StagedClaims.folderName
            && ((try? SecureFile.isDirectory(folder($0))) == true) }.sorted()
    }

    private func loadRuns(_ id: String, limit: Int) -> [RunRecord] {
        let runs = folder(id).appendingPathComponent("runs", isDirectory: true)
        guard (try? SecureFile.isDirectory(folder(id))) == true, (try? SecureFile.isDirectory(runs)) == true,
              let names = try? FileManager.default.contentsOfDirectory(atPath: runs.path) else { return [] }
        var list: [RunRecord] = []
        let known = Set(names.filter(RunID.isValid))
        for name in known {
            if let r = loadRun(id, name) { list.append(r) }
        }
        if let kept = records[id], kept.count > known.count || !kept.keys.allSatisfy(known.contains) {
            records[id] = kept.filter { known.contains($0.key) }
        }
        return Array(list.sorted { ($0.queued, $0.id) > ($1.queued, $1.id) }.prefix(limit))
    }

    private func loadRun(_ automationID: String, _ runID: String) -> RunRecord? {
        guard let dir = try? runDir(automationID, runID, create: false) else { return nil }
        let file = dir.appendingPathComponent("run.json")
        // Taken before the read: a file replaced in between is read again next time.
        let mark = try? SecureFile.mark(file)
        if let mark, let known = records[automationID]?[runID], known.file == mark { return known.run }
        guard let data = try? SecureFile.read(file, maxBytes: SecureFile.maxJSON),
              let run = try? AutomationJSON.decoder().decode(RunRecord.self, from: data),
              run.id == runID, run.automationID == automationID else { return nil }
        if let mark { records[automationID, default: [:]][runID] = (mark, run) }
        return run
    }

    private func decodeTop<T: Decodable>(_ name: String) -> T? {
        guard (try? SecureFile.isDirectory(root)) == true,
              let data = try? SecureFile.read(root.appendingPathComponent(name), maxBytes: SecureFile.maxJSON) else { return nil }
        return try? AutomationJSON.decoder().decode(T.self, from: data)
    }

    private func encodeTop<T: Encodable>(_ value: T, _ name: String) throws {
        try createParentsOfRoot(); try SecureFile.ensureDirectory(root)
        try SecureFile.write(try AutomationJSON.encoder().encode(value), to: root.appendingPathComponent(name))
    }
}
