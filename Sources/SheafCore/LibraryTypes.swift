import Foundation

/// Shared by import, share intake, and sync so an accepted original can reach every device.
public enum DocumentLimits {
    public static let legacyMaximumBytes: Int64 = 100 * 1_024 * 1_024
    public static let maximumPDFBytes: Int64 = 1_024 * 1_024 * 1_024

    public static func maximumBytes(for kind: DocumentKind) -> Int64 {
        [.pdf, .video].contains(kind) ? maximumPDFBytes : legacyMaximumBytes
    }

    public static let sizeMessage = "PDFs and videos can be up to 1 GB; images and text files can be up to 100 MB."
}

public enum DocumentKind: String, Codable, CaseIterable, Sendable {
    case pdf, image, video, text, bookmark

    public var label: String {
        switch self {
        case .pdf: "PDF"
        case .image: "Image"
        case .video: "Video"
        case .text: "Note"
        case .bookmark: "Link"
        }
    }

    public var symbol: String {
        switch self {
        case .pdf: "doc.richtext"
        case .image: "photo"
        case .video: "play.rectangle"
        case .text: "note.text"
        case .bookmark: "link"
        }
    }
}

public struct ExtractedPage: Codable, Equatable, Sendable {
    public var number: Int
    public var text: String

    public init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

/// Every supported client indexes locally. Capture-only remains for legacy replicas and tests.
public enum IndexingRole: Sendable {
    case worker, captureClient

    public static var platformDefault: Self {
        .worker
    }

    public func canExtract(kind: DocumentKind, byteCount: Int64) -> Bool {
        kind == .video || self == .worker || ([.text, .bookmark].contains(kind) && byteCount <= 1_048_576)
    }
}

/// Disposable machine output, separate from user metadata and identified by the original's hash.
public struct DerivedIndex: Codable, Sendable {
    public static let currentExtractorVersion = 1
    public static let maximumTextBytes = 32 * 1_024 * 1_024
    public static let maximumEncodedBytes = 64 * 1_024 * 1_024
    public var schemaVersion = 1
    public var extractorVersion = currentExtractorVersion
    public var originalSHA256: String
    public var originalByteCount: Int64
    public var kind: DocumentKind
    public var pages: [ExtractedPage]
    public var requiresReview: Bool
    public var failed: Bool
    public var notice: String?
    public var createdMilliseconds: Int64
    public var insights: DocumentInsights?

    public init(originalSHA256: String, originalByteCount: Int64, kind: DocumentKind,
                pages: [ExtractedPage], requiresReview: Bool, notice: String?, failed: Bool = false, insights: DocumentInsights? = nil,
                createdMilliseconds: Int64 = Int64(Date.now.timeIntervalSince1970 * 1_000)) {
        self.originalSHA256 = originalSHA256; self.originalByteCount = originalByteCount
        self.kind = kind; self.pages = pages; self.requiresReview = requiresReview
        self.notice = notice; self.failed = failed; self.createdMilliseconds = createdMilliseconds
        self.insights = insights
    }

    public func validate() throws {
        guard schemaVersion == 1, extractorVersion == Self.currentExtractorVersion,
              SyncDocument.isDigest(originalSHA256), originalByteCount >= 0,
              originalByteCount <= DocumentLimits.maximumBytes(for: kind),
              createdMilliseconds > 0, (!failed || notice?.isEmpty == false),
              (notice?.utf8.count ?? 0) <= 16_384 else {
            throw SyncRecordError.invalidRecord
        }
        if let insights, insights.version == DocumentInsights.currentVersion {
            try insights.validate(originalSHA256: originalSHA256, pages: pages)
        }
        var bytes = 0
        for (offset, page) in pages.enumerated() {
            guard page.number == offset + 1 else { throw SyncRecordError.invalidRecord }
            bytes += page.text.utf8.count
            guard bytes <= Self.maximumTextBytes else { throw SyncRecordError.invalidRecord }
        }
    }
}

/// Immutable artifact names allow conflict-free publishing and skip unchanged text downloads.
public struct DerivedIndexReference: Equatable, Sendable {
    public let originalSHA256: String
    public let extractorVersion: Int
    public let quality: Int
    public var complete: Bool { quality == 2 }
    public let createdMilliseconds: Int64
    public let contentSHA256: String

    public init(index: DerivedIndex, contentSHA256: String) {
        originalSHA256 = index.originalSHA256; extractorVersion = index.extractorVersion
        quality = index.failed ? 0 : (index.requiresReview ? 1 : 2)
        createdMilliseconds = index.createdMilliseconds
        self.contentSHA256 = contentSHA256
    }

    public init?(filename: String) {
        guard filename.hasSuffix(".gatherindex") else { return nil }
        let parts = filename.dropLast(".gatherindex".count).split(separator: "-")
        guard parts.count == 5, SyncDocument.isDigest(String(parts[0])),
              let version = Int(parts[1]), version > 0, ["0", "1", "2"].contains(parts[2]),
              let created = Int64(parts[3]), created > 0,
              SyncDocument.isDigest(String(parts[4])) else { return nil }
        originalSHA256 = String(parts[0]); extractorVersion = version
        quality = Int(parts[2])!; createdMilliseconds = created; contentSHA256 = String(parts[4])
    }

    public var filename: String {
        "\(originalSHA256)-\(extractorVersion)-\(quality)-\(createdMilliseconds)-\(contentSHA256).gatherindex"
    }

    public func supersedes(_ other: Self) -> Bool {
        guard originalSHA256 == other.originalSHA256 else { return false }
        if extractorVersion != other.extractorVersion { return extractorVersion > other.extractorVersion }
        // A partial reprocessing result must never displace a complete index.
        if quality != other.quality { return quality > other.quality }
        if createdMilliseconds != other.createdMilliseconds { return createdMilliseconds > other.createdMilliseconds }
        return contentSHA256 > other.contentSHA256
    }
}

/// A value snapshot. Search never receives live SwiftData model instances.
public struct SearchDocument: Identifiable, Sendable {
    /// The source revision of a file-backed result, when known.
    public var originalSHA256: String?
    public var originalFilename = ""
    public var sourceURL: String? = nil
    public var automaticTags: [String] = []
    public var automaticTagEvidence: [KeywordEvidence] = []
    public var id: UUID
    public var title: String
    public var context: String
    public var tags: [String]
    public var kind: DocumentKind
    private var decodedPages: [ExtractedPage]
    private var encodedPages: Data?
    /// App snapshots keep text encoded until a nonempty search actually needs it.
    public var pages: [ExtractedPage] {
        get {
            if let encodedPages { return (try? JSONDecoder().decode([ExtractedPage].self, from: encodedPages)) ?? [] }
            return decodedPages
        }
        set { decodedPages = newValue; encodedPages = nil }
    }
    public var capturedAt: Date

    public init(
        id: UUID, title: String, context: String, tags: [String],
        kind: DocumentKind, pages: [ExtractedPage], capturedAt: Date
    ) {
        self.id = id
        self.title = title
        self.context = context
        self.tags = tags
        self.kind = kind
        self.decodedPages = pages
        self.encodedPages = nil
        self.capturedAt = capturedAt
    }

    public init(id: UUID, title: String, context: String, tags: [String], kind: DocumentKind,
                encodedPages: Data, capturedAt: Date) {
        self.id = id; self.title = title; self.context = context; self.tags = tags
        self.kind = kind; self.encodedPages = encodedPages; self.decodedPages = []
        self.capturedAt = capturedAt
    }
}

public enum TagNormalizer {
    /// Trims each tag and drops the '#'s at its start, the mark a search puts before a tag, with
    /// any spaces among them. A '#' anywhere else stays: "#C#" is the tag "C#", and "##" is no tag.
    /// A tag that differs from an earlier one only in case is dropped, so the first spelling stays.
    public static func normalize(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.compactMap { raw in
            let spaces = CharacterSet.whitespacesAndNewlines
            var tag = raw.trimmingCharacters(in: spaces)
            if tag.hasPrefix("#") {
                // The end is already trimmed. Walk the prefix without copying each suffix.
                // Match whole hash characters, but trim whitespace by scalar as Foundation does.
                var rest = tag[...]
                repeat {
                    let scalars = rest.dropFirst().unicodeScalars
                    let start = scalars.firstIndex { !spaces.contains($0) } ?? scalars.endIndex
                    rest = rest[start...]
                } while rest.hasPrefix("#")
                tag = String(rest)
            }
            guard !tag.isEmpty, seen.insert(tag.lowercased()).inserted else { return nil }
            return tag
        }
    }
}

public enum WebAddress {
    /// Only explicit HTTP(S) URLs; importing a link never performs a network request.
    public static func parse(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: \.isWhitespace),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["https", "http"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    /// Local guidance only; `parse` remains the acceptance rule.
    public static func validationMessage(for text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, parse(text) == nil else { return nil }
        if trimmed.contains(where: \.isWhitespace) {
            return "Remove spaces or line breaks from the web address."
        }
        guard let components = URLComponents(string: trimmed) else {
            return "Enter a complete web address, such as https://example.org."
        }
        guard let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme) else {
            return "Start the web address with https:// or http://."
        }
        guard let host = components.host, !host.isEmpty else {
            return "Add a website name after the scheme, such as https://example.org."
        }
        if components.user != nil || components.password != nil {
            return "Remove the username or password from the web address."
        }
        return "Enter a complete web address, such as https://example.org."
    }
}
