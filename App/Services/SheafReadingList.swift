import Foundation
import Observation
import SheafCore

/// A few recent places on this device. The library supplies the title and
/// cover when shown, so a rename follows the PDF and no paths are saved here.
@MainActor @Observable
final class SheafReadingList {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let digest: String
        let page: Int
        let pageCount: Int

        var isValid: Bool { page > 1 && page <= pageCount && PDFLibraryPath.isDigest(digest) }
    }

    /// Observe both values together. Return may dismiss Find before the
    /// reader gets its original page back, or in the same update.
    struct Progress: Equatable {
        let page: Int?
        let finding: Bool

        func pageToRemember(after previous: Self, keepingMatch: Bool) -> Int? {
            guard !finding, !previous.finding || keepingMatch else { return nil }
            return page
        }
    }

    /// Each position stands alone. One malformed row need not hide other
    /// places or push them out of the next save. Keep encoding plain entries.
    private struct StoredPosition: Decodable {
        let entry: Entry?

        init(from decoder: any Decoder) throws {
            entry = try? Entry(from: decoder)
        }
    }

    static let limit = 6
    private let preferences: UserDefaults
    private let key = "sheaf.continueReading"
    private var recent: [Entry] = []

    init(preferences: UserDefaults) {
        self.preferences = preferences
        guard let data = preferences.data(forKey: key),
              let saved = try? JSONDecoder().decode([StoredPosition].self, from: data) else { return }
        var seen = Set<UUID>()
        for position in saved {
            guard let entry = position.entry, entry.isValid, seen.insert(entry.id).inserted else { continue }
            recent.append(entry)
            if recent.count == Self.limit { break }
        }
    }

    func entries(in store: PDFLibraryStore) -> [Entry] {
        // The store's ID lookup is a cache. Observe removals and reloads too.
        _ = store.revision
        return recent.filter { entry in
            guard let document = store.document(entry.id) else { return false }
            return !document.isHidden && !document.isMissing && document.sha256 == entry.digest
        }
    }

    func record(id: UUID, digest: String, page: Int, count: Int) {
        // Opening a PDF can briefly report page one before it restores the
        // requested page. Don't add a preview or overwrite a saved place.
        let entry = Entry(id: id, digest: digest, page: page, pageCount: count)
        guard entry.isValid, entry != recent.first else { return }
        recent = [entry] + recent.filter { $0.id != id }.prefix(Self.limit - 1)
        save()
    }

    func forget(ids: Set<UUID>) {
        guard recent.contains(where: { ids.contains($0.id) }) else { return }
        recent.removeAll { ids.contains($0.id) }
        save()
    }

    func clear() {
        recent.removeAll()
        preferences.removeObject(forKey: key)
    }

    private func save() {
        // Write only on a change. The bounded list is about a kilobyte and
        // UserDefaults batches the disk writes, including on backgrounding.
        if recent.isEmpty { preferences.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(recent) { preferences.set(data, forKey: key) }
    }
}
