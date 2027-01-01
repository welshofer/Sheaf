import Foundation
import SheafCore

/// What the user wrote about their PDFs on this device, as one file they can
/// keep or carry to another device: titles they wrote, notes, tags, and
/// collections. It holds no PDF contents and no absolute paths. Each PDF is
/// named by its content hash and its path inside the chosen folder.
/// `PDFLibraryStore.exportMetadata()` makes one and `importMetadata(_:)` reads
/// one back; nothing here touches the library or the folder.
struct PDFLibraryExport: Codable, Equatable, Sendable {
    static let formatName = "Sheaf titles, notes, tags, and collections"
    static let currentVersion = 1
    /// The same byte limit applies to files written here and files picked for import.
    static let maximumByteCount = 64 * 1_024 * 1_024

    /// One PDF and what the user wrote about it.
    struct PDFEntry: Codable, Equatable, Sendable {
        var sha256: String
        /// Relative to the chosen folder, never absolute.
        var relativePath: String
        /// Present only when the user wrote the title.
        var title: String?
        var notes: String
        var tags: [String]
        /// Names of the collections the PDF belongs to.
        var collections: [String]
    }

    struct CollectionEntry: Codable, Equatable, Sendable {
        var name: String
        var archived: Bool
    }

    enum WriteError: LocalizedError {
        case tooLarge
        var errorDescription: String? {
            "The titles, notes, tags, and collections exceed Sheaf’s 64 MB import limit. No export was created."
        }
    }

    enum ReadError: LocalizedError, Equatable {
        case unreadableFile
        case notAnExport
        case newerVersion(Int)
        case tooLarge
        /// A Sheaf export whose body cannot be read; names the entry and the field.
        case damaged(entry: String, field: String)
        /// A Sheaf export whose body cannot be read, when nothing says which entry or field.
        case damagedSomewhere

        var errorDescription: String? {
            switch self {
            case .unreadableFile: "Sheaf couldn’t read this item. Choose the exported JSON file itself."
            case .notAnExport: "This file is not a Sheaf export of titles, notes, tags, and collections."
            case .newerVersion: "This file was exported by a newer version of Sheaf. Update Sheaf to import it."
            case .tooLarge: "This file is too large to be a Sheaf export of titles, notes, tags, and collections."
            case .damaged(let entry, let field):
                "This Sheaf export is damaged: the \(field) of \(entry) cannot be read. Nothing was imported."
            case .damagedSomewhere:
                "This Sheaf export is damaged: part of the file cannot be read. Nothing was imported."
            }
        }
    }

    /// What one import did. `filled` counts matched PDFs that gained anything;
    /// `kept` counts matched PDFs whose own title or notes stayed although the
    /// file has a different one; `unmatched` counts PDFs in the file with no PDF here;
    /// `collectionsCreated` counts collections this device did not have before.
    struct ImportResult: Equatable, Sendable {
        var matched: Int
        var filled: Int
        var kept: Int
        var unmatched: Int
        var collectionsCreated = 0

        /// Why a PDF with no match here may have one later.
        enum FillLater: Sendable {
            case scanning, downloading, noFolder
        }

        /// The sentence Settings shows after an import of a file listing `total` PDFs.
        func message(total: Int, fillLater: FillLater?) -> String {
            func pdfs(_ count: Int) -> String { "\(count) \(count == 1 ? "PDF" : "PDFs")" }
            var parts = ["Imported. \(matched) of \(pdfs(total)) in the file \(matched == 1 ? "matches" : "match") a PDF here."]
            if collectionsCreated > 0 {
                parts.append(collectionsCreated == 1 ? "1 collection from the file was added."
                             : "\(collectionsCreated) collections from the file were added.")
            }
            if filled > 0 {
                parts.append("\(pdfs(filled)) got titles, notes, tags, or collections from the file.")
            } else if matched > 0 {
                parts.append(collectionsCreated > 0 ? "No PDF got anything new." : "Nothing new was added.")
            }
            if kept > 0 {
                parts.append("\(kept) kept the title or notes this device already had.")
            } else {
                parts.append("Nothing this device already had was replaced.")
            }
            if unmatched > 0 {
                let has = "\(unmatched) \(unmatched == 1 ? "has" : "have")"
                let fill = "to fill \(unmatched == 1 ? "it" : "them") in."
                switch fillLater {
                case .scanning:
                    parts.append("\(has) no PDF here yet. Import the file again when the folder scan finishes \(fill)")
                case .downloading:
                    parts.append("\(has) no PDF here yet. Import the file again once the PDFs in iCloud are downloaded \(fill)")
                case .noFolder:
                    parts.append("\(has) no PDF here yet. Import the file again after you choose a folder \(fill)")
                case nil:
                    parts.append("\(has) no PDF here.")
                }
            }
            return parts.joined(separator: " ")
        }
    }

    var format: String
    var version: Int
    var exportedAt: Date
    var collections: [CollectionEntry]
    var pdfs: [PDFEntry]

    init(exportedAt: Date, collections: [CollectionEntry], pdfs: [PDFEntry]) {
        format = Self.formatName
        version = Self.currentVersion
        self.exportedAt = exportedAt
        self.collections = collections
        self.pdfs = pdfs
    }

    /// The name an export is offered under: the format's name and the day it is made, so
    /// that a later export does not ask to replace an earlier one.
    static func defaultFilename(on date: Date = .now, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%@ %04d-%02d-%02d", formatName, day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    func encoded(maximumBytes: Int = PDFLibraryExport.maximumByteCount) throws -> Data {
        let limit = min(maximumBytes, Self.maximumByteCount)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Keep the usual readable form when possible. Removing indentation
        // can save an export near the limit without dropping any writing.
        for pretty in [true, false] {
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if pretty { encoder.outputFormatting.insert(.prettyPrinted) }
            let data = try encoder.encode(self)
            if data.count <= limit { return data }
        }
        throw WriteError.tooLarge
    }

    static func decode(_ data: Data) throws -> PDFLibraryExport {
        guard data.count <= maximumByteCount else { throw ReadError.tooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        struct Header: Decodable { var format: String; var version: Int }
        // Check compatibility before interpreting the body, sharing one JSON parse.
        struct SupportedExport: Decodable {
            let value: PDFLibraryExport

            init(from decoder: any Decoder) throws {
                let header = try Header(from: decoder)
                guard header.format == PDFLibraryExport.formatName, header.version >= 1 else {
                    throw ReadError.notAnExport
                }
                guard header.version <= PDFLibraryExport.currentVersion else {
                    throw ReadError.newerVersion(header.version)
                }
                value = try PDFLibraryExport(from: decoder)
            }
        }
        let export: PDFLibraryExport
        do {
            export = try decoder.decode(SupportedExport.self, from: data).value
        } catch let error as ReadError {
            throw error
        } catch {
            // Only a failed decode needs a separate header check. A cut-off transfer may
            // still contain the format name even though its header is no longer readable.
            guard (try? decoder.decode(Header.self, from: data)) != nil else {
                throw data.range(of: Data(formatName.utf8)) == nil ? ReadError.notAnExport : ReadError.damagedSomewhere
            }
            guard let error = error as? DecodingError else { throw ReadError.notAnExport }
            throw damage(error, in: data, decoder: decoder)
        }
        // Either field can match a PDF on its own. Reject a damaged identity
        // before the other field can attach notes to the wrong record.
        for (index, pdf) in export.pdfs.enumerated() {
            guard PDFLibraryPath.isValid(pdf.relativePath) else {
                throw ReadError.damaged(entry: "PDF \(index + 1) in the file", field: "path")
            }
            guard PDFLibraryPath.isDigest(pdf.sha256) else {
                throw ReadError.damaged(entry: "the PDF at “\(pdf.relativePath)”", field: "content hash")
            }
        }
        return export
    }

    /// Names the entry and field a decoding error points at, in the user's terms.
    private static func damage(_ error: DecodingError, in data: Data, decoder: JSONDecoder) -> ReadError {
        var path: [any CodingKey]
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            path = context.codingPath
        case .dataCorrupted(let context):
            // A date that is not ISO 8601 is reported with no key, and so is text with an
            // invalid escape anywhere in the file. Name the date only when reading the date
            // alone fails too; otherwise nothing says which entry or field is damaged.
            struct ExportDate: Decodable { var exportedAt: Date }
            if !context.codingPath.isEmpty {
                path = context.codingPath
            } else if (try? decoder.decode(ExportDate.self, from: data)) == nil {
                path = [CodingKeys.exportedAt]
            } else {
                return .damagedSomewhere
            }
        case .keyNotFound(let key, let context):
            path = context.codingPath + [key]
        @unknown default:
            return .notAnExport
        }
        let fieldNames = ["sha256": "content hash", "relativePath": "path", "title": "title", "notes": "notes",
                          "tags": "tags", "collections": "collections", "name": "name", "archived": "archived state",
                          "exportedAt": "export date", "pdfs": "list of PDFs", "format": "format", "version": "version"]
        func field(_ keys: ArraySlice<any CodingKey>) -> String {
            guard let key = keys.first(where: { $0.intValue == nil }) else { return "value" }
            return fieldNames[key.stringValue] ?? key.stringValue
        }
        guard let list = path.first?.stringValue, path.count >= 2, let index = path[1].intValue,
              list == "pdfs" || list == "collections" else {
            return .damaged(entry: "the file", field: field(path[...]))
        }
        let entries = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?[list] as? [Any]
        let entry = entries.flatMap { index < $0.count ? $0[index] as? [String: Any] : nil }
        let name: String
        if list == "pdfs" {
            if let relativePath = entry?["relativePath"] as? String, !relativePath.isEmpty {
                name = "the PDF at “\(relativePath)”"
            } else {
                name = "PDF \(index + 1) in the file"
            }
        } else if let collection = entry?["name"] as? String, !collection.isEmpty {
            name = "the collection “\(collection)”"
        } else {
            name = "collection \(index + 1) in the file"
        }
        return .damaged(entry: name, field: field(path.dropFirst(2)))
    }

    /// Reads a file the user picked, off the main actor. Only reads.
    @concurrent
    nonisolated static func read(from url: URL) async throws -> PDFLibraryExport {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        do {
            let data = try IntakeValidation.readData(url, maximumBytes: maximumByteCount)
            try Task.checkCancellation()
            return try decode(data)
        } catch IntakeValidation.ValidationError.manifestTooLarge {
            throw ReadError.tooLarge
        } catch IntakeValidation.ValidationError.unsafeFile {
            throw ReadError.unreadableFile
        }
    }
}

/// What Settings says the library holds.
struct PDFLibraryTotals: Equatable, Sendable {
    /// PDFs that are not hidden, whether or not their file is still in the folder.
    var shown = 0
    var hidden = 0
    /// The size of files still in the folder, including hidden ones. Zero
    /// also leaves the size out of Settings if the total cannot be represented.
    var bytes: Int64 = 0

    /// One PDF: whether it is hidden, whether its file is gone, and its size.
    init(_ documents: some Sequence<(isHidden: Bool, isMissing: Bool, byteCount: Int64)>) {
        var overflowed = false
        for document in documents {
            if document.isHidden { hidden += 1 } else { shown += 1 }
            guard !document.isMissing, !overflowed else { continue }
            (bytes, overflowed) = bytes.addingReportingOverflow(max(0, document.byteCount))
        }
        if overflowed { bytes = 0 }
    }
}
