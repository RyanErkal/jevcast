import Foundation
import LauncherCore

/// One search owns its metadata query. All Spotlight calls, including stop and result
/// reads, run on the same serial operation queue. Cancellation never waits for that queue.
final class FileSearchRequest: @unchecked Sendable {
    private let queue: OperationQueue
    private let report: @Sendable (String, [FileEntry]?) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var isCancelled: Bool { lock.withLock { cancelled } }
    private var query: NSMetadataQuery?
    private var tokens: [NSObjectProtocol] = []
    private let maxScan = 640
    private let maxResults = 40
    /// How far past ``maxScan`` the final pass looks for exact or prefix
    /// name matches, reading only file names.
    private let maxNameScan = 8_000
    /// Tighter name-scan budget for background mixed searches so typing stays responsive.
    private let mixedMaxNameScan = 1_000
    private var lastPublished: [FileEntry]?

    init(queue: OperationQueue, report: @escaping @Sendable (String, [FileEntry]?) -> Void) {
        self.queue = queue
        self.report = report
    }

    func start(_ text: String, folders: [String]) {
        queue.addOperation { [self] in
            guard !isCancelled else { return }
            search(text, folders: folders)
        }
    }

    func cancel() {
        lock.withLock { cancelled = true }
        queue.addOperation { [self] in stop() }
    }

    private func stop() {
        query?.stop()
        query = nil
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens = []
    }

    private func search(_ text: String, folders: [String]) {
        let parsed = FileSearchQuery.parse(text)

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            report("Type a file name or filter.", [])
            return
        }
        guard parsed.isValid else {
            report(parsed.filterSummary, [])
            return
        }

        guard parsed.isExplicitFileSearch || parsed.nameQuery.count >= 2 else {
            report("", []); return
        }
        let configuredScopes = FileSearch.normalizedScopes(folders)
        guard !configuredScopes.isEmpty else {
            report("Add a search folder in Settings.", [])
            return
        }

        if let explicitPath = parsed.explicitPath {
            let path = URL(fileURLWithPath: FileSearch.expandedPath(explicitPath)).standardizedFileURL.resolvingSymlinksInPath().path
            guard FileSearch.isInsideAnyScope(path, scopes: configuredScopes) else {
                report("That path is outside your configured search folders.", [])
                return
            }
            let result = directEntry(path: path, query: parsed)
            let status = result.isEmpty ? "Path not found · \(path)" : "1 result · \(parsed.filterSummary)"
            report(status, result)
            return
        }

        let scopes = FileSearch.effectiveScopes(for: parsed, configured: configuredScopes)
        guard !scopes.isEmpty else {
            report("That folder is not in your configured search folders.", [])
            return
        }

        report("Searching · \(parsed.filterSummary)", nil)
        let metadataQuery = NSMetadataQuery()
        metadataQuery.operationQueue = queue
        metadataQuery.searchScopes = scopes.map(\.path)
        metadataQuery.predicate = FileSearch.predicate(for: parsed)
        metadataQuery.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSContentChangeDateKey, ascending: false)]
        metadataQuery.notificationBatchingInterval = 0.08
        query = metadataQuery

        let events: [(NSNotification.Name, Bool)] = [
            (.NSMetadataQueryGatheringProgress, false),
            (.NSMetadataQueryDidFinishGathering, true)
        ]
        for (name, finished) in events {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: metadataQuery, queue: nil) { [weak self] _ in
                self?.queue.addOperation { [weak self] in
                    self?.publish(finished: finished, parsed: parsed, scopes: scopes)
                }
            })
        }
        guard !isCancelled, metadataQuery.start() else {
            stop()
            report("File search could not start.", [])
            return
        }
    }

    private func publish(finished: Bool, parsed: FileSearchQuery, scopes: [URL]) {
        guard !isCancelled, let metadataQuery = query else { return }
        if finished {
            // A stopped query keeps its snapshot. Ignore later queued progress events.
            stop()
        } else {
            metadataQuery.disableUpdates()
        }
        let results = entries(from: metadataQuery, query: parsed, scopes: scopes, scanOlderNames: finished)
        if !finished { metadataQuery.enableUpdates() }
        guard !isCancelled else { return }
        let status: String
        if results.isEmpty {
            status = finished ? "No indexed matches. Check search folders and Spotlight indexing." : "Searching · " + parsed.filterSummary
        } else {
            let limit = metadataQuery.resultCount > maxScan ? " · " + FileSearch.narrowHint : ""
            status = "\(results.count) result\(results.count == 1 ? "" : "s") · \(parsed.filterSummary)" + limit
        }
        guard lastPublished != results, finished || !results.isEmpty else { report(status, nil); return }
        report(status, results)
        lastPublished = results
    }

    private func entries(
        from metadataQuery: NSMetadataQuery,
        query: FileSearchQuery,
        scopes: [URL],
        scanOlderNames: Bool
    ) -> [FileEntry] {
        let nameScanBudget = query.isExplicitFileSearch ? maxNameScan : mixedMaxNameScan
        let indices = FileSearch.candidateIndices(
            total: metadataQuery.resultCount,
            recentLimit: maxScan,
            nameScanLimit: scanOlderNames ? nameScanBudget : 0,
            extraLimit: maxResults,
            nameQuery: query.nameQuery, cancelled: { self.isCancelled }
        ) { index in
            metadataQuery.value(ofAttribute: NSMetadataItemFSNameKey, forResultAt: index) as? String
        }
        var candidates: [(entry: FileEntry, relevance: Double)] = []
        candidates.reserveCapacity(min(indices.count, maxResults * 4))
        let now = Date()
        let foldedQuery = FileSearchQuery.fold(query.nameQuery)

        for index in indices {
            if isCancelled { return [] }
            guard let item = metadataQuery.result(at: index) as? NSMetadataItem,
                  let rawPath = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            let path = rawPath.contains("/..") || rawPath.contains("/./")
                ? URL(fileURLWithPath: rawPath).standardizedFileURL.path
                : rawPath
            guard !FileSearch.isNoise(path, query: query), FileSearch.isInsideAnyScope(path, scopes: scopes) else { continue }

            let isDirectory = (item.value(forAttribute: "kMDItemContentType") as? String) == "public.folder"
            let modifiedDate = item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date
            let name = (item.value(forAttribute: NSMetadataItemFSNameKey) as? String) ?? (path as NSString).lastPathComponent
            guard FileSearch.accepts(
                query: query,
                name: name,
                path: path,
                isDirectory: isDirectory,
                modifiedDate: modifiedDate,
                now: now,
                contentTypes: { item.value(forAttribute: FileSearch.contentTypeTreeKey) as? [String] ?? [] }
            ) else { continue }

            let entry = FileEntry(path: path, name: name, modifiedDate: modifiedDate, isDirectory: isDirectory)
            candidates.append((entry, FileSearch.nameRelevance(name: entry.name, foldedQuery: foldedQuery)))
        }

        candidates.sort {
            if $0.relevance != $1.relevance { return $0.relevance > $1.relevance }
            let leftDate = $0.entry.modifiedDate ?? .distantPast
            let rightDate = $1.entry.modifiedDate ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            return $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending
        }
        return candidates.prefix(maxResults).map(\.entry)
    }

    private func directEntry(path: String, query: FileSearchQuery) -> [FileEntry] {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path), !FileSearch.isNoise(url.path, query: query) else { return [] }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentModificationDateKey])
        let isDirectory = (values?.isDirectory ?? false) && !(values?.isPackage ?? false)
        let modifiedDate = values?.contentModificationDate
        let name = url.lastPathComponent
        guard query.matches(name: name, path: url.path, isDirectory: isDirectory, modifiedDate: modifiedDate) else { return [] }
        return [FileEntry(path: url.path, name: name, modifiedDate: modifiedDate, isDirectory: isDirectory)]
    }
}
