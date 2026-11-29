import Foundation

enum DiagnosticLevel: String, Codable, CaseIterable, Identifiable {
    case info
    case warning
    case error

    var id: String { rawValue }

    var name: String {
        switch self {
        case .info: return "Info"
        case .warning: return "Warning"
        case .error: return "Error"
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle"
        case .error: return "xmark.octagon"
        }
    }
}

enum DiagnosticCategory: String, Codable, CaseIterable, Identifiable {
    case links, browser, gazette, save, store, reminders, calendar, attachments, cache, system

    var id: String { rawValue }

    var name: String {
        switch self {
        case .links: return "Links"
        case .browser: return "Browser"
        case .gazette: return "Gazette"
        case .save: return "Save"
        case .store: return "Watchlist"
        case .reminders: return "Reminders"
        case .calendar: return "Calendar"
        case .attachments: return "Photos & files"
        case .cache: return "Clean-up"
        case .system: return "App"
        }
    }
}

struct DiagnosticEntry: Identifiable, Codable, Hashable {
    var id: UUID
    var date: Date
    var level: DiagnosticLevel
    var category: DiagnosticCategory
    var message: String
    var url: String?
    var detail: String?
    /// How many times this happened in a short burst (see `DiagnosticsStore.mergeWindow`).
    var count: Int

    init(
        id: UUID = UUID(),
        date: Date = Date(),
        level: DiagnosticLevel,
        category: DiagnosticCategory,
        message: String,
        url: String? = nil,
        detail: String? = nil,
        count: Int = 1
    ) {
        self.id = id
        self.date = date
        self.level = level
        self.category = category
        self.message = message
        self.url = url
        self.detail = detail
        self.count = count
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, level, category, message, url, detail, count
    }

    /// Decodes leniently so older or hand-edited logs still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        date = (try? c.decodeIfPresent(Date.self, forKey: .date)) ?? Date()
        level = (try? c.decodeIfPresent(DiagnosticLevel.self, forKey: .level)) ?? .info
        category = (try? c.decodeIfPresent(DiagnosticCategory.self, forKey: .category)) ?? .system
        message = (try? c.decodeIfPresent(String.self, forKey: .message)) ?? ""
        url = try? c.decodeIfPresent(String.self, forKey: .url)
        detail = try? c.decodeIfPresent(String.self, forKey: .detail)
        count = max(1, (try? c.decodeIfPresent(Int.self, forKey: .count)) ?? 1)
    }
}

/// The log's rules, kept free of UI and threading so they can be tested directly.
struct DiagnosticsStore: Codable, Equatable {
    static let maxEntries = 500
    static let maxAge: TimeInterval = 30 * 24 * 3_600
    /// Repeats of the same problem within this window are merged into one entry.
    static let mergeWindow: TimeInterval = 5 * 60
    static let maxDetailLength = 2_000

    /// Newest first.
    private(set) var entries: [DiagnosticEntry] = []

    /// Adds an entry at the top, or counts it on an identical recent entry.
    mutating func add(_ entry: DiagnosticEntry) {
        var incoming = entry
        if let detail = incoming.detail, detail.count > Self.maxDetailLength {
            incoming.detail = String(detail.prefix(Self.maxDetailLength)) + "…"
        }
        if let index = entries.firstIndex(where: { Self.isRepeat($0, of: incoming) }) {
            var merged = entries.remove(at: index)
            merged.count += 1
            merged.date = max(merged.date, incoming.date)
            entries.insert(merged, at: 0)
        } else {
            entries.insert(incoming, at: 0)
        }
        prune(now: incoming.date)
    }

    private static func isRepeat(_ existing: DiagnosticEntry, of incoming: DiagnosticEntry) -> Bool {
        existing.category == incoming.category
            && existing.message == incoming.message
            && existing.url == incoming.url
            && abs(existing.date.timeIntervalSince(incoming.date)) <= mergeWindow
    }

    /// Drops entries older than `maxAge` (measured from `now`) and keeps the newest `maxEntries`.
    @discardableResult
    mutating func prune(now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-Self.maxAge)
        let before = entries.count
        entries = Array(entries.filter { $0.date >= cutoff }.prefix(Self.maxEntries))
        return before - entries.count
    }

    mutating func clear() {
        entries = []
    }

    func errorCount(since date: Date) -> Int {
        entries.filter { $0.level == .error && $0.date >= date }.reduce(0) { $0 + $1.count }
    }

    /// Plain text for sharing or copying.
    static func exportText(_ entries: [DiagnosticEntry], generated: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        var lines = [
            "Home & Land diagnostics",
            "Generated \(formatter.string(from: generated))",
            "Entries: \(entries.count)",
            "",
        ]
        for entry in entries {
            var line = "\(formatter.string(from: entry.date)) [\(entry.level.name)] \(entry.category.name): \(entry.message)"
            if entry.count > 1 {
                line += " (×\(entry.count))"
            }
            lines.append(line)
            if let url = entry.url {
                lines.append("    URL: \(url)")
            }
            if let detail = entry.detail {
                lines.append("    " + detail.replacingOccurrences(of: "\n", with: "\n    "))
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Where the diagnostics log is saved. Application Support isn't cleared by iOS the way Caches can be.
enum DiagnosticsFile {
    static var url: URL {
        let folder = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        return folder.appendingPathComponent("diagnostics.json")
    }
}

/// The log the app shows under Tools → Diagnostics.
@MainActor
final class DiagnosticsLog: ObservableObject {
    static let shared = DiagnosticsLog()

    @Published private(set) var entries: [DiagnosticEntry] = []
    private var store = DiagnosticsStore()
    private let fileURL: URL

    init(fileURL: URL = DiagnosticsFile.url) {
        self.fileURL = fileURL
        load()
    }

    func add(_ entry: DiagnosticEntry) {
        store.add(entry)
        entries = store.entries
        save()
    }

    func clear() {
        store.clear()
        entries = []
        save()
    }

    /// Applies the age and count limits now. Returns how many entries were removed.
    @discardableResult
    func prune(now: Date = Date()) -> Int {
        let removed = store.prune(now: now)
        entries = store.entries
        if removed > 0 {
            save()
        }
        return removed
    }

    func errorCount(since date: Date) -> Int {
        store.errorCount(since: date)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode(DiagnosticsStore.self, from: data)
        else { return }
        store = saved
        entries = saved.entries
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// Records a problem in the diagnostics log. Safe to call from any thread.
enum Diagnostics {
    static func log(
        _ level: DiagnosticLevel,
        _ category: DiagnosticCategory,
        _ message: String,
        url: URL? = nil,
        detail: String? = nil
    ) {
        let entry = DiagnosticEntry(
            level: level,
            category: category,
            message: message,
            url: url?.absoluteString,
            detail: detail
        )
        Task { @MainActor in
            DiagnosticsLog.shared.add(entry)
        }
    }
}
