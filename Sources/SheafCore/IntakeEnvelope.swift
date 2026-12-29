import Foundation

/// Published only after every attachment has been copied to an isolated intake directory.
public struct IntakeEnvelope: Codable, Sendable {
    public static let maximumManifestBytes = 256 * 1_024
    public static let maximumAttachments = 100
    public static let maximumContextBytes = 32 * 1_024
    public static let maximumBatchBytes: Int64 = 2 * 1_024 * 1_024 * 1_024
    /// The longest attachment filename the manifest accepts, in UTF-8 bytes.
    public static let maximumFilenameBytes = 255
    public var id: UUID
    public var createdAt: Date
    public var context: String
    public var filenames: [String]
    /// Attachments the share left out because the app cannot keep them.
    /// Absent in manifests written before this field existed.
    public var skippedAttachments: Int?
    /// Attachments the share left out because each was over its own size
    /// limit, such as a PDF over 1 GB. Absent in manifests written before
    /// this field existed.
    public var oversizedAttachments: Int?

    public init(id: UUID = UUID(), createdAt: Date = .now, context: String, filenames: [String],
                skippedAttachments: Int? = nil, oversizedAttachments: Int? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.context = context
        self.filenames = filenames
        self.skippedAttachments = skippedAttachments
        self.oversizedAttachments = oversizedAttachments
    }

    public func validatedFilenames() throws -> [String] {
        try Self.validate(context: context, attachmentCount: filenames.count)
        guard !filenames.isEmpty, filenames.allSatisfy({ name in
            !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && !name.hasPrefix(".")
            && name.utf8.count <= Self.maximumFilenameBytes && name != "manifest.json"
            && name.unicodeScalars.allSatisfy(Self.isAllowedInFilename)
        }) else { throw IntakeError.invalidFilename }
        let names = filenames.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
        guard Set(names).count == names.count else { throw IntakeError.duplicateFilename }
        return filenames
    }

    /// Whether an attachment's filename may contain `scalar`. Path separators and
    /// control and format characters (Unicode Cc and Cf) are refused, direction
    /// marks and embedding, override and isolate controls included. The zero-width
    /// non-joiner and joiner are allowed: Persian words and emoji sequences need them.
    public static func isAllowedInFilename(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\u{200C}", "\u{200D}": true
        case "/", "\\": false
        default: !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    /// The filename a batch gives the attachment at `index`, "<index>-<stem>.<pathExtension>"
    /// as in "0-Report.pdf", in a form the manifest accepts: every scalar
    /// `isAllowedInFilename` refuses is dropped from `stem`, and whole Characters are
    /// cut from its end until the name, prefix and extension included, fits in
    /// `maximumFilenameBytes`. `pathExtension` is kept as it is.
    public static func attachmentFilename(index: Int, stem: String, pathExtension: String) -> String {
        let prefix = "\(index)-", suffix = "." + pathExtension
        var kept = String(String.UnicodeScalarView(stem.unicodeScalars.filter(isAllowedInFilename)))
        while !kept.isEmpty, prefix.utf8.count + kept.utf8.count + suffix.utf8.count > maximumFilenameBytes {
            kept.removeLast()
        }
        return prefix + kept + suffix
    }

    public static func validate(context: String, attachmentCount: Int) throws {
        guard attachmentCount > 0, attachmentCount <= maximumAttachments else { throw IntakeError.attachmentCount }
        guard context.utf8.count <= maximumContextBytes else { throw IntakeError.contextTooLong }
    }

    public enum IntakeError: LocalizedError {
        case invalidFilename, duplicateFilename, attachmentCount, contextTooLong, batchTooLarge
        public var errorDescription: String? {
            switch self {
            case .invalidFilename: "A shared attachment has an invalid filename."
            case .duplicateFilename: "The shared batch lists the same filename more than once."
            case .attachmentCount: "Share between 1 and 100 attachments at a time."
            case .contextTooLong: "The shared context exceeds 32 KiB. Shorten it and share again."
            case .batchTooLarge: "The shared batch exceeds 2 GiB. Share fewer files at a time."
            }
        }
    }
}
