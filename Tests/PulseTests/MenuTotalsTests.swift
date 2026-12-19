import Foundation
import Testing
@testable import Pulse

private func batch(at date: Date, host: String? = nil) -> RecordBatch {
    let record = RequestRecord(provider: .gpt, model: "gpt-5", timestamp: date,
                               inputTokens: 1_000_000, cachedTokens: 0, outputTokens: 0, host: host)
    return RecordBatch(revision: UUID(), records: [record])
}

@Test func remoteEvictionDuringLocalRefresh() throws {
    let now = Date()
    let remote = batch(at: now, host: "remote")
    let cold = RecordBatch(revision: remote.revision, records: [], isDeferredColdPlaceholder: true)
    let (initial, cache) = try #require(MonitorEngine.menuTotals(
        batches: [batch(at: now), remote], cache: .init(), now: now))
    let local = batch(at: now)
    let (idle, next) = try #require(MonitorEngine.menuTotals(
        batches: [local, cold], cache: cache, now: now))
    #expect(initial.allCost > 0)
    #expect(idle == initial)
    let (removed, _) = try #require(MonitorEngine.menuTotals(
        batches: [local], cache: next, now: now))
    #expect(removed.allCost * 2 == initial.allCost)
    #expect(removed.all == 1_000_000)
}

@Test func dayChangeNeedsRowsBeforePublishing() throws {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: today))
    let oldest = try #require(calendar.date(byAdding: .day, value: -6, to: today))
    let remote = batch(at: oldest, host: "remote")
    let cold = RecordBatch(revision: remote.revision, records: [], isDeferredColdPlaceholder: true)
    let (initial, cache) = try #require(MonitorEngine.menuTotals(
        batches: [remote], cache: .init(), now: today))
    #expect(initial.weekCost > 0)
    #expect(MonitorEngine.menuTotals(batches: [cold], cache: cache, now: tomorrow) == nil)
    let (restored, _) = try #require(MonitorEngine.menuTotals(
        batches: [remote], cache: cache, now: tomorrow))
    #expect(restored.weekCost == 0)
    #expect(restored.monthCost == initial.monthCost)
    #expect(restored.allCost == initial.allCost)
}

@Test func failedCacheIOKeepsTheLastCompleteBatch() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    let cache = LocalColdFileCache(cacheURL: file)
    let now = Date()
    cache.storeEntry("source", stamp: try FileStamp(root.path), latestModel: "gpt-5",
                     totalTokens: 1_000_000, latestTPS: nil, lastStepAt: now,
                     project: .unknown, rows: batch(at: now).records)
    cache.evictRowsForIdle()
    #expect(cache.hasResidentRows)
    try FileManager.default.removeItem(at: file)
    cache.evictRowsForIdle()
    let cold = try #require(cache.coalescedBatch())
    #expect(cold.isDeferredColdPlaceholder)
    let saved = try Data(contentsOf: file)
    try Data().write(to: file)
    #expect(!cache.hydrateRowsIfNeeded())
    #expect(cache.areRowsEvicted)
    try saved.write(to: file)
    #expect(cache.hydrateRowsIfNeeded())
    let restored = try #require(cache.coalescedBatch())
    #expect(restored.revision == cold.revision)
    #expect(restored.records.first?.inputTokens == 1_000_000)
}
