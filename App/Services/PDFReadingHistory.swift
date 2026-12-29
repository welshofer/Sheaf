import Foundation

/// Local reading preferences, never document metadata or cloud edits.
@MainActor
final class PDFReadingHistory {
    static let shared = PDFReadingHistory()
    private struct Entry: Codable { let page: Int; let visited: Date }
    private let preferences: UserDefaults
    private let limit: Int
    private var entries: [String: Entry]
    private var saveTask: Task<Void, Never>?
    private let key = "pdfReadingHistory"

    init(preferences: UserDefaults = .standard, limit: Int = 100) {
        self.preferences = preferences; self.limit = max(1, limit)
        entries = preferences.data(forKey: key).flatMap {
            try? JSONDecoder().decode([String: Entry].self, from: $0)
        } ?? [:]
    }

    func page(for url: URL, identity: String? = nil) -> Int? { entries[identity ?? url.lastPathComponent]?.page }

    func record(page: Int, for url: URL, at date: Date = .now, identity: String? = nil) {
        guard page > 0 else { return }
        entries[identity ?? url.lastPathComponent] = Entry(page: page, visited: date)
        if entries.count > limit {
            let oldest = entries.sorted { $0.value.visited == $1.value.visited ? $0.key < $1.key : $0.value.visited < $1.value.visited }
            for (key, _) in oldest.prefix(entries.count - limit) { entries.removeValue(forKey: key) }
        }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.flush()
        }
    }

    func flush() {
        saveTask?.cancel(); saveTask = nil
        if let data = try? JSONEncoder().encode(entries) { preferences.set(data, forKey: key) }
    }
}
