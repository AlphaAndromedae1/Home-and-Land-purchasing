import XCTest
@testable import HomeLand

final class DiagnosticsStoreTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ message: String, at offset: TimeInterval = 0, url: String? = nil) -> DiagnosticEntry {
        DiagnosticEntry(date: start.addingTimeInterval(offset), level: .error, category: .links, message: message, url: url)
    }

    func testRepeatsInABurstAreMerged() {
        var store = DiagnosticsStore()
        store.add(entry("Page didn't load", url: "https://a.ca"))
        store.add(entry("Page didn't load", at: 60, url: "https://a.ca"))
        store.add(entry("Page didn't load", at: 120, url: "https://a.ca"))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.count, 3)
    }

    func testDifferentProblemsStayApart() {
        var store = DiagnosticsStore()
        store.add(entry("Page didn't load", url: "https://a.ca"))
        store.add(entry("Page didn't load", at: 60, url: "https://b.ca"))
        store.add(entry("Page didn't load", at: 3_600, url: "https://a.ca"))
        XCTAssertEqual(store.entries.count, 3)
    }

    func testOldEntriesAreRemoved() {
        var store = DiagnosticsStore()
        store.add(entry("Old", at: 0))
        store.add(entry("Recent", at: DiagnosticsStore.maxAge + 10))
        XCTAssertEqual(store.entries.map(\.message), ["Recent"])
    }

    func testCountIsCapped() {
        var store = DiagnosticsStore()
        for index in 0..<(DiagnosticsStore.maxEntries + 20) {
            store.add(entry("Problem \(index)", at: TimeInterval(index) * 3_600))
        }
        XCTAssertEqual(store.entries.count, DiagnosticsStore.maxEntries)
        XCTAssertEqual(store.entries.first?.message, "Problem \(DiagnosticsStore.maxEntries + 19)")
    }

    func testLongDetailIsTrimmed() {
        var store = DiagnosticsStore()
        store.add(DiagnosticEntry(date: start, level: .info, category: .system, message: "Long", detail: String(repeating: "x", count: 5_000)))
        XCTAssertLessThanOrEqual(store.entries.first?.detail?.count ?? 0, DiagnosticsStore.maxDetailLength + 1)
    }

    func testErrorCountIgnoresOlderAndNonErrorEntries() {
        var store = DiagnosticsStore()
        store.add(entry("Recent error", at: 1_000))
        store.add(DiagnosticEntry(date: start.addingTimeInterval(1_000), level: .warning, category: .gazette, message: "Warning"))
        XCTAssertEqual(store.errorCount(since: start), 1)
        XCTAssertEqual(store.errorCount(since: start.addingTimeInterval(2_000)), 0)
    }

    func testExportIncludesURLAndRepeatCount() {
        var store = DiagnosticsStore()
        store.add(entry("Page didn't load", url: "https://a.ca"))
        store.add(entry("Page didn't load", at: 30, url: "https://a.ca"))
        let text = DiagnosticsStore.exportText(store.entries, generated: start)
        XCTAssertTrue(text.contains("[Error] Links: Page didn't load (×2)"), text)
        XCTAssertTrue(text.contains("URL: https://a.ca"), text)
    }
}

final class CacheMaintenanceTests: XCTestCase {
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    func testSearchCountersOlderThanThirteenMonthsAreDropped() {
        let now = date(2026, 11, 20)
        let keys = [
            "listingSearch.usage.2026-11",
            "listingSearch.usage.2025-11",
            "listingSearch.usage.2025-09",
            "unrelated.key",
        ]
        XCTAssertEqual(CacheMaintenance.usageKeysToRemove(keys, now: now), ["listingSearch.usage.2025-09"])
    }

    func testCleanUpIsDailyUnlessCachesAreOverTheCap() {
        let now = date(2026, 11, 20)
        XCTAssertTrue(CacheMaintenance.shouldRun(now: now, lastRun: nil) { 0 })
        XCTAssertFalse(CacheMaintenance.shouldRun(now: now, lastRun: now.addingTimeInterval(-600)) { 0 })
        XCTAssertTrue(CacheMaintenance.shouldRun(now: now, lastRun: now.addingTimeInterval(-86_401)) { 0 })
        XCTAssertFalse(CacheMaintenance.shouldRun(now: now, lastRun: now.addingTimeInterval(-7_200)) { 1_000 })
        XCTAssertTrue(CacheMaintenance.shouldRun(now: now, lastRun: now.addingTimeInterval(-7_200)) { CacheMaintenance.sizeCap + 1 })
    }

    func testOldTemporaryFilesAreRemovedAndRecentOnesKept() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("maint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let old = folder.appendingPathComponent("sub/old.json")
        let fresh = folder.appendingPathComponent("fresh.json")
        try Data("old".utf8).write(to: old)
        try Data("fresh".utf8).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 86_400)], ofItemAtPath: old.path)

        let result = CacheMaintenance.removeFiles(in: folder, olderThan: Date().addingTimeInterval(-86_400))
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.bytes, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }
}

final class LinkCheckerTests: XCTestCase {
    func testClassifiesResponses() {
        XCTAssertEqual(LinkChecker.classify(statusCode: 200, errorDescription: nil), .ok(200))
        XCTAssertEqual(LinkChecker.classify(statusCode: 403, errorDescription: nil), .blocked(403))
        XCTAssertEqual(LinkChecker.classify(statusCode: 429, errorDescription: nil), .blocked(429))
        XCTAssertEqual(LinkChecker.classify(statusCode: 404, errorDescription: nil), .broken(404))
        XCTAssertEqual(LinkChecker.classify(statusCode: 503, errorDescription: nil), .serverError(503))
        XCTAssertEqual(LinkChecker.classify(statusCode: nil, errorDescription: "Unknown host"), .failed("Unknown host"))
    }

    func testProblemsAreFlaggedAndLevelled() {
        XCTAssertFalse(LinkStatus.ok(200).isProblem)
        XCTAssertTrue(LinkStatus.blocked(403).isProblem)
        XCTAssertEqual(LinkStatus.blocked(403).level, .warning)
        XCTAssertEqual(LinkStatus.broken(404).level, .error)
    }

    func testOnlyRateLimitedLinksAreRetried() {
        XCTAssertTrue(LinkChecker.shouldRetry(.blocked(429)))
        XCTAssertFalse(LinkChecker.shouldRetry(.blocked(403)))
        XCTAssertFalse(LinkChecker.shouldRetry(.ok(200)))
    }

    func testSkipsGoogleSearchPages() {
        let sources = Sources.all
        let checked = LinkChecker.linksToCheck(sources)
        XCTAssertFalse(checked.isEmpty)
        XCTAssertFalse(checked.contains { $0.url.host?.lowercased().contains("google.") == true })
        XCTAssertLessThan(checked.count, sources.count)
    }
}
