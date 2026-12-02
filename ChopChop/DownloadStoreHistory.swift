import Foundation

extension DownloadStore {
    /// Paging applies to saved records only. All tasks still owned by the current
    /// engine remain available for global pause/resume, scheduling and polling.
    func reloadHistoryPage(index: Int? = nil) {
        guard let historyStore else { return }
        historyQueryRevision += 1
        let workingIDs = engineTaskIDs.union(tasks.filter(\.isAvailableInEngine).map(\.id)).subtracting(hiddenTaskIDs)
        do {
            let page = try historyStore.loadPage(destination: selectedDestination, query: searchQuery,
                index: index ?? historyPage.index, excluding: workingIDs)
            let counts = try historyStore.counts(excluding: workingIDs)
            let working = tasks.filter { workingIDs.contains($0.id) }
            // Do not retain a second copy of the page in observable state.
            historyPage = DownloadHistoryPage(tasks: [], index: page.index, totalCount: page.totalCount)
            archiveCounts = counts
            historyExcludedIDs = workingIDs
            tasks = (working + page.tasks).sorted(by: DownloadHistoryStore.ordered)
            historyIssue = nil
        } catch {
            historyIssue = String(localized: "Could not load download history: \(DownloadPrivacy.redact(error.localizedDescription))")
        }
    }

    func tasksForIDs(_ ids: [String]) -> [DownloadTask] {
        let requested = Set(ids)
        var found = Dictionary(tasks.filter { requested.contains($0.id) }.map { ($0.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        do {
            for task in try historyStore?.load(ids: requested.subtracting(found.keys)) ?? [] { found[task.id] = task }
        } catch {
            historyIssue = String(localized: "Could not load download history: \(DownloadPrivacy.redact(error.localizedDescription))")
        }
        return ids.compactMap { found[$0] }
    }

    func revealTaskIDs(_ ids: [String]) {
        searchQuery = ""
        selectedDestination = .all
        let found = tasksForIDs(ids)
        if let target = found.first, !tasks.contains(where: { $0.id == target.id }), let historyStore {
            do { reloadHistoryPage(index: try historyStore.pageIndex(containing: target, excluding: historyExcludedIDs)) }
            catch { historyIssue = String(localized: "Could not load download history: \(DownloadPrivacy.redact(error.localizedDescription))") }
        }
        selectedTaskIDs = Set(found.map(\.id)).intersection(tasks.map(\.id))
    }

    func changeHistoryPage(by offset: Int) {
        guard offset != 0 else { return }
        reloadHistoryPage(index: historyPage.index + offset)
        selectedTaskIDs.formIntersection(visibleTasks.map(\.id))
    }
}
