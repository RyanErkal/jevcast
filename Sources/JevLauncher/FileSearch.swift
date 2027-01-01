import Foundation
import LauncherCore

public struct FileEntry: Identifiable, Sendable, Equatable {
    public let path: String
    public let name: String
    public let modifiedDate: Date?
    public let isDirectory: Bool

    public var id: String { "file:" + path }

    public init(path: String, name: String, modifiedDate: Date? = nil, isDirectory: Bool = false) {
        self.path = path
        self.name = name
        self.modifiedDate = modifiedDate
        self.isDirectory = isDirectory
    }
}

/// Bounded local file search backed by Spotlight's metadata index.
///
/// The parser and all filters live in LauncherCore. This type only resolves
/// configured scopes and turns metadata results into launchable entries.
@MainActor
protocol FileSearching: AnyObject {
    var onStatus: ((String) -> Void)? { get set }
    func stop()
    /// Calls `completion` with matches as they arrive. An empty list means the search ended with
    /// no match or an error, never that it is still running.
    func search(_ text: String, folders: [String], completion: @escaping ([FileEntry]) -> Void)
}

@MainActor
public final class FileSearch: FileSearching {
    public var onStatus: ((String) -> Void)?

    private let queue: OperationQueue
    private var request: FileSearchRequest?
    private var generation = UUID()

    public init() {
        queue = OperationQueue()
        queue.name = "Jevcast.Spotlight"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
    }

    deinit { request?.cancel() }

    public func stop() {
        guard let request else { return }
        generation = UUID()
        self.request = nil
        request.cancel()
    }

    public func search(_ text: String, folders: [String], completion: @escaping ([FileEntry]) -> Void) {
        stop()
        let current = generation
        let request = FileSearchRequest(queue: queue) { [weak self] status, results in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current else { return }
                self.onStatus?(status)
                if let results, self.generation == current { completion(results) }
            }
        }
        self.request = request
        request.start(text, folders: folders)
    }
}

extension FileSearch {
    nonisolated static func predicate(for query: FileSearchQuery, now: Date = Date(), calendar: Calendar = .current) -> NSPredicate {
        var predicates = query.nameQuery.split(separator: " ").map {
            NSPredicate(format: "%K CONTAINS[cd] %@", NSMetadataItemFSNameKey, String($0))
        }
        if let kind = query.kind {
            let extensions = kind.fileExtensions
            if kind == .folder {
                predicates.append(NSPredicate(format: "%K == %@", "kMDItemContentType", "public.folder"))
            } else {
                // Spotlight's content type tree also finds files whose
                // extension is not listed, such as camera raw formats. The
                // extension list stays as a fallback for untyped files.
                let types = Self.contentTypes(for: kind).map {
                    NSPredicate(format: "%K == %@", Self.contentTypeTreeKey, $0)
                } + extensions.map { NSPredicate(format: "%K LIKE[cd] %@", NSMetadataItemFSNameKey, "*." + $0) }
                predicates.append(types.count == 1 ? types[0] : NSCompoundPredicate(orPredicateWithSubpredicates: types))
            }
        }
        if let interval = query.modifiedInterval(now: now, calendar: calendar) {
            predicates.append(NSPredicate(format: "%K >= %@", NSMetadataItemFSContentChangeDateKey, interval.start as NSDate))
            predicates.append(NSPredicate(format: "%K < %@", NSMetadataItemFSContentChangeDateKey, interval.end as NSDate))
        }
        // Spotlight rejects AND/OR predicates containing only one child.
        if predicates.isEmpty { return NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*") }
        return predicates.count == 1 ? predicates[0] : NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
    }

    nonisolated static let contentTypeTreeKey = "kMDItemContentTypeTree"
    /// Status suffix when Spotlight returned more matches than the launcher reads.
    nonisolated static let narrowHint = "Recent matches; narrow your search"

    /// Uniform Type Identifiers that Spotlight can match in a file's content
    /// type tree. Kinds without a single fitting type (documents) and folders
    /// return an empty list and use extensions only.
    nonisolated static func contentTypes(for kind: FileSearchQuery.Kind) -> [String] {
        switch kind {
        case .pdf: return ["com.adobe.pdf"]
        // public.image includes public.camera-raw-image (CR2, NEF, ARW, DNG).
        case .image: return ["public.image"]
        case .audio: return ["public.audio"]
        case .video: return ["public.movie"]
        case .document, .folder: return []
        }
    }

    /// Accepts a Spotlight result when it passes every parsed filter. A file
    /// whose content type conforms to the kind's type is accepted even when
    /// its extension is not in the kind's extension list.
    nonisolated static func accepts(
        query: FileSearchQuery,
        name: String,
        path: String,
        isDirectory: Bool,
        modifiedDate: Date?,
        now: Date = Date(),
        calendar: Calendar = .current,
        contentTypes: () -> [String]
    ) -> Bool {
        if query.matches(name: name, path: path, isDirectory: isDirectory, modifiedDate: modifiedDate, now: now, calendar: calendar) {
            return true
        }
        guard query.isValid, let kind = query.kind, !isDirectory else { return false }
        let wanted = Self.contentTypes(for: kind)
        guard !wanted.isEmpty, contentTypes().contains(where: wanted.contains) else { return false }
        if !query.nameQuery.isEmpty {
            let foldedName = FileSearchQuery.fold(name)
            let allWords = query.foldedWords.allSatisfy { foldedName.contains($0) }
            guard allWords else { return false }
        }
        if let interval = query.modifiedInterval(now: now, calendar: calendar) {
            guard let modifiedDate, modifiedDate >= interval.start, modifiedDate < interval.end else { return false }
        }
        return true
    }

    /// Chooses which Spotlight results to evaluate. Results arrive newest
    /// first, and only the first ``recentLimit`` are read in full. Past that
    /// cap, up to ``nameScanLimit`` results are checked by file name alone,
    /// and exact or prefix name matches are added, so an older file with the
    /// requested name is not lost behind many recent partial matches.
    nonisolated static func candidateIndices(
        total: Int,
        recentLimit: Int,
        nameScanLimit: Int,
        extraLimit: Int,
        nameQuery: String,
        cancelled: () -> Bool = { false },
        name: (Int) -> String?
    ) -> [Int] {
        let recent = min(max(0, total), max(0, recentLimit))
        var indices = Array(0..<recent)
        guard total > recent, !nameQuery.isEmpty, extraLimit > 0 else { return indices }
        let end = min(total, recent + max(0, nameScanLimit))
        guard end > recent else { return indices }
        let foldedQuery = FileSearchQuery.fold(nameQuery)
        guard !foldedQuery.isEmpty else { return indices }
        var extra = 0
        for index in recent..<end {
            guard !cancelled() else { return [] }
            guard let candidate = name(index), FileSearchQuery.fold(candidate).hasPrefix(foldedQuery) else { continue }
            indices.append(index)
            extra += 1
            if extra >= extraLimit { break }
        }
        return indices
    }

    /// Scores a file name: 1 for an exact match, 0.95 for a prefix, and up
    /// to 0.65 for matching words.
    nonisolated static func nameRelevance(name: String, nameQuery: String) -> Double {
        nameRelevance(name: name, foldedQuery: FileSearchQuery.fold(nameQuery))
    }

    nonisolated static func nameRelevance(name: String, foldedQuery: String) -> Double {
        guard !foldedQuery.isEmpty else { return 0 }
        let foldedName = FileSearchQuery.fold(name)
        if foldedName == foldedQuery { return 1.0 }
        if foldedName.hasPrefix(foldedQuery) { return 0.95 }
        let words = foldedQuery.split(separator: " ").map(String.init)
        let matched = words.filter { foldedName.contains($0) }.count
        guard !words.isEmpty else { return 0 }
        return 0.65 * Double(matched) / Double(words.count)
    }

    nonisolated static func normalizedScopes(_ folders: [String]) -> [URL] {
        var seen = Set<String>()
        return folders.compactMap { folder in
            let path = expandedPath(folder)
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: url.path), seen.insert(url.path).inserted else { return nil }
            return url
        }
    }

    nonisolated static func effectiveScopes(for query: FileSearchQuery, configured: [URL]) -> [URL] {
        guard let requested = requestedScope(for: query) else { return configured }
        var result: [URL] = []
        for root in configured {
            if isInside(requested.path, root.path) {
                // The requested scope is narrower than a configured root.
                result.append(requested)
            } else if isInside(root.path, requested.path) {
                // A configured root is narrower than the requested scope.
                result.append(root)
            }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.path).inserted }
    }

    nonisolated static func requestedScope(for query: FileSearchQuery) -> URL? {
        if let scopePath = query.scopePath {
            return URL(fileURLWithPath: expandedPath(scopePath)).standardizedFileURL.resolvingSymlinksInPath()
        }
        guard let scope = query.scope else { return nil }
        let folder: String
        switch scope {
        case .downloads: folder = "Downloads"
        case .desktop: folder = "Desktop"
        case .documents: folder = "Documents"
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(folder).standardizedFileURL.resolvingSymlinksInPath()
    }

    nonisolated static func expandedPath(_ value: String) -> String {
        if value.lowercased().hasPrefix("file://"), let url = URL(string: value) { return url.path }
        if value == "~" { return NSHomeDirectory() }
        if value.hasPrefix("~/") { return NSHomeDirectory() + String(value.dropFirst(1)) }
        return value
    }

    nonisolated static func isInsideAnyScope(_ path: String, scopes: [URL]) -> Bool {
        scopes.contains { isInside(path, $0.path) }
    }

    nonisolated static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Folder names that hold build output or third-party code. Mixed searches
    /// skip them; explicit file searches keep them.
    nonisolated static let buildFolders: Set<String> = ["node_modules", "dist", "build", ".build", "DerivedData", "Pods", "vendor", "__pycache__", "site-packages", "venv"]

    /// True when a result is noise for this query. Every search skips Git
    /// internals, dependency folders, app bundles, caches, and Trash. Mixed
    /// (non-explicit) searches also skip `~/Library`, hidden items, and build
    /// folders. Explicit searches keep `~/Library` and build folders, and skip
    /// hidden items unless the query itself names one.
    nonisolated static func isNoise(_ path: String, query: FileSearchQuery, home: String = NSHomeDirectory()) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains(where: { component in
            component == ".git" || component == "node_modules" || component == ".Trash" || component.hasSuffix(".app")
        }) { return true }
        if path.contains("/Library/Caches/") { return true }
        let hidden = components.contains { $0.hasPrefix(".") && $0 != "." && $0 != ".." }
        guard query.isExplicitFileSearch else {
            let library = (home.hasSuffix("/") ? home : home + "/") + "Library"
            if path == library || path.hasPrefix(library + "/") { return true }
            return hidden || components.contains(where: { buildFolders.contains(String($0)) }) || path.contains("/pkg/mod/")
        }
        return hidden && !targetsHidden(query)
    }

    /// True when the query names a hidden file or folder, such as `.env` or `in:~/.config`.
    nonisolated static func targetsHidden(_ query: FileSearchQuery) -> Bool {
        let paths = [query.scopePath, query.explicitPath].compactMap { $0 }
        let pathComponents = paths.flatMap { $0.split(separator: "/").map(String.init) }
        let words = query.nameQuery.split(separator: " ").map(String.init)
        return (pathComponents + words).contains { $0.hasPrefix(".") && $0 != "." && $0 != ".." }
    }
}
