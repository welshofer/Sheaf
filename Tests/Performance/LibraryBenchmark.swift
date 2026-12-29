import Foundation
import SheafCore

/// Run with Scripts/benchmark_library_on_mac.sh in a fresh temporary directory.
@main @MainActor
struct LibraryBenchmark {
    static func main() async throws {
        try await measurePlanning()
        try await measureSearch()
    }

    private static func measure<T>(_ label: String, run: () async throws -> T, check: (T) -> Bool) async rethrows {
        var times: [Duration] = []
        for round in 0...5 {
            let start = ContinuousClock.now
            let result = try await run()
            let elapsed = start.duration(to: .now)
            precondition(check(result), "Unexpected result for \(label)")
            if round > 0 { times.append(elapsed) }
        }
        let median = times.sorted()[times.count / 2].components
        let ms = Double(median.seconds) * 1e3 + Double(median.attoseconds) / 1e15
        print("\(label)    \(String(format: "%.1f", ms)) ms")
    }

    private static func identifier(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))!
    }

    private static func measurePlanning() async throws {
        let known = (0..<100_000).map {
            KnownPDF(id: identifier($0), relativePath: String(format: "Reports/%06d.pdf", $0),
                     sha256: String(format: "%064x", $0), byteCount: 4096)
        }
        let files = try known.map {
            try PDFFileObservation(relativePath: $0.relativePath, sha256: $0.sha256, byteCount: $0.byteCount)
        }
        await measure("Plan 100,000 unchanged paths") {
            PDFLibraryPlan.make(known: known, observed: files, scanIsComplete: true)
        } check: { $0.isEmpty && $0.present == files }
        let ids = known.map(\.id)
        await measure("Plan 100,000 absent paths") {
            PDFLibraryPlan.make(known: known, observed: [], scanIsComplete: true)
        } check: { $0.missing == ids }
    }

    private static func measureSearch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = PersistentSearchIndex(url: folder.appendingPathComponent("Index.sqlite"))
        let body = String(repeating: "Survey readings from the coast. ", count: 128)
        let pages = try JSONEncoder().encode([ExtractedPage(number: 1, text: "lighthouse " + body),
                                              ExtractedPage(number: 2, text: "tides " + body)])
        var documents: [SearchDocument] = []
        var revisions: [UUID: String] = [:]
        for number in 0..<800 {
            let id = identifier(number)
            var document = SearchDocument(id: id, title: "Report \(number)", context: "Field notes",
                                          tags: ["summer", "survey", "coast"], kind: .pdf, pages: [],
                                          capturedAt: Date(timeIntervalSince1970: Double(number)))
            document.automaticTags = ["ocean", "shells", "map", "dunes", "beach", "weather"]
            documents.append(document)
            revisions[id] = "1"
            try await index.update(id: id, revision: "1", encodedPages: pages)
        }
        try await measure("Search 800 two-page documents") {
            try await index.search("lighthouse tides", metadata: documents, expectedRevisions: revisions)
        } check: { hits in
            hits.count == documents.count && hits.allSatisfy { $0.pageNumber == 1 && $0.excerpt.contains("lighthouse") }
        }
    }
}
