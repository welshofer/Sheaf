import Foundation
import SwiftData
import SheafCore

/// A snapshot from Find. The page belongs to this version of the PDF even
/// if the record later follows a rename or a replacement at the same path.
struct SavedPassage: Identifiable, Codable, Sendable, Equatable {
    let id: UUID
    let quote: String
    let digest: String
    let page: Int
    var note: String
    let savedAt: Date
    let title: String
}

/// One PDF in the folder the user chose. The file stays where it is; this record
/// holds where it was last seen, what its bytes were, and everything the user
/// wrote about it. Records live on this device only.
@Model
final class PDFRecord {
    @Attribute(.unique) var id: UUID
    /// Where the file was last seen, relative to the chosen folder. Never an
    /// absolute path and never a permission to read the file.
    var relativePath: String
    var sha256: String
    var byteCount: Int64
    var fileModifiedAt: Date?
    var addedAt: Date

    var title: String
    /// False while the title follows the file name. A title the user wrote is
    /// never replaced, including when the file is renamed.
    var titleIsCustom: Bool
    var context: String
    var tags: [String]
    var collectionIDs: [UUID]
    /// Personal data, independent of the replaceable text and analysis caches.
    /// Existing libraries and PDFs with no saved passages have nil here.
    var savedPassagesData: Data?

    /// Hidden in the library by the user. The file itself is untouched.
    var hiddenAt: Date?
    /// Set when a complete scan did not find the file. The record and its
    /// personal fields are kept so they return with the file.
    var missingSince: Date?

    var processingStateRawValue: String
    var processingMessage: String?
    /// Names this PDF's extracted text in the page-text store. Nil until some
    /// text has been saved; replaced as extraction advances.
    var textRevision: String?
    /// Machine-suggested keywords with their source passages. Never the user's tags.
    var insightsData: Data?
    var insightsVersion: Int?
    /// The text revision whose analysis failed, so it is not retried until the text changes.
    var analysisFailedRevision: String?
    /// Suggested keywords the user rejected for this PDF.
    var dismissedAutomaticTerms: [String]

    init(file: PDFFileObservation, sha256: String, addedAt: Date = .now) {
        id = UUID()
        relativePath = file.relativePath
        self.sha256 = sha256
        byteCount = file.byteCount
        fileModifiedAt = file.modifiedAt
        self.addedAt = addedAt
        title = PDFLibraryPath.defaultTitle(for: file.relativePath)
        titleIsCustom = false
        context = ""
        tags = []
        collectionIDs = []
        dismissedAutomaticTerms = []
        processingStateRawValue = PDFProcessingState.queued.rawValue
    }

    var filename: String { PDFLibraryPath.filename(of: relativePath) }
    var isHidden: Bool { hiddenAt != nil }
    var isMissing: Bool { missingSince != nil }

    /// Library rows can keep even an unreadable entry accessible without decoding the text.
    var hasSavedPassages: Bool { savedPassagesData != nil }

    /// Newest first. Mutations must use the failable read below so damage
    /// cannot cause a subsequent save to overwrite the original data.
    var savedPassages: [SavedPassage] { decodedPassages ?? [] }
    var hasUnreadablePassages: Bool { decodedPassages == nil }

    var decodedPassages: [SavedPassage]? {
        guard let data = savedPassagesData else { return [] }
        guard let passages = try? JSONDecoder().decode([SavedPassage].self, from: data),
              Set(passages.map(\.id)).count == passages.count,
              passages.allSatisfy({ $0.page > 0 && PDFLibraryPath.isDigest($0.digest) && !$0.quote.isEmpty }) else { return nil }
        return passages
    }

    var processingState: PDFProcessingState {
        get { PDFProcessingState(rawValue: processingStateRawValue) ?? .queued }
        set { processingStateRawValue = newValue.rawValue }
    }

    var hasCurrentInsights: Bool { insightsData != nil && insightsVersion == DocumentInsights.currentVersion }

    /// Decoded on each call; callers that need it repeatedly should keep the value.
    var insights: DocumentInsights? {
        get {
            guard hasCurrentInsights, let data = insightsData,
                  let value = try? JSONDecoder().decode(DocumentInsights.self, from: data),
                  value.version == DocumentInsights.currentVersion, value.originalSHA256 == sha256 else { return nil }
            return value
        }
        set {
            insightsData = newValue.flatMap { try? JSONEncoder().encode($0) }
            insightsVersion = insightsData == nil ? nil : newValue?.version
        }
    }

    /// Suggested keywords strong enough to show, minus the ones the user rejected.
    var automaticTags: [KeywordEvidence] {
        AutomaticTags.select(from: insights, dismissed: dismissedAutomaticTerms)
    }

    /// Title, context, tags, and suggested keywords for search. Page text is
    /// looked up in the search index, never copied here.
    var searchMetadata: SearchDocument { searchMetadata(keywords: automaticTags) }

    /// `searchMetadata` with the suggested keywords handed in, for a caller that has
    /// them already and need not decode them again.
    func searchMetadata(keywords: [KeywordEvidence]) -> SearchDocument {
        var result = SearchDocument(id: id, title: title, context: context, tags: tags, kind: .pdf,
                                    pages: [], capturedAt: addedAt)
        result.originalSHA256 = sha256
        result.originalFilename = filename
        result.automaticTagEvidence = keywords
        result.automaticTags = result.automaticTagEvidence.flatMap { [$0.term, $0.label] }
        return result
    }

    var known: KnownPDF { KnownPDF(id: id, relativePath: relativePath, sha256: sha256, byteCount: byteCount) }
}

/// A collection the user made. Membership is stored on each PDF record.
@Model
final class PDFCollectionRecord {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    /// Archived collections are hidden from the library without changing their members.
    var archivedAt: Date?

    init(name: String, createdAt: Date = .now) {
        id = UUID()
        self.name = name
        self.createdAt = createdAt
    }

    var isArchived: Bool { archivedAt != nil }
}
