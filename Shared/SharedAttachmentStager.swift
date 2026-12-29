import Foundation
import UniformTypeIdentifiers
import SheafCore

/// Selects one original from a provider's alternative representations. The
/// extension publishes the enclosing batch only after every staged file exists.
enum SharedAttachmentStager {
    /// What a share may stage. `.gather` keeps links, text, videos and files as
    /// the earlier app did. `.sheaf` stages only a PDF or an image, and refuses
    /// anything else before any of its bytes are copied.
    enum Policy: Sendable {
        case gather, sheaf
    }

    private enum Representation {
        case webURLObject, payload(UTType, linksOnly: Bool), file(UTType), fileURL, linkProbe(UTType)

        var isSmallPayload: Bool {
            switch self {
            case .webURLObject, .payload, .linkProbe: true
            case .file, .fileURL: false
            }
        }
    }

    /// Ends a `.sheaf` stage when an image turns out to be the preview of a shared link.
    private struct LinkPreview: Error {}

    @MainActor
    static func stage(_ provider: NSItemProvider, index: Int, folder: URL, remainingBytes: Int64,
                      policy: Policy = .gather,
                      payloadTimeout: Duration = .seconds(15), fileTimeout: Duration = .seconds(120),
                      progress: @escaping @Sendable (FileCopyProgress) -> Void = { _ in }) async throws -> String {
        var representations: [Representation] = []
        let hasFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        // public.file-url conforms to public.url. Do not mistake an ordinary
        // file provider for a browser just because of that inherited conformance.
        let hasWebURL = provider.registeredTypeIdentifiers.contains(UTType.url.identifier)
            || (!hasFileURL && provider.hasItemConformingToTypeIdentifier(UTType.url.identifier))
        // Some sharing apps register public.text itself, which does not conform
        // to public.plain-text. Only accept that exact type as a text fallback;
        // HTML/RTF must not be decoded as if they were plain shared writing.
        let textType: UTType? = provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) ? .plainText :
            (provider.registeredTypeIdentifiers.contains(UTType.text.identifier) ? .text : nil)
        let fileTypes = [UTType.pdf, UTType.movie, UTType.image].filter { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        if hasWebURL {
            // Ask for the native URL before requesting a binary conversion.
            // Providers need not vend their NSURL as a UTF-8 address.
            if provider.canLoadObject(ofClass: NSURL.self) { representations.append(.webURLObject) }
            representations.append(.payload(.url, linksOnly: true))
            // Browsers can supply a URL as text when the URL representation fails.
            if let textType { representations.append(.payload(textType, linksOnly: true)) }
        } else if let textType, !hasFileURL && !fileTypes.isEmpty {
            // Some sources send only a URL string and an image preview. Probe
            // the text without replacing an actual photo with its prose caption.
            representations.append(.payload(textType, linksOnly: true))
        }
        for type in fileTypes {
            representations.append(.file(type))
        }
        if hasFileURL { representations.append(.fileURL) }
        // A caption is not a replacement original when a selected photo, PDF,
        // video or file cannot be read. Surface that failure and allow a retry.
        if let textType, fileTypes.isEmpty && !hasFileURL { representations.append(.payload(textType, linksOnly: false)) }
        // Sheaf keeps PDFs and images only, so it replaces the choice above.
        if policy == .sheaf {
            representations = sheafRepresentations(provider, hasFileURL: hasFileURL, hasWebURL: hasWebURL, textType: textType)
        }
        // A provider may expose a preview via its file URL even when it
        // advertises a PDF. A fallback must still deliver the chosen format.
        let allowedTypes: [UTType]
        if policy == .sheaf { allowedTypes = fileTypes.contains(.pdf) ? [.pdf] : [.pdf, .image] }
        else { allowedTypes = [.pdf, .image, .movie, .plainText] }
        guard !representations.isEmpty else { throw StageError.unsupported }

        var lastError: Error = StageError.unsupported
        for representation in representations {
            try Task.checkCancellation()
            // Each attempt owns a separate directory. A late failed callback can
            // clean its own workspace without touching the successful fallback.
            let workspace = folder.appendingPathComponent(".provider-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: workspace) }
            let operation = ProviderOperation<String> { try? FileManager.default.removeItem(at: workspace) }
            do {
                let filename = try await operation.value(timeout: representation.isSmallPayload ? payloadTimeout : fileTimeout) { operation in
                    switch representation {
                    case .webURLObject:
                        return provider.loadObject(ofClass: NSURL.self) { value, error in
                            operation.receive {
                                if let error { throw StageError.provider(error.localizedDescription) }
                                guard let url = value as? URL else { throw StageError.unsupported }
                                guard url.absoluteString.utf8.count <= 65_536 else { throw StageError.tooLarge }
                                return try stageText(url.absoluteString, linksOnly: true, index: index, folder: workspace,
                                    remainingBytes: remainingBytes, checkCancellation: operation.checkActive)
                            }
                        }
                    case .payload(let type, let linksOnly):
                        let isURL = type == .url
                        return provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                            operation.receive {
                                if let error { throw StageError.provider(error.localizedDescription) }
                                guard let data else { throw StageError.unsupported }
                                let maximum = isURL ? 65_536 : DocumentLimits.maximumBytes(for: .text)
                                guard data.count <= maximum else { throw StageError.tooLarge }
                                guard let text = decodeText(data) else { throw StageError.unsupported }
                                return try stageText(text, linksOnly: linksOnly, index: index, folder: workspace,
                                    remainingBytes: remainingBytes, checkCancellation: operation.checkActive)
                            }
                        }
                    case .linkProbe(let type):
                        // A caption may be arbitrarily large. Ask for a file so
                        // the size check happens before bringing text into memory.
                        return provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                            operation.receive {
                                if let error { throw StageError.provider(error.localizedDescription) }
                                if let url, let data = try? IntakeValidation.readData(url, maximumBytes: 65_536),
                                   let text = decodeText(data), WebAddress.parse(text) != nil {
                                    throw LinkPreview()
                                }
                                throw StageError.unsupported
                            }
                        }
                    case .file(let type):
                        return provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                            operation.receive {
                                if let error { throw StageError.provider(error.localizedDescription) }
                                guard let url else { throw StageError.unsupported }
                                // This URL expires when its provider callback returns.
                                return try copyFile(url, index: index, folder: workspace, allowedTypes: allowedTypes,
                                    fallbackExtension: type == .pdf ? "pdf" : (type == .movie ? "mov" : "jpg"),
                                    remainingBytes: remainingBytes, checkCancellation: operation.checkActive, progress: progress)
                            }
                        }
                    case .fileURL:
                        // Keep the provider's native URL and any security scope;
                        // rebuilding a file URL from bytes can discard that access.
                        return provider.loadObject(ofClass: NSURL.self) { value, error in
                            operation.receive {
                                if let error { throw StageError.provider(error.localizedDescription) }
                                guard let url = value as? URL, url.isFileURL else { throw StageError.unsupported }
                                let access = url.startAccessingSecurityScopedResource()
                                defer { if access { url.stopAccessingSecurityScopedResource() } }
                                return try copyFile(url, index: index, folder: workspace, allowedTypes: allowedTypes,
                                    remainingBytes: remainingBytes, checkCancellation: operation.checkActive, progress: progress)
                            }
                        }
                    }
                }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: workspace.appendingPathComponent(filename), to: folder.appendingPathComponent(filename))
                return filename
            } catch {
                try Task.checkCancellation()
                // Local storage/size failures must never silently save a smaller
                // alternative in place of the original the user selected.
                switch error {
                case is LinkPreview: throw StageError.unsupported
                case StageError.unsupported: continue
                case StageError.provider, ProviderOperation<String>.ProviderError.timedOut:
                    // An unsupported fallback must not hide a retryable failure.
                    lastError = error
                    continue
                default: throw error
                }
            }
        }
        throw lastError
    }

    /// What a whole share staged, and what it left out.
    struct BatchResult: Sendable {
        /// Staged originals, in share order, ready for the manifest.
        var filenames: [String] = []
        /// Attachments the share cannot keep, such as a link or a video under `.sheaf`.
        var skipped = 0
        /// Attachments over their own size limit, such as a PDF over 1 GB.
        var oversized = 0

        /// Why nothing of the share could be kept under `policy`, or nil when
        /// something was kept. A file left out for its size is always named,
        /// alone or after the kinds the share cannot keep, so a PDF over 1 GB
        /// shared beside a link is not passed over as something Sheaf does not take.
        func nothingKeptReason(for policy: Policy) -> String? {
            guard filenames.isEmpty else { return nil }
            var reasons: [String] = []
            if skipped > 0 || oversized == 0 { reasons.append(StageError.unsupported.message(for: policy)) }
            if oversized > 0 { reasons.append(StageError.tooLarge.message(for: policy)) }
            return reasons.joined(separator: " ")
        }
    }

    /// Stages every attachment of one share into `folder`. An attachment the
    /// policy cannot keep, or one over its own size limit, is left out and
    /// counted, and the rest of the share is kept. Anything else fails the
    /// whole share, including the whole-share limit (`batchTooLarge`).
    /// `willStage` runs before each attachment and `didStage` after it.
    @MainActor
    static func stageBatch(_ providers: [NSItemProvider], folder: URL, policy: Policy = .sheaf,
                           maximumBytes: Int64 = IntakeEnvelope.maximumBatchBytes,
                           payloadTimeout: Duration = .seconds(15), fileTimeout: Duration = .seconds(120),
                           willStage: (Int) -> Void = { _ in },
                           progress: @escaping @Sendable (Int, FileCopyProgress) -> Void = { _, _ in },
                           didStage: (Int, BatchResult) throws -> Void = { _, _ in }) async throws -> BatchResult {
        var result = BatchResult()
        var savedLinks = Set<String>()
        var total: Int64 = 0
        for (index, provider) in providers.enumerated() {
            try Task.checkCancellation()
            willStage(index)
            let staged: [String]
            if provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier),
                      !provider.registeredTypeIdentifiers.contains(UTType.text.identifier),
                      ![UTType.url, .pdf, .movie, .image, .fileURL, .plainText].contains(where: {
                          provider.hasItemConformingToTypeIdentifier($0.identifier)
                      }) {
                // Safari can attach an empty/invalid preprocessing result
                // alongside a perfectly usable ordinary URL attachment.
                staged = []
            } else {
                do {
                    staged = [try await stage(provider, index: index, folder: folder, remainingBytes: maximumBytes - total,
                        policy: policy, payloadTimeout: payloadTimeout, fileTimeout: fileTimeout) { update in
                        progress(index, update)
                    }]
                } catch StageError.unsupported {
                    // Leave this one out, count it, and keep the rest of the share.
                    result.skipped += 1
                    staged = []
                } catch StageError.tooLarge {
                    // Over its own limit, as a PDF over 1 GB: left out the same way.
                    // Nothing of it was copied. The whole-share limit still fails the share.
                    result.oversized += 1
                    staged = []
                }
            }
            for filename in staged {
                let url = folder.appendingPathComponent(filename)
                if url.pathExtension == "gatherlink" {
                    let address = try String(contentsOf: url, encoding: .utf8)
                    if !savedLinks.insert(address).inserted {
                        try FileManager.default.removeItem(at: url)
                        continue
                    }
                }
                let bytes = try IntakeValidation.attachmentSize(url)
                guard bytes <= maximumBytes - total else { throw IntakeEnvelope.IntakeError.batchTooLarge }
                total += bytes
                result.filenames.append(filename)
            }
            guard result.filenames.count <= IntakeEnvelope.maximumAttachments else { throw IntakeEnvelope.IntakeError.attachmentCount }
            try didStage(index, result)
        }
        return result
    }

    /// Under `.sheaf` only a PDF or an image is tried, as data or as a file URL.
    /// A web address offered beside a PDF never wins, a failed PDF is never
    /// replaced by its thumbnail, and an image offered beside a web address is
    /// that page's preview, so it is not taken.
    private static func sheafRepresentations(_ provider: NSItemProvider, hasFileURL: Bool, hasWebURL: Bool,
                                             textType: UTType?) -> [Representation] {
        var representations: [Representation] = []
        if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            representations.append(.file(.pdf))
        } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            guard !hasWebURL else { return [] }
            if let textType, !hasFileURL { representations.append(.linkProbe(textType)) }
            representations.append(.file(.image))
        }
        if hasFileURL { representations.append(.fileURL) }
        return representations
    }

    private static func decodeText(_ data: Data) -> String? {
        // Legacy providers can vend secure NSString or NSURL archives even
        // when the requested representation is public.url. Allow only these
        // classes, then validate the address before it can become a bookmark.
        if data.starts(with: Data("bplist00".utf8)) {
            guard let value = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSString.self, NSURL.self], from: data) else { return nil }
            if let url = value as? URL { return WebAddress.parse(url.absoluteString)?.absoluteString }
            return value as? String
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        let bytes = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        return String(data: bytes, encoding: .utf8)
    }

    private static func stageText(_ text: String, linksOnly: Bool, index: Int, folder: URL,
                                  remainingBytes: Int64, checkCancellation: () throws -> Void) throws -> String {
        let webURL = WebAddress.parse(text)
        guard !linksOnly || webURL != nil else { throw StageError.unsupported }
        // A complete URL-only text share is a bookmark. Prose containing a URL
        // remains exact shared text rather than silently losing its context.
        let original = webURL?.absoluteString ?? text
        let host = webURL?.host ?? "Saved link"
        let name = webURL == nil ? "\(index)-Shared text.txt" : "\(index)-\(String(host.prefix(120))).gatherlink"
        guard original.utf8.count <= remainingBytes else { throw IntakeEnvelope.IntakeError.batchTooLarge }
        try checkCancellation()
        try writeOriginal(original, to: folder.appendingPathComponent(name))
        try checkCancellation()
        return name
    }

    private static func writeOriginal(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private static func copyFile(_ url: URL, index: Int, folder: URL, allowedTypes: [UTType], fallbackExtension: String? = nil,
                                 remainingBytes: Int64, checkCancellation: () throws -> Void,
                                 progress: (FileCopyProgress) -> Void) throws -> String {
        guard url.isFileURL else { throw StageError.unsupported }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else { throw StageError.unsupported }
        let ext = url.pathExtension.isEmpty ? (fallbackExtension ?? "") : url.pathExtension
        guard let type = UTType(filenameExtension: ext), allowedTypes.contains(where: { type.conforms(to: $0) }) else {
            throw StageError.unsupported
        }
        let kind: DocumentKind
        if type.conforms(to: .pdf) { kind = .pdf }
        else if type.conforms(to: .movie) { kind = .video }
        else if type.conforms(to: .image) { kind = .image }
        else { kind = .text }
        let maximumBytes = DocumentLimits.maximumBytes(for: kind)
        guard Int64(values.fileSize ?? 0) <= maximumBytes else { throw StageError.tooLarge }
        guard Int64(values.fileSize ?? 0) <= remainingBytes else { throw IntakeEnvelope.IntakeError.batchTooLarge }
        let stem = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        // Named by the manifest's own rule, so no name fails the whole share: joiners
        // stay, other control and format characters go, and a long name is cut to fit.
        let filename = IntakeEnvelope.attachmentFilename(index: index, stem: stem, pathExtension: ext)
        _ = try VerifiedFileCopy.copy(from: url, to: folder.appendingPathComponent(filename),
            maximumBytes: min(maximumBytes, remainingBytes), checkCancellation: checkCancellation, progress: progress)
        return filename
    }

    enum StageError: LocalizedError {
        case unsupported, tooLarge, provider(String)
        var errorDescription: String? {
            switch self {
            case .unsupported: "Share a PDF, image, video, plain-text file, text, or web link."
            case .tooLarge: DocumentLimits.sizeMessage
            case .provider(let message): message
            }
        }

        /// The wording a share shows under `policy`. Sheaf takes no videos or
        /// text files, so its size limit names PDFs and images only.
        func message(for policy: Policy) -> String {
            switch (self, policy) {
            case (.tooLarge, .sheaf): "Sheaf can add PDFs up to 1 GB and images up to 100 MB."
            case (.unsupported, .sheaf): "Sheaf keeps PDFs and images only."
            default: errorDescription ?? DocumentLimits.sizeMessage
            }
        }
    }
}
