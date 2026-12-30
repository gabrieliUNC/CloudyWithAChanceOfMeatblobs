import Foundation

/// Persists synced & baseline-skipped PHAsset localIdentifiers via an append-only newline journal
/// (~45 bytes per photo instead of rewriting multi-MB JSON on every flush), compacted cleanly on launch/reset.
actor SyncedAssetsStore {
    static let shared = SyncedAssetsStore()

    private struct LegacyDiskState: Codable {
        var syncedIDs: [String]
        var baselineSkippedIDs: [String]
    }

    private let journalURL: URL
    private let legacyJSONURL: URL
    private var synced: Set<String> = []
    private var baselineSkipped: Set<String> = []
    private var pendingJournalLines: [String] = []
    private var loaded = false

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        self.journalURL = appSupport.appendingPathComponent("barely_synced_assets.log")
        self.legacyJSONURL = appSupport.appendingPathComponent("barely_synced_assets.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true

        if FileManager.default.fileExists(atPath: journalURL.path) {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: journalURL.path
            )
            if let text = try? String(contentsOf: journalURL, encoding: .utf8) {
                var lineCount = 0
                for rawLine in text.split(separator: "\n") {
                    lineCount += 1
                    guard rawLine.count > 2 else { continue }
                    let prefix = rawLine.prefix(2)
                    let id = String(rawLine.dropFirst(2))
                    if prefix == "S " {
                        synced.insert(id)
                        baselineSkipped.remove(id)
                    } else if prefix == "B " {
                        if !synced.contains(id) {
                            baselineSkipped.insert(id)
                        }
                    } else if prefix == "C " {
                        baselineSkipped.removeAll()
                    }
                }
                // Compact journal if it has accumulated stale lines.
                if lineCount > (synced.count + baselineSkipped.count) + 500 {
                    rewriteCompactJournal()
                }
            }
            return
        }

        // One-time migration from legacy JSON file so zero existing backup history is lost.
        if let data = try? Data(contentsOf: legacyJSONURL),
           let state = try? JSONDecoder().decode(LegacyDiskState.self, from: data) {
            synced = Set(state.syncedIDs)
            baselineSkipped = Set(state.baselineSkippedIDs)
            rewriteCompactJournal()
            try? FileManager.default.removeItem(at: legacyJSONURL)
        }
    }

    private func rewriteCompactJournal() {
        pendingJournalLines.removeAll(keepingCapacity: true)
        var lines: [String] = []
        lines.reserveCapacity(synced.count + baselineSkipped.count)
        for id in synced { lines.append("S \(id)") }
        for id in baselineSkipped { lines.append("B \(id)") }
        let text = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        if let data = text.data(using: .utf8) {
            try? data.write(to: journalURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func appendPendingLines() {
        guard !pendingJournalLines.isEmpty else { return }
        let chunk = pendingJournalLines.joined(separator: "\n") + "\n"
        pendingJournalLines.removeAll(keepingCapacity: true)
        guard let data = chunk.data(using: .utf8) else { return }

        if !FileManager.default.fileExists(atPath: journalURL.path) {
            try? data.write(to: journalURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return
        }
        if let fh = try? FileHandle(forWritingTo: journalURL) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        } else {
            rewriteCompactJournal()
        }
    }

    func counts() -> (synced: Int, baselineSkipped: Int) {
        loadIfNeeded()
        return (synced.count, baselineSkipped.count)
    }

    func hasBaselineOrHistory() -> Bool {
        loadIfNeeded()
        return !synced.isEmpty || !baselineSkipped.isEmpty
    }

    func recordBaseline(_ ids: [String]) {
        loadIfNeeded()
        for id in ids where !synced.contains(id) && baselineSkipped.insert(id).inserted {
            pendingJournalLines.append("B \(id)")
        }
        appendPendingLines()
    }

    func clearBaselineForFullBackup() {
        loadIfNeeded()
        baselineSkipped.removeAll()
        pendingJournalLines.append("C *")
        appendPendingLines()
    }

    func filterUnsynced(_ allIDs: [String]) -> [String] {
        loadIfNeeded()
        return allIDs.filter { !synced.contains($0) && !baselineSkipped.contains($0) }
    }

    func markSynced(_ ids: [String]) {
        loadIfNeeded()
        for id in ids {
            baselineSkipped.remove(id)
            if synced.insert(id).inserted {
                pendingJournalLines.append("S \(id)")
            }
        }
        // Append immediately (~45 bytes/item) so force-quits or Xcode restarts never lose committed items.
        appendPendingLines()
    }

    func flush() {
        loadIfNeeded()
        appendPendingLines()
    }

    func resetAll() {
        loaded = true
        synced.removeAll()
        baselineSkipped.removeAll()
        pendingJournalLines.removeAll()
        try? FileManager.default.removeItem(at: journalURL)
        try? FileManager.default.removeItem(at: legacyJSONURL)
    }
}
