import Foundation
import WebKit

/// Keeps the app's disposable data from growing without limit.
///
/// Cleaned: the Gazette notices cache, temporary files (backup and diagnostic
/// exports, and the copies made when a document is attached), the browser and
/// image cache, old search counters and old diagnostics.
///
/// Never touched: the watchlist, photos and documents, sign-ins and cookies.
enum CacheMaintenance {
    static let gazetteCacheName = "gazette-tax-sales.json"
    static let runInterval: TimeInterval = 24 * 3_600
    /// While the caches are under the size cap, their size is checked at most this often.
    static let sizeCheckInterval: TimeInterval = 3_600
    static let sizeCap = 200 * 1_024 * 1_024
    static let gazetteMaxAge: TimeInterval = 7 * 24 * 3_600
    static let temporaryMaxAge: TimeInterval = 24 * 3_600
    static let usagePrefix = "listingSearch.usage."
    static let usageMonthsKept = 13

    static let lastRunKey = "maintenance.lastRun"
    static let lastFilesKey = "maintenance.lastFiles"
    static let lastBytesKey = "maintenance.lastBytes"

    struct Report: Equatable {
        var date: Date
        var filesRemoved: Int
        var bytesFreed: Int
    }

    struct StorageItem: Identifiable, Equatable {
        let id: String
        let name: String
        let bytes: Int
        let policy: String
    }

    // MARK: Locations

    static var documentsFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var cachesFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    static var temporaryFolder: URL {
        FileManager.default.temporaryDirectory
    }

    static var attachmentsFolder: URL {
        documentsFolder.appendingPathComponent("Attachments", isDirectory: true)
    }

    static var watchlistFileURL: URL {
        documentsFolder.appendingPathComponent("watchlist.json")
    }

    static var gazetteCacheURL: URL {
        cachesFolder.appendingPathComponent(gazetteCacheName)
    }

    // MARK: Decisions (pure, tested)

    /// Whether a clean-up is due: once a day, or sooner when the caches are over the size cap.
    static func shouldRun(now: Date, lastRun: Date?, cacheBytes: () -> Int) -> Bool {
        guard let lastRun = lastRun else { return true }
        let elapsed = now.timeIntervalSince(lastRun)
        if elapsed < sizeCheckInterval { return false }
        if elapsed >= runInterval { return true }
        return cacheBytes() > sizeCap
    }

    /// Search counters for months older than `usageMonthsKept`.
    static func usageKeysToRemove(_ keys: [String], now: Date) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM"
        let calendar = Calendar(identifier: .gregorian)
        guard let cutoff = calendar.date(byAdding: .month, value: -usageMonthsKept, to: now) else { return [] }
        return keys.filter { key in
            guard key.hasPrefix(usagePrefix),
                  let month = formatter.date(from: String(key.dropFirst(usagePrefix.count)))
            else { return false }
            return month < cutoff
        }
    }

    // MARK: Clean-up

    /// Deletes files in `folder`, including subfolders, that were last changed before `cutoff`.
    @discardableResult
    static func removeFiles(in folder: URL, olderThan cutoff: Date) -> (count: Int, bytes: Int) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else {
            return (0, 0)
        }
        // Collect first, then delete, so the enumeration isn't changed while it runs.
        var old: [URL] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff
            else { continue }
            old.append(url)
        }
        var count = 0
        var bytes = 0
        for url in old {
            let size = fileSize(url)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                count += 1
                bytes += size
            }
        }
        return (count, bytes)
    }

    /// Deletes one file if it was last changed before `cutoff`. Returns the bytes freed, or nil if nothing was removed.
    static func removeFileIfOld(_ url: URL, olderThan cutoff: Date) -> Int? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate,
              modified < cutoff
        else { return nil }
        let size = values.fileSize ?? 0
        guard (try? FileManager.default.removeItem(at: url)) != nil else { return nil }
        return size
    }

    /// Clears WebKit's disk, memory and fetch caches and the app's URL cache.
    /// Cookies, local storage and sign-ins are other data types, so they stay.
    @MainActor
    static func clearBrowserCaches() async {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
        URLCache.shared.removeAllCachedResponses()
    }

    /// Cleans everything listed above and records what it freed.
    @discardableResult
    static func run(now: Date = Date(), defaults: UserDefaults = .standard) async -> Report {
        var files = 0
        var bytes = 0

        if let freed = removeFileIfOld(gazetteCacheURL, olderThan: now.addingTimeInterval(-gazetteMaxAge)) {
            files += 1
            bytes += freed
        }

        let temporary = removeFiles(in: temporaryFolder, olderThan: now.addingTimeInterval(-temporaryMaxAge))
        files += temporary.count
        bytes += temporary.bytes

        let browserBefore = URLCache.shared.currentDiskUsage
        await clearBrowserCaches()
        bytes += max(0, browserBefore - URLCache.shared.currentDiskUsage)

        let usageKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(usagePrefix) }
        for key in usageKeysToRemove(Array(usageKeys), now: now) {
            defaults.removeObject(forKey: key)
        }

        _ = await MainActor.run { DiagnosticsLog.shared.prune(now: now) }

        defaults.set(now, forKey: lastRunKey)
        defaults.set(files, forKey: lastFilesKey)
        defaults.set(bytes, forKey: lastBytesKey)
        if files > 0 || bytes > 0 {
            Diagnostics.log(.info, .cache, "Cleaned up \(files) files and freed \(formatted(bytes))")
        }
        return Report(date: now, filesRemoved: files, bytesFreed: bytes)
    }

    /// Runs the clean-up if it's due. Called when the app starts and whenever it becomes active.
    @discardableResult
    static func runIfDue(now: Date = Date(), defaults: UserDefaults = .standard) async -> Report? {
        let lastRun = defaults.object(forKey: lastRunKey) as? Date
        guard shouldRun(now: now, lastRun: lastRun, cacheBytes: { currentCacheBytes() }) else { return nil }
        return await run(now: now, defaults: defaults)
    }

    static func lastReport(defaults: UserDefaults = .standard) -> Report? {
        guard let date = defaults.object(forKey: lastRunKey) as? Date else { return nil }
        return Report(
            date: date,
            filesRemoved: defaults.integer(forKey: lastFilesKey),
            bytesFreed: defaults.integer(forKey: lastBytesKey)
        )
    }

    /// What the app keeps on the phone, for the Storage section.
    static func storageItems() -> [StorageItem] {
        [
            StorageItem(id: "gazette", name: "Gazette notices", bytes: fileSize(gazetteCacheURL), policy: "Cleaned after 7 days"),
            StorageItem(id: "temporary", name: "Exports and document copies", bytes: folderSize(temporaryFolder), policy: "Cleaned after a day"),
            StorageItem(id: "browser", name: "Browser and image cache", bytes: URLCache.shared.currentDiskUsage, policy: "Cleared daily. Sign-ins are kept."),
            StorageItem(id: "diagnostics", name: "Diagnostics log", bytes: fileSize(DiagnosticsFile.url), policy: "Kept 30 days, up to 500 entries"),
            StorageItem(id: "photos", name: "Photos and documents", bytes: folderSize(attachmentsFolder), policy: "Never removed automatically"),
            StorageItem(id: "watchlist", name: "Watchlist", bytes: fileSize(watchlistFileURL), policy: "Never removed automatically"),
        ]
    }

    // MARK: Sizes

    static func currentCacheBytes() -> Int {
        folderSize(cachesFolder) + folderSize(temporaryFolder)
    }

    static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    static func folderSize(_ folder: URL) -> Int {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return 0
        }
        var total = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true
            else { continue }
            total += values.fileSize ?? 0
        }
        return total
    }

    static func formatted(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
