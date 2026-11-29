import Foundation

/// What one check of a source link found.
enum LinkStatus: Equatable {
    case ok(Int)
    /// The site answered but refuses automated checks. The page may still work in the browser.
    case blocked(Int)
    /// The page is missing or was removed.
    case broken(Int)
    case serverError(Int)
    /// No answer at all: no connection, a bad certificate or an unknown host.
    case failed(String)

    var isProblem: Bool {
        if case .ok = self { return false }
        return true
    }

    var label: String {
        switch self {
        case let .ok(code): return "Working (HTTP \(code))"
        case let .blocked(code): return "Blocks automated checks (HTTP \(code)). It may still work in the browser."
        case let .broken(code): return "Page not found or removed (HTTP \(code))"
        case let .serverError(code): return "Server error (HTTP \(code))"
        case let .failed(reason): return "No response: \(reason)"
        }
    }

    var level: DiagnosticLevel {
        switch self {
        case .ok: return .info
        case .blocked, .serverError: return .warning
        case .broken, .failed: return .error
        }
    }
}

struct SourceCheck: Identifiable, Equatable {
    let source: Source
    let status: LinkStatus

    var id: String { source.id }
}

enum LinkChecker {
    static let timeout: TimeInterval = 15
    /// Links are checked one at a time, with a pause between them, so the checks don't look like a burst.
    static let pauseBetweenLinks: UInt64 = 1_000_000_000
    /// How long to wait before retrying a link that answered "too many requests".
    static let retryDelay: UInt64 = 5_000_000_000
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func classify(statusCode: Int?, errorDescription: String?) -> LinkStatus {
        if let errorDescription = errorDescription {
            return .failed(errorDescription)
        }
        guard let code = statusCode else { return .failed("no response") }
        switch code {
        case 200..<400: return .ok(code)
        case 401, 403, 429: return .blocked(code)
        case 500...599: return .serverError(code)
        default: return .broken(code)
        }
    }

    /// Source links worth checking. Skips the searches the app builds on Google, which change every time.
    static func linksToCheck(_ sources: [Source]) -> [Source] {
        sources.filter { source in
            guard let host = source.url.host?.lowercased() else { return false }
            return !host.contains("google.")
        }
    }

    /// Whether a status is worth one more try after a pause.
    static func shouldRetry(_ status: LinkStatus) -> Bool {
        if case .blocked(429) = status { return true }
        return false
    }

    static func check(_ url: URL, session: URLSession = .shared) async -> LinkStatus {
        let first = await attempt(url, session: session)
        guard shouldRetry(first) else { return first }
        try? await Task.sleep(nanoseconds: retryDelay)
        return await attempt(url, session: session)
    }

    private static func attempt(_ url: URL, session: URLSession) async -> LinkStatus {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        do {
            let (_, response) = try await session.data(for: request)
            return classify(statusCode: (response as? HTTPURLResponse)?.statusCode, errorDescription: nil)
        } catch {
            return classify(statusCode: nil, errorDescription: error.localizedDescription)
        }
    }
}

/// Runs the source link check a few links at a time and reports progress.
@MainActor
final class LinkCheckModel: ObservableObject {
    @Published private(set) var results: [SourceCheck] = []
    @Published private(set) var isRunning = false
    @Published private(set) var checked = 0
    @Published private(set) var total = 0
    @Published private(set) var finishedAt: Date?

    var problems: [SourceCheck] {
        results.filter { $0.status.isProblem }
    }

    func run(_ sources: [Source]) async {
        guard !isRunning else { return }
        let list = LinkChecker.linksToCheck(sources)
        isRunning = true
        total = list.count
        checked = 0
        results = []

        var collected: [SourceCheck] = []
        for source in list {
            let status = await LinkChecker.check(source.url)
            collected.append(SourceCheck(source: source, status: status))
            checked = collected.count
            try? await Task.sleep(nanoseconds: LinkChecker.pauseBetweenLinks)
        }

        results = collected.sorted { lhs, rhs in
            if lhs.status.isProblem != rhs.status.isProblem {
                return lhs.status.isProblem
            }
            return lhs.source.name < rhs.source.name
        }
        for item in results where item.status.isProblem {
            Diagnostics.log(item.status.level, .links, "\(item.source.name): \(item.status.label)", url: item.source.url)
        }
        isRunning = false
        finishedAt = Date()
    }
}
