import Foundation
import SwiftData

@Model
final class PersistentDownloadRecord {
    #Index<PersistentDownloadRecord>([\.isDeleted, \.statusOrder, \.addedAt], [\.indexVersion], [\.isDeleted, \.isFinishedRecord])
    @Attribute(.unique) var gid: String
    var snapshot: Data?
    var isDeleted: Bool = false
    var completionObserved: Bool = false
    // Defaults allow lightweight migration of the existing store. Backfill is bounded.
    var indexVersion: Int = 0
    var searchText: String = ""
    var statusOrder: Int = 0
    var addedAt: Date = Date(timeIntervalSince1970: 0)
    var isTorrent: Bool = false
    var protocolName: String = ""
    var isFinishedRecord: Bool = false

    init(gid: String, snapshot: Data? = nil, isDeleted: Bool = false) {
        self.gid = gid
        self.snapshot = snapshot
        self.isDeleted = isDeleted
    }

    func index(_ task: DownloadTask) {
        searchText = (task.name + "\n" + task.destination).lowercased()
        statusOrder = task.status.sortOrder
        addedAt = task.addedAt
        isTorrent = task.isTorrentLike
        protocolName = task.protocolKind.rawValue
        isFinishedRecord = task.removalAction == .removeDownloadResult
        indexVersion = 1
    }
}

nonisolated struct DownloadHistoryPage {
    static let size = 100
    var tasks: [DownloadTask]
    var index: Int
    var totalCount: Int
    var pageCount: Int { max(1, (totalCount + Self.size - 1) / Self.size) }
    var hasNext: Bool { index + 1 < pageCount }
}

/// The database owns the archive. Only the current page and the engine working set
/// enter DownloadStore; short-lived contexts never retain every history payload.
@MainActor
final class DownloadHistoryStore {
    private let container: ModelContainer
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(context: ModelContext) throws {
        container = context.container
        encoder.outputFormatting = .sortedKeys
        while try backfillBatch() {}
    }

    private func makeContext() -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func backfillBatch() throws -> Bool {
        let context = makeContext()
        var descriptor = FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate { $0.indexVersion == 0 })
        descriptor.fetchLimit = DownloadHistoryPage.size
        let records = try context.fetch(descriptor)
        for record in records {
            if record.isDeleted { record.indexVersion = 1 }
            else if let task = try decodeSnapshot(record) { record.index(task) }
        }
        if context.hasChanges { try context.save() }
        return !records.isEmpty
    }

    private func decodeSnapshot(_ record: PersistentDownloadRecord) throws -> DownloadTask? {
        if let data = record.snapshot {
            do { return try decoder.decode(DownloadTask.self, from: data).disconnectedSnapshot }
            catch is DecodingError { /* Keep the original bytes for recovery. */ }
        }
        record.indexVersion = -1
        return nil
    }

    private func predicate(destination: SidebarDestination = .all, query: String = "",
                           excluding ids: Set<String> = []) -> Predicate<PersistentDownloadRecord> {
        let excluded = Array(ids)
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = #Predicate<PersistentDownloadRecord> { !$0.isDeleted && $0.indexVersion == 1 && !excluded.contains($0.gid)
            && (text.isEmpty || $0.searchText.contains(text)) }
        let scope: Predicate<PersistentDownloadRecord>
        switch destination {
        case .all: return base
        case .active: scope = #Predicate { $0.statusOrder == 0 }
        case .waiting: scope = #Predicate { $0.statusOrder == 1 || $0.statusOrder == 2 }
        case .completed: scope = #Predicate { $0.statusOrder == 4 }
        case .failed: scope = #Predicate { $0.statusOrder == 3 }
        case .torrents: scope = #Predicate { $0.isTorrent }
        case .ed2k: scope = #Predicate { $0.protocolName == "ED2K" }
        case .browserCapture: scope = #Predicate { _ in false }
        }
        return #Predicate { base.evaluate($0) && scope.evaluate($0) }
    }

    func loadPage(destination: SidebarDestination = .all, query: String = "", index: Int = 0,
                  excluding ids: Set<String> = []) throws -> DownloadHistoryPage {
        let filter = predicate(destination: destination, query: query, excluding: ids)
        while true {
            let context = makeContext()
            var descriptor = FetchDescriptor<PersistentDownloadRecord>(predicate: filter,
                sortBy: [SortDescriptor(\.statusOrder), SortDescriptor(\.addedAt, order: .reverse), SortDescriptor(\.gid)])
            let count = try context.fetchCount(descriptor)
            let page = min(max(0, index), max(0, (count - 1) / DownloadHistoryPage.size))
            descriptor.fetchLimit = DownloadHistoryPage.size
            descriptor.fetchOffset = page * DownloadHistoryPage.size
            let tasks = try context.fetch(descriptor).compactMap { try decodeSnapshot($0) }
            if !context.hasChanges { return DownloadHistoryPage(tasks: tasks, index: page, totalCount: count) }
            try context.save() // Refill the page and recount after excluding unreadable rows.
        }
    }

    func pageIndex(containing task: DownloadTask, excluding ids: Set<String>) throws -> Int {
        let base = predicate(excluding: ids)
        let order = task.status.sortOrder
        let date = task.addedAt
        let gid = task.id
        let preceding = #Predicate<PersistentDownloadRecord> { row in
            base.evaluate(row) && (row.statusOrder < order || (row.statusOrder == order &&
                (row.addedAt > date || (row.addedAt == date && row.gid < gid))))
        }
        return try makeContext().fetchCount(FetchDescriptor(predicate: preceding)) / DownloadHistoryPage.size
    }

    /// Scan only on explicit file deletion. SwiftData releases each batch on the worker.
    @concurrent
    private static func scanFileOwners(in container: ModelContainer, candidates: Set<String>,
                                       excluding gid: String) async throws -> Set<String> {
        let context = ModelContext(container)
        let decoder = JSONDecoder()
        let owners = FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate {
            !$0.isDeleted && $0.indexVersion == 1 && $0.gid != gid
        })
        var protected = Set<String>()
        try context.enumerate(owners, batchSize: DownloadHistoryPage.size) { row in
            try Task.checkCancellation()
            guard !candidates.isSubset(of: protected), let data = row.snapshot else { return }
            let other = try decoder.decode(DownloadTask.self, from: data)
            DownloadTaskFileTrash.protectPaths(of: other, candidates: candidates, protected: &protected)
        }
        return protected
    }

    func protectedPaths(candidates: Set<String>, excluding gid: String) async throws -> Set<String> {
        try await Self.scanFileOwners(in: container, candidates: candidates, excluding: gid)
    }

    func counts(excluding ids: Set<String>) throws -> [SidebarDestination: Int] {
        let context = makeContext()
        return try Dictionary(uniqueKeysWithValues: SidebarDestination.allCases.map { destination in
            (destination, try context.fetchCount(FetchDescriptor<PersistentDownloadRecord>(predicate: predicate(destination: destination, excluding: ids))))
        })
    }

    func load(ids: Set<String>) throws -> [DownloadTask] {
        guard !ids.isEmpty else { return [] }
        let requested = Array(ids)
        let context = makeContext()
        let records = try context.fetch(FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate {
            requested.contains($0.gid) && !$0.isDeleted && $0.indexVersion == 1
        }))
        let tasks = try records.compactMap { try decodeSnapshot($0) }
        if context.hasChanges { try context.save() }
        return tasks
    }

    var deletedIDs: Set<String> {
        get throws { try deletedIDs(matching: nil) }
    }

    func deletedIDs(matching ids: Set<String>?) throws -> Set<String> {
        if let ids, ids.isEmpty { return [] }
        let context = makeContext()
        let requested = Array(ids ?? [])
        let all = ids == nil
        var descriptor = FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate { $0.isDeleted && (all || requested.contains($0.gid)) })
        descriptor.propertiesToFetch = [\.gid]
        return Set(try context.fetch(descriptor).map(\.gid))
    }

    func save(_ tasks: [DownloadTask]) throws {
        // Chunking also bounds SwiftData's registered model/payload lifetime during imports.
        for start in stride(from: 0, to: tasks.count, by: DownloadHistoryPage.size) {
            let context = makeContext()
            let batch = Array(tasks[start..<min(tasks.count, start + DownloadHistoryPage.size)])
            let ids = batch.map(\.id)
            let records = Dictionary(try context.fetch(FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate { ids.contains($0.gid) })).map { ($0.gid, $0) }, uniquingKeysWith: { first, _ in first })
            for task in batch where records[task.id]?.isDeleted != true {
                let snapshot = DownloadPrivacy.historySnapshot(task)
                let data = try encoder.encode(snapshot)
                let record: PersistentDownloadRecord
                if let existing = records[task.id] { record = existing }
                else { record = PersistentDownloadRecord(gid: task.id); context.insert(record) }
                if record.snapshot != data { record.snapshot = data; record.index(snapshot) }
            }
            if context.hasChanges { try context.save() }
        }
    }

    func hide(_ ids: Set<String>) throws {
        let context = makeContext()
        let requested = Array(ids)
        var descriptor = FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate { requested.contains($0.gid) })
        descriptor.propertiesToFetch = [\.gid]
        let records = Dictionary(try context.fetch(descriptor).map { ($0.gid, $0) }, uniquingKeysWith: { first, _ in first })
        for id in ids {
            let record = records[id] ?? PersistentDownloadRecord(gid: id)
            if records[id] == nil { context.insert(record) }
            record.isDeleted = true
            record.snapshot = nil
            record.searchText = ""
            record.statusOrder = 0
            record.addedAt = Date(timeIntervalSince1970: 0)
            record.isTorrent = false
            record.protocolName = ""
            record.completionObserved = false
            record.isFinishedRecord = false
            record.indexVersion = 1
        }
        try context.save()
    }

    func hideFinishedRecords() throws {
        // Do not materialize every GID or payload when clearing a large archive.
        while true {
            let ids = try nextFinishedIDs()
            guard !ids.isEmpty else { return }
            try hide(ids)
        }
    }

    private func nextFinishedIDs() throws -> Set<String> {
        let context = makeContext()
        var descriptor = FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate { !$0.isDeleted && $0.indexVersion == 1 && $0.isFinishedRecord })
        descriptor.propertiesToFetch = [\.gid]
        descriptor.fetchLimit = DownloadHistoryPage.size
        return Set(try context.fetch(descriptor).map(\.gid))
    }

    func unobservedCompletionIDs(in ids: Set<String>) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let context = makeContext()
        let requested = Array(ids)
        var descriptor = FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate {
            requested.contains($0.gid) && !$0.isDeleted && !$0.completionObserved
        })
        descriptor.propertiesToFetch = [\.gid]
        return Set(try context.fetch(descriptor).map(\.gid))
    }

    func hasObservedCompletion(_ id: String) throws -> Bool {
        let context = makeContext()
        return try context.fetchCount(FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate {
            $0.gid == id && !$0.isDeleted && $0.completionObserved
        })) == 1
    }

    func statusCounts(excluding ids: Set<String>) throws -> [DownloadStatus: Int] {
        let context = makeContext()
        let excluded = Array(ids)
        return try Dictionary(uniqueKeysWithValues: DownloadStatus.allCases.map { status in
            let order = status.sortOrder
            return (status, try context.fetchCount(FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate {
                !$0.isDeleted && $0.indexVersion == 1 && !excluded.contains($0.gid) && $0.statusOrder == order
            })))
        })
    }

    func markCompletionsObserved(_ ids: Set<String>) throws {
        let context = makeContext()
        let requested = Array(ids)
        var descriptor = FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate { requested.contains($0.gid) && !$0.isDeleted })
        descriptor.propertiesToFetch = [\.gid, \.completionObserved]
        for record in try context.fetch(descriptor) {
            record.completionObserved = true
        }
        if context.hasChanges { try context.save() }
    }

    static func submittedTasks(_ gids: [String], draft: AddDownloadDraft, date: Date = Date()) -> [DownloadTask] {
        let sources = (try? draft.normalizedResources()) ?? []
        return gids.enumerated().map { index, gid in
            let source = sources.indices.contains(index) ? sources[index] : sources.first
            let name = source.flatMap { URL(string: $0)?.lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 } ?? gid
            return DownloadTask(id: gid, name: draft.outputName.isEmpty ? name : draft.outputName,
                protocolKind: source.flatMap(AddDownloadDraft.detectProtocol) ?? .http,
                status: .waiting, totalLength: 0, completedLength: 0, downloadSpeed: 0, uploadSpeed: 0, connections: 0,
                destination: draft.savePath, addedAt: date, errorMessage: nil, files: [], peers: [], trackers: [], recentLogs: [], infoHash: nil,
                sourceURL: source, addedAtIsFirstSeen: false, torrentDirectory: draft.torrentDirectory)
        }
    }

    static func merge(_ incoming: [DownloadTask], existing: [DownloadTask], hidden: Set<String>) -> [DownloadTask] {
        let previousByID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = Dictionary(existing.filter { !hidden.contains($0.id) }.map { ($0.id, $0.disconnectedSnapshot) },
                                uniquingKeysWith: { first, _ in first })
        for var task in incoming where !hidden.contains(task.id) {
            if let old = result[task.id] {
                task = EngineDownloadFilePolicy.preservingOwnedPaths(task, previous: old)
                if task.infoHash != nil, task.infoHash == old.publicTrackerOwnership?.infoHash {
                    task.publicTrackerOwnership = old.publicTrackerOwnership
                }
                task.scheduledStart = old.scheduledStart
                task.ownedTorrentCopy = old.ownedTorrentCopy
                task.torrentDirectory = old.torrentDirectory
                task.torrentFileIssue = old.torrentFileIssue
                task.addedAt = old.addedAt
                task.addedAtIsFirstSeen = old.addedAtIsFirstSeen
                if task.sourceURL == nil { task.sourceURL = old.sourceURL }
                if task.peers.isEmpty { task.peers = old.peers }
                // The lightweight status poll only lists configured trackers. Detailed RPC
                // observations are refreshed explicitly from the Network inspector.
                if !old.trackers.isEmpty && task.trackers.allSatisfy({ $0.status == "Configured" }) {
                    let urls = Set(task.trackers.map { DownloadPrivacy.redact($0.url) })
                    task.trackers = old.trackers.filter { urls.contains($0.url) }
                }
                // File UUIDs are presentation identity, not engine state. Preserve them across polls.
                struct FileKey: Hashable { let index: Int; let path: String }
                let fileIDs = Dictionary(old.files.map { (FileKey(index: $0.index, path: $0.path), $0.id) },
                                         uniquingKeysWith: { first, _ in first })
                for index in task.files.indices {
                    let file = task.files[index]
                    if let id = fileIDs[FileKey(index: file.index, path: file.path)] {
                        task.files[index].id = id
                    }
                }
            }
            task.activity = DownloadActivity.observing(task, previous: previousByID[task.id])
            task.isAvailableInEngine = true
            result[task.id] = task
        }
        return result.values.sorted(by: ordered)
    }

    static func ordered(_ lhs: DownloadTask, _ rhs: DownloadTask) -> Bool {
        if lhs.status != rhs.status { return lhs.status.sortOrder < rhs.status.sortOrder }
        if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
        return lhs.id < rhs.id
    }
}
