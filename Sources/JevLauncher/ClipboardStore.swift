import Foundation
import Darwin
import LauncherCore

/// Why the saved index could not be used. The files it lists are then left alone.
enum ClipIndexProblem: Error, Sendable {
    case unreadable, damaged, unsupported

    var guidance: String {
        switch self {
        case .unreadable: return "Check that you can open index.json in the Clipboard folder, then retry."
        case .damaged: return "index.json is damaged. Replace it with a backup, but do not remove it, then retry."
        case .unsupported: return "A different version of Jevcast saved it. Update Jevcast to open it."
        }
    }
}

/// Blob files and the index for clipboard history. With a folder, everything is on disk
/// (folder 0700, files 0600); without one, blobs stay in memory. Used only by ClipboardWorker,
/// so one thread touches it at a time.
final class ClipboardStore {
    private(set) var folder: URL?
    private var memory: [UUID: [String: Data]] = [:]
    private let fm = FileManager.default
    private let removeItem: (URL) throws -> Void
    let previewDirectory: URL
    private(set) var failedDeletions: Set<URL> = []
    private(set) var indexSaveFailed = false
    private(set) var blobSaveFailed = false
    /// A folder whose index could not be used. `folder` is nil meanwhile, so new clips stay in
    /// memory and nothing here is written or deleted until the user retries, clears, or turns keeping off.
    private var protected: (folder: URL, problem: ClipIndexProblem)?
    var indexProblem: ClipIndexProblem? { protected?.problem }

    /// Failures stay visible until the same target is successfully removed.
    func remove(_ url: URL) {
        for attempt in 0..<2 {
            do {
                try removeItem(url)
                failedDeletions = failedDeletions.filter {
                    $0 != url && !$0.path.hasPrefix(url.path + "/")
                }
                return
            } catch {
                let error = error as NSError
                if error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                    failedDeletions = failedDeletions.filter { $0 != url && !$0.path.hasPrefix(url.path + "/") }
                    return
                }
                if attempt == 1 { failedDeletions.insert(url) }
            }
        }
    }

    func retryDeletions() {
        for url in failedDeletions { remove(url) }
    }

    init(folder: URL?, previewDirectory: URL = ClipboardStore.previewFolder, removeItem: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        self.folder = folder
        self.previewDirectory = previewDirectory
        self.removeItem = removeItem
    }

    static var defaultFolder: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Jevcast/Clipboard", isDirectory: true)
    }

    private struct IndexFile: Codable {
        var version = 1
        var entries: [ClipEntry]
    }
    /// Read first: entries from another version may not decode.
    private struct IndexHeader: Decodable { var version: Int }

    private var indexURL: URL? { folder?.appendingPathComponent("index.json") }
    private func itemFolder(_ id: UUID) -> URL? { folder?.appendingPathComponent(id.uuidString, isDirectory: true) }

    private func prepare(_ url: URL) throws {
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func writeFile(_ data: Data, to url: URL) throws {
        // mkstemp creates the staging file with mode 0600 before any private bytes are written.
        var template = Array(url.deletingLastPathComponent().appendingPathComponent(".clipboard-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        let temporary = String(cString: template)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var committed = false
        defer {
            try? handle.close()
            if !committed { remove(URL(fileURLWithPath: temporary)) }
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard rename(temporary, url.path) == 0 else { throw POSIXError(.EIO) }
        committed = true
    }

    // MARK: Index

    /// A missing index is a new store. Any other failure is a problem, never an empty history.
    private static func readIndex(_ url: URL, allowMissing: Bool) throws -> [ClipEntry] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile where allowMissing { return [] }
        catch { throw ClipIndexProblem.unreadable }
        guard let header = try? JSONDecoder().decode(IndexHeader.self, from: data) else { throw ClipIndexProblem.damaged }
        guard header.version == 1 else { throw ClipIndexProblem.unsupported }
        guard let file = try? JSONDecoder().decode(IndexFile.self, from: data) else { throw ClipIndexProblem.damaged }
        return file.entries
    }

    /// Entries in the index, newest first. Folders with no entry, left by a quit during a delete, are removed.
    /// When the index cannot be used, nothing is removed and the store keeps new clips in memory.
    func loadIndex(allowMissing: Bool = true) -> [ClipEntry] {
        guard let folder, let url = indexURL else { return [] }
        let entries: [ClipEntry]
        do { entries = try Self.readIndex(url, allowMissing: allowMissing) } catch {
            protected = (folder, error as? ClipIndexProblem ?? .unreadable)
            self.folder = nil
            return []
        }
        let ids = Set(entries.map(\.id))
        let children = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in children {
            if name.hasPrefix(".clipboard-") { remove(folder.appendingPathComponent(name)); continue }
            guard let id = UUID(uuidString: name), !ids.contains(id) else { continue }
            remove(folder.appendingPathComponent(name))
        }
        return entries
    }

    /// Tries a protected index again, and moves clips held in memory since then to disk. Nil while the problem remains.
    func recoverIndex() -> [ClipEntry]? {
        guard let (saved, problem) = protected else { return nil }
        stopProtecting()
        let entries = loadIndex(allowMissing: false)
        guard protected == nil else { return nil }
        let held = memory
        memory = [:]
        for (id, blobs) in held where !write(blobs, for: id) {
            folder = nil
            memory = held
            protected = (saved, problem)
            return nil
        }
        return entries
    }

    /// The user's own choice to clear, turn off, or stop keeping history also covers a protected folder.
    private func stopProtecting() {
        guard let saved = protected?.folder else { return }
        folder = saved
        protected = nil
    }

    func saveIndex(_ entries: [ClipEntry]) {
        guard let folder, let url = indexURL else { return }
        for attempt in 0..<2 {
            do {
                try prepare(folder)
                try writeFile(try JSONEncoder().encode(IndexFile(entries: entries)), to: url)
                indexSaveFailed = false
                return
            } catch {
                if attempt == 1 { indexSaveFailed = true }
            }
        }
    }

    // MARK: Blobs

    @discardableResult
    func write(_ blobs: [String: Data], for id: UUID) -> Bool {
        guard !blobs.isEmpty else { return true }
        guard let folder, let item = itemFolder(id) else { memory[id, default: [:]].merge(blobs) { $1 }; return true }
        do {
            try prepare(folder); try prepare(item)
            for (name, data) in blobs { try writeFile(data, to: item.appendingPathComponent(name)) }
            blobSaveFailed = false
            return true
        } catch {
            blobSaveFailed = true
            remove(item)
            return false
        }
    }

    func read(_ name: String, for id: UUID) -> Data? {
        guard let item = itemFolder(id) else { return memory[id]?[name] }
        return try? Data(contentsOf: item.appendingPathComponent(name))
    }

    /// A file for Quick Look, or nil when blobs are in memory.
    func fileURL(_ name: String, for id: UUID) -> URL? {
        guard let url = itemFolder(id)?.appendingPathComponent(name), fm.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func delete(_ ids: some Sequence<UUID>) {
        for id in ids {
            memory[id] = nil
            if let item = itemFolder(id) { remove(item) }
        }
    }

    /// Moves live blobs into memory, including entries not yet in the index, and deletes the folder.
    func goMemoryOnly(ids: Set<UUID>) {
        stopProtecting()
        guard let folder else { return }
        var moved = memory
        for child in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard let id = UUID(uuidString: child), ids.contains(id), let item = itemFolder(id),
                  let names = try? fm.contentsOfDirectory(atPath: item.path) else { continue }
            var blobs: [String: Data] = [:]
            for name in names { blobs[name] = try? Data(contentsOf: item.appendingPathComponent(name)) }
            moved[id] = blobs
        }
        remove(folder)
        self.folder = nil
        indexSaveFailed = false
        memory = moved
    }

    /// Writes memory blobs and the index into `folder`.
    func goPersistent(_ folder: URL, entries: [ClipEntry]) {
        guard failedDeletions.isEmpty, protected == nil else { return }
        self.folder = folder
        for (id, items) in memory {
            guard write(items, for: id) else {
                self.folder = nil
                remove(folder)
                return
            }
        }
        saveIndex(entries)
        guard !indexSaveFailed else {
            self.folder = nil
            remove(folder)
            return
        }
        memory = [:]
        blobSaveFailed = false
    }

    /// Removes the whole folder, or all memory blobs.
    func deleteAll() {
        stopProtecting()
        memory = [:]
        var targets = failedDeletions.union([previewDirectory])
        if let folder { targets.insert(folder) }
        for target in targets { remove(target) }
        if let folder, failedDeletions.contains(folder) {
            // Do not put new data inside a directory that is still scheduled for deletion.
            self.folder = nil
        }
        indexSaveFailed = false
        blobSaveFailed = false
    }

    /// Temporary files Quick Look shows, in a private folder. Removed when they close, at launch, and when history is cleared.
    static var previewFolder: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("JevcastClipboardPreview", isDirectory: true)
    }
    func removePreviewFiles() { remove(previewDirectory) }
}
