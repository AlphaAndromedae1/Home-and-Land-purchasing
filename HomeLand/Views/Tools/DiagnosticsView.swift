import SwiftUI
import UIKit

enum LogFilter: String, CaseIterable, Identifiable {
    case all, problems, errors

    var id: String { rawValue }

    var name: String {
        switch self {
        case .all: return "All"
        case .problems: return "Warnings & errors"
        case .errors: return "Errors"
        }
    }

    func includes(_ level: DiagnosticLevel) -> Bool {
        switch self {
        case .all: return true
        case .problems: return level != .info
        case .errors: return level == .error
        }
    }
}

/// Tools → Diagnostics: the problem log, a source link check and storage with clean-up.
struct DiagnosticsView: View {
    @ObservedObject private var log = DiagnosticsLog.shared
    @StateObject private var linkCheck = LinkCheckModel()
    @Environment(\.openURL) private var openURL

    @State private var filter: LogFilter = .all
    @State private var storage: [CacheMaintenance.StorageItem] = []
    @State private var lastCleanup: CacheMaintenance.Report?
    @State private var isCleaning = false
    @State private var exportFile: IdentifiedURL?
    @State private var confirmingClear = false

    private var visibleEntries: [DiagnosticEntry] {
        log.entries.filter { filter.includes($0.level) }
    }

    private var recentErrors: Int {
        log.errorCount(since: Date().addingTimeInterval(-7 * 24 * 3_600))
    }

    var body: some View {
        List {
            summarySection
            linkSection
            logSection
            storageSection
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .onAppear { refreshStorage() }
        .sheet(item: $exportFile) { file in
            ActivityView(items: [file.url])
        }
        .confirmationDialog("Clear the diagnostics log?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear log", role: .destructive) {
                log.clear()
            }
        }
    }

    // MARK: Sections

    private var summarySection: some View {
        Section {
            InfoRow(label: "Errors in the last 7 days", value: "\(recentErrors)")
            InfoRow(label: "Entries kept", value: "\(log.entries.count)")
        } footer: {
            Text("The app records problems here: links that won't open, pages that fail to load, Gazette reads that fail, and save or reminder problems. Share the log when you report a problem.")
        }
    }

    private var linkSection: some View {
        Section {
            Button {
                Task { await linkCheck.run(Sources.all) }
            } label: {
                Label(linkCheckTitle, systemImage: "link.badge.plus")
            }
            .disabled(linkCheck.isRunning)

            if linkCheck.finishedAt != nil, linkCheck.problems.isEmpty {
                Label("All \(linkCheck.results.count) links responded.", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            }
            ForEach(linkCheck.problems) { check in
                Button {
                    openURL(check.source.url)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(check.source.name)
                            .foregroundStyle(.primary)
                        Text(check.status.label)
                            .font(.footnote)
                            .foregroundStyle(check.status.level == .error ? Color.red : Color.orange)
                    }
                }
            }
        } header: {
            Text("Source links")
        } footer: {
            Text("Checks each link on the Find tab's sources list. Some sites block automated checks even when they work in the browser, so treat those as a hint rather than a verdict.")
        }
    }

    private var linkCheckTitle: String {
        if linkCheck.isRunning {
            return "Checking \(linkCheck.checked) of \(linkCheck.total)…"
        }
        return "Check source links"
    }

    private var logSection: some View {
        Section {
            Picker("Show", selection: $filter) {
                ForEach(LogFilter.allCases) { option in
                    Text(option.name).tag(option)
                }
            }
            .pickerStyle(.segmented)

            if visibleEntries.isEmpty {
                Text(log.entries.isEmpty ? "Nothing has gone wrong yet." : "Nothing matches this filter.")
                    .foregroundStyle(.secondary)
            }
            ForEach(visibleEntries) { entry in
                DiagnosticRow(entry: entry)
            }
        } header: {
            Text("Log")
        }
    }

    private var storageSection: some View {
        Section {
            ForEach(storage) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(item.name)
                        Spacer()
                        Text(CacheMaintenance.formatted(item.bytes))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(item.policy)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let cleanup = lastCleanup {
                InfoRow(label: "Last clean-up", value: cleanup.date.formatted(date: .abbreviated, time: .shortened))
                InfoRow(label: "Freed then", value: CacheMaintenance.formatted(cleanup.bytesFreed))
            }
            Button {
                Task { await cleanUpNow() }
            } label: {
                Label(isCleaning ? "Cleaning up…" : "Clean up now", systemImage: "trash")
            }
            .disabled(isCleaning)
        } header: {
            Text("Storage")
        } footer: {
            Text("Clean-up runs by itself about once a day. Your watchlist, photos and documents are never removed.")
        }
    }

    // MARK: Toolbar and actions

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                shareLog()
            } label: {
                Label("Share log", systemImage: "square.and.arrow.up")
            }
            .disabled(log.entries.isEmpty)

            Button(role: .destructive) {
                confirmingClear = true
            } label: {
                Label("Clear log", systemImage: "trash")
            }
            .disabled(log.entries.isEmpty)
        }
    }

    private func shareLog() {
        let name = "diagnostics-\(Int(Date().timeIntervalSince1970)).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try DiagnosticsStore.exportText(log.entries).write(to: url, atomically: true, encoding: .utf8)
            exportFile = IdentifiedURL(url: url)
        } catch {
            Diagnostics.log(.error, .system, "Couldn't create the log file", detail: error.localizedDescription)
        }
    }

    private func cleanUpNow() async {
        isCleaning = true
        await CacheMaintenance.run()
        isCleaning = false
        refreshStorage()
    }

    private func refreshStorage() {
        storage = CacheMaintenance.storageItems()
        lastCleanup = CacheMaintenance.lastReport()
    }
}

struct DiagnosticRow: View {
    let entry: DiagnosticEntry
    @Environment(\.openURL) private var openURL

    private var color: Color {
        switch entry.level {
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: entry.level.symbol)
                    .foregroundStyle(color)
                Text(entry.message)
                    .font(.subheadline.weight(.semibold))
            }
            HStack(spacing: 6) {
                Text(entry.category.name)
                Text("·")
                Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                if entry.count > 1 {
                    Text("×\(entry.count)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let link = entry.url, let url = URL(string: link) {
                Button {
                    openURL(url)
                } label: {
                    Text(link)
                        .font(.caption)
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)
            }
            if let detail = entry.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                UIPasteboard.general.string = DiagnosticsStore.exportText([entry])
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
    }
}
