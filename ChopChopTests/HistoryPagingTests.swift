import Foundation
import XCTest
import SwiftData
@testable import ChopChop

@MainActor
final class HistoryPagingTests: XCTestCase {
    private func task(_ index: Int, status: String = "complete") throws -> DownloadTask {
        var task = try JSONDecoder().decode(Aria2TaskDTO.self, from: Data("""
        {"gid":"gid-\(index)","status":"\(status)","totalLength":"100","completedLength":"100","dir":"/downloads"}
        """.utf8)).toTask()
        task.name = "Archive \(index)"
        task.addedAt = Date(timeIntervalSince1970: Double(index / 2))
        return task
    }

    func testPagingQueriesEntireArchiveAndUsesStableTies() throws {
        let settings = try PersistentSettingsStore(inMemory: true)
        let history = try settings.makeHistoryStore()
        let tasks = try (0..<241).map { try task($0) }
        try history.save(tasks)
        let pages = try (0..<3).map { try history.loadPage(index: $0) }
        XCTAssertEqual(pages.map { $0.tasks.count }, [100, 100, 41])
        XCTAssertTrue(pages[0].hasNext)
        XCTAssertFalse(pages[2].hasNext)
        let ids = pages.flatMap { $0.tasks.map(\.id) }
        XCTAssertEqual(ids.count, Set(ids).count)
        XCTAssertEqual(Set(ids), Set(tasks.map(\.id)))
        XCTAssertEqual(try history.loadPage(index: 1).tasks.map(\.id), pages[1].tasks.map(\.id))
        let search = try history.loadPage(query: "ARCHIVE 0")
        XCTAssertEqual(search.totalCount, 1)
        XCTAssertEqual(search.tasks.first?.id, "gid-0")
        XCTAssertEqual(try history.counts(excluding: ["gid-0"])[.completed], 240)
        XCTAssertEqual(try history.load(ids: ["gid-0"]).first?.addedAt, tasks[0].addedAt)
        // Clearing finished records covers every page, without retaining their payloads.
        try history.hideFinishedRecords()
        XCTAssertEqual(try history.deletedIDs(matching: Set(ids)).count, 241)
        let empty = try history.loadPage(index: 2)
        XCTAssertEqual(empty.index, 0)
        XCTAssertEqual(empty.totalCount, 0)
        XCTAssertEqual(try history.deletedIDs(matching: ["gid-0", "absent"]), ["gid-0"])
        try history.save([tasks[0]])
        XCTAssertTrue(try history.loadPage().tasks.isEmpty)
    }

    func testPageAndCountsDoNotDecodeAnUnrelatedPayload() throws {
        let schema = Schema([PersistentDownloadRecord.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let history = try DownloadHistoryStore(context: context)
        try history.save(try (1...100).map { try task($0) })
        let invalid = PersistentDownloadRecord(gid: "invalid", snapshot: Data("not JSON".utf8))
        invalid.index(try task(0))
        context.insert(invalid)
        try context.save()
        XCTAssertEqual(try history.loadPage().tasks.count, 100)
        XCTAssertEqual(try history.counts(excluding: [])[.all], 101)
        XCTAssertEqual(try history.loadPage(query: "Archive 99").tasks.first?.id, "gid-99")
        let repaired = try history.loadPage(index: 1)
        XCTAssertEqual(repaired.index, 0)
        XCTAssertEqual(repaired.totalCount, 100)
        XCTAssertEqual(repaired.tasks.count, 100)
    }

    func testLegacyCorruptionPreservesOriginalBytesAndHealthyArchive() throws {
        let schema = Schema([PersistentDownloadRecord.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let good = try task(17)
        let bytes = Data([0xff])
        context.insert(PersistentDownloadRecord(gid: good.id, snapshot: try JSONEncoder().encode(good)))
        context.insert(PersistentDownloadRecord(gid: "bad", snapshot: bytes))
        try context.save()
        let history = try DownloadHistoryStore(context: context)
        XCTAssertEqual(try history.loadPage().tasks.map(\.id), [good.id])
        let audit = ModelContext(container)
        let record = try XCTUnwrap(audit.fetch(FetchDescriptor<PersistentDownloadRecord>(predicate: #Predicate { $0.gid == "bad" })).first)
        XCTAssertEqual(record.snapshot, bytes)
        XCTAssertEqual(record.indexVersion, -1)
        var recovered = good
        recovered.id = "bad"
        try history.save([recovered])
        XCTAssertEqual(try history.loadPage().totalCount, 2)
    }

    func testReceiptReadsAndRevealsTaskBeyondCurrentHistoryPage() throws {
        let settings = try PersistentSettingsStore(inMemory: true)
        try settings.makeHistoryStore().save(try (0..<201).map { try task($0) })
        let store = DownloadStore(settingsStore: settings)
        defer { store.shutdown() }
        store.searchQuery = "unrelated"
        let id = "gid-0"
        XCTAssertEqual(store.browserCapture.onReadTasks?([id]).first?["id"] as? String, id)
        store.browserCapture.onRevealTasks?([id])
        XCTAssertGreaterThan(store.historyPage.index, 0)
        XCTAssertEqual(store.selectedTaskIDs, [id])
        XCTAssertTrue(store.visibleTasks.contains { $0.id == id })
    }

    func testStoreReplacesArchivePageAndRetainsEngineWorkingSet() throws {
        let settings = try PersistentSettingsStore(inMemory: true)
        try settings.makeHistoryStore().save(try (0..<257).map { try task($0) })
        let store = DownloadStore(settingsStore: settings)
        defer { store.shutdown() }
        XCTAssertEqual(store.tasks.count, 100)
        XCTAssertEqual(store.count(for: .all), 257)
        var live = try task(999, status: "active")
        live.completedLength = 20
        store.tasks.append(live)
        store.engineTaskIDs = [live.id]
        XCTAssertTrue(store.persistTaskHistory())
        let first = Set(store.tasks.filter { $0.id != live.id }.map(\.id))
        store.selectedTaskIDs = [try XCTUnwrap(first.first)]
        store.changeHistoryPage(by: 1)
        XCTAssertEqual(store.tasks.count, 101)
        XCTAssertEqual(store.count(for: .all), 258)
        XCTAssertEqual(store.count(for: .active), 1)
        XCTAssertTrue(store.selectedTaskIDs.isEmpty)
        XCTAssertTrue(first.isDisjoint(with: store.tasks.filter { $0.id != live.id }.map(\.id)))
        store.searchQuery = "Archive 0"
        XCTAssertEqual(store.historyPage.index, 0)
        XCTAssertEqual(store.visibleTasks.map(\.id), ["gid-0"])
        XCTAssertTrue(store.tasks.contains { $0.id == live.id && $0.isAvailableInEngine })
        XCTAssertEqual(store.count(for: .completed), 257)
    }
}
