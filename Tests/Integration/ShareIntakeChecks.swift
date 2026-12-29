import Foundation
import SheafCore
import UniformTypeIdentifiers
import Synchronization

@MainActor
enum ShareIntakeChecks {
    private struct Failure: Error { let message: String }
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(message: message) }
    }

    private static func provider(_ data: Data, type: UTType) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { completion in
            completion(data, nil)
            return Progress(totalUnitCount: 1)
        }
        return provider
    }

    static func run(root: URL) async throws {
        let folder = root.appendingPathComponent("ShareIntakeChecks", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var sequence = 0
        func stage(_ provider: NSItemProvider, bytes: Int64 = IntakeEnvelope.maximumBatchBytes,
                   timeout: Duration = .seconds(5)) async throws -> URL {
            sequence += 1
            let name = try await SharedAttachmentStager.stage(provider, index: sequence, folder: folder,
                remainingBytes: bytes, payloadTimeout: timeout)
            return folder.appendingPathComponent(name)
        }
        func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

        let address = "https://example.org/article?source=browser#reading"
        let nativeURL = NSItemProvider(item: URL(string: address)! as NSURL, typeIdentifier: UTType.url.identifier)
        let nativeResult = try await stage(nativeURL)
        try require(nativeResult.pathExtension == "gatherlink" && text(nativeResult) == address,
                    "A browser NSURL did not become an exact offline bookmark")

        let nativeString = NSItemProvider(item: address as NSString, typeIdentifier: UTType.url.identifier)
        let stringResult = try await stage(nativeString)
        try require(stringResult.pathExtension == "gatherlink" && text(stringResult) == address,
                    "A browser string URL did not become a bookmark")

        let previewLoaded = Mutex(false)
        let browser = provider(Data(address.utf8), type: .url)
        browser.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
            previewLoaded.withLock { $0 = true }
            completion(Data("preview bytes".utf8), nil)
            return Progress(totalUnitCount: 1)
        }
        browser.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            previewLoaded.withLock { $0 = true }
            completion(Data("file:///unavailable-preview.html".utf8), nil)
            return Progress(totalUnitCount: 1)
        }
        let browserResult = try await stage(browser)
        try require(browserResult.pathExtension == "gatherlink" && text(browserResult) == address && !previewLoaded.withLock { $0 },
                    "An image or file preview swallowed the browser URL")

        let xAddress = "https://x.com/example/status/123456?s=20"
        let nativePost = try await stage(NSItemProvider(object: URL(string: xAddress)! as NSURL))
        try require(nativePost.pathExtension == "gatherlink" && text(nativePost) == xAddress,
                    "A native post URL object did not preserve the exact bookmark address")
        let genericText = try await stage(provider(Data(xAddress.utf8), type: .text))
        try require(genericText.pathExtension == "gatherlink" && text(genericText) == xAddress,
                    "A post link registered as public.text was rejected")
        let archivedPost = try NSKeyedArchiver.archivedData(withRootObject: URL(string: xAddress)! as NSURL,
                                                         requiringSecureCoding: true)
        let archivedResult = try await stage(provider(archivedPost, type: .url))
        try require(archivedResult.pathExtension == "gatherlink" && text(archivedResult) == xAddress,
                    "A secure NSURL archive was rejected instead of saved as a bookmark")
        let archivedText = try NSKeyedArchiver.archivedData(withRootObject: xAddress as NSString, requiringSecureCoding: true)
        let archivedTextResult = try await stage(provider(archivedText, type: .url))
        try require(archivedTextResult.pathExtension == "gatherlink" && text(archivedTextResult) == xAddress,
                    "Supporting NSURL archives broke existing NSString archives")
        let textResult = try await stage(provider(Data((" \n" + xAddress + "\n").utf8), type: .plainText))
        try require(textResult.pathExtension == "gatherlink" && text(textResult) == xAddress,
                    "A URL-only text share did not become an X bookmark")
        let textWithPreview = provider(Data(xAddress.utf8), type: .plainText)
        textWithPreview.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
            previewLoaded.withLock { $0 = true }
            completion(Data("preview bytes".utf8), nil)
            return Progress(totalUnitCount: 1)
        }
        let textPreviewResult = try await stage(textWithPreview)
        try require(textPreviewResult.pathExtension == "gatherlink" && text(textPreviewResult) == xAddress && !previewLoaded.withLock { $0 },
                    "An image preview swallowed a URL-only text share")
        let utf16Result = try await stage(provider(address.data(using: .utf16)!, type: .plainText))
        try require(utf16Result.pathExtension == "gatherlink" && text(utf16Result) == address,
                    "A UTF-16 text URL was not decoded")

        let prose = "My title and context\n" + address + "\nKeep this exact quotation."
        let proseResult = try await stage(provider(Data(prose.utf8), type: .plainText))
        try require(proseResult.pathExtension == "txt" && text(proseResult) == prose,
                    "Extracting a URL discarded the surrounding shared text")
        let genericProseResult = try await stage(provider(Data(prose.utf8), type: .text))
        try require(genericProseResult.pathExtension == "txt" && text(genericProseResult) == prose,
                    "Generic shared text lost its surrounding quotation")
        do {
            _ = try await stage(provider(Data("<p>Not plain shared text</p>".utf8), type: .html))
            throw Failure(message: "Accepting public.text also accepted raw HTML as plain text")
        } catch SharedAttachmentStager.StageError.unsupported { }

        let photoBytes = Data("Synthetic image original".utf8)
        let photo = provider(photoBytes, type: .png)
        photo.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { completion in
            completion(Data("My photo caption".utf8), nil)
            return Progress(totalUnitCount: 1)
        }
        let photoResult = try await stage(photo)
        try require(photoResult.pathExtension != "txt" && Data(contentsOf: photoResult) == photoBytes,
                    "A shared photo's caption replaced its original")
        let brokenPhoto = provider(Data("A caption cannot replace the unavailable original".utf8), type: .plainText)
        brokenPhoto.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
            completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1000))
            return Progress(totalUnitCount: 1)
        }
        do {
            _ = try await stage(brokenPhoto)
            throw Failure(message: "A failed photo share reported success after saving only its caption")
        } catch SharedAttachmentStager.StageError.provider { }

        let fallback = provider(Data(xAddress.utf8), type: .plainText)
        fallback.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
            completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1000))
            return Progress(totalUnitCount: 1)
        }
        let fallbackResult = try await stage(fallback)
        try require(fallbackResult.pathExtension == "gatherlink" && text(fallbackResult) == xAddress,
                    "A broken URL representation prevented the text alternative from saving")

        let stalledProgress = Progress(totalUnitCount: 1)
        let stalled = provider(Data(address.utf8), type: .plainText)
        stalled.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { _ in stalledProgress }
        let stalledResult = try await stage(stalled, timeout: .milliseconds(20))
        try require(stalledResult.pathExtension == "gatherlink" && text(stalledResult) == address && stalledProgress.isCancelled,
                    "A stalled URL representation did not cancel and fall back")

        for unsafe in ["file:///etc/passwd", "javascript:alert(1)", "https://user:password@example.org/"] {
            do {
                _ = try await stage(provider(Data(unsafe.utf8), type: .url))
                throw Failure(message: "An unsafe URL representation became a bookmark")
            } catch SharedAttachmentStager.StageError.unsupported { }
            let archived = try NSKeyedArchiver.archivedData(withRootObject: URL(string: unsafe)! as NSURL, requiringSecureCoding: true)
            do {
                _ = try await stage(provider(archived, type: .url))
                throw Failure(message: "An unsafe archived NSURL became a bookmark")
            } catch SharedAttachmentStager.StageError.unsupported { }
        }

        let localFile = folder.appendingPathComponent("Original.txt")
        try Data(address.utf8).write(to: localFile)
        let fileProvider = NSItemProvider(item: localFile as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let fileResult = try await stage(fileProvider)
        try require(fileResult.pathExtension == "txt" && text(fileResult) == address,
                    "A text file containing a URL was replaced by a bookmark")
        let modernFileResult = try await stage(NSItemProvider(object: localFile as NSURL))
        try require(modernFileResult.pathExtension == "txt" && text(modernFileResult) == address,
                    "A modern file URL provider lost its exact original")

        do {
            _ = try await stage(provider(Data(address.utf8), type: .url), bytes: 4)
            throw Failure(message: "A shared URL bypassed the aggregate byte budget")
        } catch IntakeEnvelope.IntakeError.batchTooLarge { }

        let cancelledProgress = Progress(totalUnitCount: 1)
        let started = Mutex(false)
        let fallbackLoaded = Mutex(false)
        let cancelled = NSItemProvider()
        cancelled.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { _ in
            started.withLock { $0 = true }
            return cancelledProgress
        }
        cancelled.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { completion in
            fallbackLoaded.withLock { $0 = true }
            completion(Data(address.utf8), nil)
            return Progress(totalUnitCount: 1)
        }
        let task = Task { try await SharedAttachmentStager.stage(cancelled, index: 99, folder: folder,
            remainingBytes: IntakeEnvelope.maximumBatchBytes) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !started.withLock({ $0 }) && ContinuousClock.now < deadline { await Task.yield() }
        task.cancel()
        do { _ = try await task.value; throw Failure(message: "A cancelled share published an attachment") }
        catch is CancellationError { }
        try require(started.withLock { $0 } && cancelledProgress.isCancelled && !fallbackLoaded.withLock { $0 },
                    "Cancellation did not cancel the provider or improperly started a fallback")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try require(!names.contains(where: { $0.hasPrefix(".provider-") || $0.hasPrefix("99-") }),
                    "A failed/cancelled representation retained staging or published bytes")
        print("PASS: native/archived post URLs, generic text, browser URL/string/data, URL-first selection, text/UTF-16 bookmarks, prose/file preservation, fallback, deadlines, unsafe URLs, byte limits and cancellation")
        try await verifySheafPolicy(root: root)
        try await verifyOversizedShare(root: root)
        try await verifyNothingKeptReason(root: root)
        try await verifyNamesTheManifestAccepts(root: root)
        try await verifyInboxBoundaries(root: root)
        try verifyUnstableCopy(root: root)
    }

    private static func verifyUnstableCopy(root: URL) throws {
        let source = root.appendingPathComponent("Growing.pdf")
        let partial = root.appendingPathComponent("Partial.pdf")
        let short = root.appendingPathComponent("Short.pdf")
        let original = Data("Synthetic first part".utf8)
        try original.write(to: source)
        let writer = try FileHandle(forWritingTo: source)
        defer { try? writer.close() }
        try writer.seekToEnd()
        do {
            _ = try VerifiedFileCopy.copy(from: source, to: partial, maximumBytes: 1_024,
                write: { output, data in
                    try output.write(contentsOf: data)
                    if data == original { try writer.write(contentsOf: Data("Unexpected additional bytes".utf8)) }
                })
            throw Failure(message: "A changing source was reported as copied")
        } catch VerifiedFileCopy.CopyError.sourceChanged {}
        try require(try Data(contentsOf: partial) == original, "The copy grew beyond its initial space budget")
        do {
            _ = try VerifiedFileCopy.copy(from: source, to: short, maximumBytes: 1_024, write: { _, _ in })
            throw Failure(message: "A short write was reported as a complete attachment")
        } catch let error as POSIXError where error.code == .EIO {}
        print("PASS: attachment copies stop at the initial size and reject source growth and short writes")
    }

    private static func verifyInboxBoundaries(root: URL) async throws {
        let files = FileManager.default
        let inbox = root.appendingPathComponent("PrivateInbox", isDirectory: true)
        let queue = IntakeQueue(root: inbox)
        let id = UUID()
        let first = try IntakeValidation.createStagingDirectory(in: inbox, id: id)
        let scan = root.appendingPathComponent("Finished.pdf")
        let original = Data("%PDF-1.4\n% Synthetic scan\n%%EOF\n".utf8)
        try original.write(to: scan)
        try original.write(to: first.appendingPathComponent("0-Existing.pdf"))
        do {
            _ = try IntakeValidation.createStagingDirectory(in: inbox, id: id)
            throw Failure(message: "A second writer took ownership of an existing staging folder")
        } catch CocoaError.fileWriteFileExists {}

        // Reading from partway through a regular file simulates an incomplete read.
        // This must propagate as a retryable I/O error, not invalid metadata.
        let handle = try FileHandle(forReadingFrom: scan)
        defer { try? handle.close() }
        try handle.seek(toOffset: 1)
        do {
            _ = try IntakeValidation.readData(from: handle, maximumBytes: original.count)
            throw Failure(message: "A partial manifest reached the decoder")
        } catch let error as POSIXError where error.code == .EIO {}
        try require(try IntakeValidation.readData(scan, maximumBytes: original.count) == original,
                    "Retrying a complete read at the exact limit changed its bytes")

        let directory = root.appendingPathComponent("NotAScan.pdf", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            _ = try await queue.enqueue(file: directory, name: "Scan")
            throw Failure(message: "An intake copy accepted a directory as a scan")
        } catch IntakeValidation.ValidationError.unsafeFile {}
        let batch = try await queue.enqueue(file: scan, name: "Scan")
        let saved = root.appendingPathComponent("SavedInbox", isDirectory: true)
        try files.moveItem(at: inbox, to: saved)
        try files.createSymbolicLink(at: inbox, withDestinationURL: saved)
        do {
            _ = try await queue.batchForImport(batch)
            throw Failure(message: "A batch was read or quarantined through a redirected inbox")
        } catch IntakeValidation.ValidationError.unsafeFile {}
        do {
            try await queue.acknowledge(batch)
            throw Failure(message: "A batch was removed through a redirected inbox")
        } catch IntakeValidation.ValidationError.unsafeFile {}
        do {
            _ = try IntakeValidation.createStagingDirectory(in: inbox, id: UUID())
            throw Failure(message: "The share extension staged through a redirected inbox")
        } catch IntakeValidation.ValidationError.unsafeFile {}
        try require(try Set(files.contentsOfDirectory(atPath: saved.path)) == [first.lastPathComponent, batch.lastPathComponent]
                    && Data(contentsOf: saved.appendingPathComponent(first.lastPathComponent + "/0-Existing.pdf")) == original
                    && Data(contentsOf: saved.appendingPathComponent(batch.lastPathComponent + "/0-Scan.pdf")) == original,
                    "Failed staging, validation or acknowledgement changed an existing share")
        print("PASS: exclusive intake staging, retryable partial reads, regular scans and redirected inbox refusal")
    }

    /// Each staged PDF is named so its manifest accepts it, and the whole share
    /// is kept. A zero-width non-joiner or joiner stays, since a Persian word or
    /// an emoji needs it; a direction override goes; and a long name loses whole
    /// Characters from its end until it fits in 255 UTF-8 bytes with its position
    /// and extension. A scan kept in the inbox is named by the same rule.
    private static func verifyNamesTheManifestAccepts(root: URL) async throws {
        let sources = root.appendingPathComponent("SheafNameSources", isDirectory: true)
        let inbox = root.appendingPathComponent("SheafNameInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sources) }
        let pdfBytes = Data("%PDF-1.4\n% Synthetic shared name\n%%EOF\n".utf8)
        func pdf(_ stem: String) throws -> NSItemProvider {
            let url = sources.appendingPathComponent(stem + ".pdf")
            try pdfBytes.write(to: url)
            return NSItemProvider(object: url as NSURL)
        }
        // Control and format characters are mostly invisible, so a message spells them out.
        func shown(_ name: String) -> String {
            "“" + name.unicodeScalars.map { scalar in
                [.control, .format].contains(scalar.properties.generalCategory)
                    ? "\\u{\(String(scalar.value, radix: 16, uppercase: true))}" : String(scalar)
            }.joined() + "”"
        }
        // Stages one share as the share extension does, writes its manifest, and
        // returns the filenames IntakeValidation.read accepted from it.
        func share(_ stems: [String]) async throws -> [String] {
            let id = UUID(), staging = inbox.appendingPathComponent("." + id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            let staged = try await SharedAttachmentStager.stageBatch(try stems.map(pdf), folder: staging,
                                                                     policy: .sheaf, payloadTimeout: .seconds(5))
            try require(staged.filenames.count == stems.count && staged.skipped == 0 && staged.oversized == 0,
                        "Not every PDF of the share was staged: \(staged)")
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: staged.filenames))
                .write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
            do {
                return try IntakeValidation.read(folder: staging, expectedID: id).envelope.filenames
            } catch {
                let refused = staged.filenames.filter { (try? IntakeEnvelope(context: "", filenames: [$0]).validatedFilenames()) == nil }
                throw Failure(message: "The share was refused (\(error.localizedDescription)) for "
                              + refused.map { "\(shown($0)), \($0.utf8.count) bytes" }.joined(separator: "; "))
            }
        }
        func same(_ name: String, _ expected: String) -> Bool { name.unicodeScalars.elementsEqual(expected.unicodeScalars) }

        // "Annual reports" in Persian, where the non-joiner keeps "ها" from joining the
        // word before it; a family emoji joined by zero-width joiners; and 120 CJK
        // Characters, the 83rd with a variation selector, which a cut by bytes or
        // scalars would split from its ideograph.
        let persian = "گزارش\u{200C}های سالانه"
        let family = "Trip 👩\u{200D}👩\u{200D}👧"
        let cjk = String(repeating: "漢", count: 82) + "葛\u{E0100}" + String(repeating: "字", count: 37)
        let names = try await share([persian, family, cjk])
        try require(names.count == 3 && same(names[0], "0-" + persian + ".pdf") && same(names[1], "1-" + family + ".pdf"),
                    "The Persian or emoji name changed: " + names.map(shown).joined(separator: ", "))
        try require(names[2].utf8.count <= 255 && same(names[2], "2-" + String(cjk.prefix(82)) + ".pdf"),
                    "The CJK name was not cut on a Character boundary to fit 255 bytes: \(names[2].utf8.count) bytes, \(shown(names[2]))")

        // A right-to-left override is dropped, so the name reads as it is.
        let overridden = try await share(["Invoice \u{202E}2026"])
        try require(overridden.count == 1 && same(overridden[0], "0-Invoice 2026.pdf"),
                    "The right-to-left override was not dropped: " + overridden.map(shown).joined(separator: ", "))

        // A scan kept in the inbox keeps its joiners and loses its isolates, and a
        // long name is cut the same way.
        let scan = sources.appendingPathComponent("Scan.pdf")
        try pdfBytes.write(to: scan)
        let queue = IntakeQueue(root: inbox.appendingPathComponent("Kept", isDirectory: true))
        for (name, expected) in [("Scan \u{2067}گزارش\u{200C}ها\u{2069}", "0-Scan گزارش\u{200C}ها.pdf"),
                                 (cjk, "0-" + String(cjk.prefix(82)) + ".pdf")] {
            let kept = try await queue.validate(try await queue.enqueue(file: scan, name: name)).envelope.filenames
            try require(kept.count == 1 && same(kept[0], expected),
                        "A kept scan named \(shown(name)) was kept as \(kept.map(shown).joined(separator: ", ")), not \(shown(expected))")
        }
        print("PASS: Share to Sheaf names PDFs the manifest accepts: Persian non-joiners and emoji joiners kept, a right-to-left override dropped, a 120-Character CJK name cut on a Character boundary to 255 bytes; kept scans follow the same rule")
    }

    /// One PDF over its 1 GB limit is left out and counted; the rest of the
    /// share is kept. The 2 GiB whole-share limit still fails the share.
    private static func verifyOversizedShare(root: URL) async throws {
        let folder = root.appendingPathComponent("SheafOversizedShare", isDirectory: true)
        let sources = root.appendingPathComponent("SheafOversizedSources", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sources) }
        func pdf(_ name: String) throws -> NSItemProvider {
            let url = sources.appendingPathComponent(name + ".pdf")
            try Data("%PDF-1.4\n% Synthetic \(name)\n%%EOF\n".utf8).write(to: url)
            return NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
        }
        // Sparse: the size is checked before anything is copied, so no gigabyte is written.
        let huge = sources.appendingPathComponent("Huge.pdf")
        try require(FileManager.default.createFile(atPath: huge.path, contents: nil), "The sparse PDF could not be made")
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(DocumentLimits.maximumPDFBytes) + 1)
        try handle.close()
        let providers = [try pdf("One"), try pdf("Two"),
                         NSItemProvider(item: huge as NSURL, typeIdentifier: UTType.fileURL.identifier),
                         try pdf("Three"), try pdf("Four")]
        let result: SharedAttachmentStager.BatchResult
        do {
            result = try await SharedAttachmentStager.stageBatch(providers, folder: folder, policy: .sheaf, payloadTimeout: .seconds(5))
        } catch {
            throw Failure(message: "One oversized PDF failed the whole share: \(error.localizedDescription)")
        }
        try require(result.filenames.count == 4 && result.oversized == 1 && result.skipped == 0,
                    "The share did not keep four PDFs and count one oversized: \(result)")
        try require(!result.filenames.contains(where: { $0.contains("Huge") }), "The oversized PDF was staged")
        let staged = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try require(Set(staged) == Set(result.filenames), "Staging left something behind: \(staged.sorted())")

        let whole = root.appendingPathComponent("SheafWholeShareLimit", isDirectory: true)
        try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: true)
        do {
            _ = try await SharedAttachmentStager.stageBatch([try pdf("Five"), try pdf("Six")], folder: whole,
                policy: .sheaf, maximumBytes: 60, payloadTimeout: .seconds(5))
            throw Failure(message: "A share over the whole-share limit was kept")
        } catch IntakeEnvelope.IntakeError.batchTooLarge { }
        let sheafSize = SharedAttachmentStager.StageError.tooLarge.message(for: .sheaf)
        try require(sheafSize.contains("PDF") && !sheafSize.contains("video") && !sheafSize.contains("text file")
                    && SharedAttachmentStager.StageError.tooLarge.message(for: .gather) == DocumentLimits.sizeMessage,
                    "The Sheaf size wording names files Sheaf does not take, or the earlier wording changed: \(sheafSize)")
        print("PASS: Share to Sheaf counts what it leaves out: an oversized PDF is left out and the rest are kept; the 2 GiB whole-share limit still fails the share")
    }

    /// What the share sheet says when nothing of a share could be kept. The
    /// share extension shows `BatchResult.nothingKeptReason` as it is, so each
    /// combination is staged here and its sentence read: a file left out for
    /// its size is named even when something Sheaf does not take sits beside it.
    private static func verifyNothingKeptReason(root: URL) async throws {
        let sources = root.appendingPathComponent("SheafNothingKeptSources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sources) }
        func file(_ name: String, _ text: String) throws -> URL {
            let url = sources.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
        // Sparse: the size is checked before anything is copied, so no gigabyte is written.
        func sparse(_ name: String, bytes: Int64) throws -> NSItemProvider {
            let url = sources.appendingPathComponent(name)
            try require(FileManager.default.createFile(atPath: url.path, contents: nil), "The sparse file \(name) could not be made")
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(bytes))
            try handle.close()
            return NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
        }
        let hugePDF = try sparse("Huge.pdf", bytes: DocumentLimits.maximumPDFBytes + 1)
        let hugeImage = try sparse("Huge.tiff", bytes: DocumentLimits.maximumBytes(for: .image) + 1)
        let smallPDF = NSItemProvider(item: try file("Small.pdf", "%PDF-1.4\n% Synthetic Small\n%%EOF\n") as NSURL,
                                      typeIdentifier: UTType.fileURL.identifier)
        let link = NSItemProvider(object: URL(string: "https://example.org/synthetic-report")! as NSURL)
        let movie = NSItemProvider(object: try file("Clip.mov", "Synthetic movie") as NSURL)

        var sequence = 0
        func staged(_ providers: [NSItemProvider]) async throws -> SharedAttachmentStager.BatchResult {
            sequence += 1
            let folder = root.appendingPathComponent("SheafNothingKept-\(sequence)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await SharedAttachmentStager.stageBatch(providers, folder: folder, policy: .sheaf, payloadTimeout: .seconds(5))
        }
        func expect(_ share: String, _ providers: [NSItemProvider], skipped: Int, oversized: Int, says expected: String) async throws {
            let result = try await staged(providers)
            try require(result.filenames.isEmpty && result.skipped == skipped && result.oversized == oversized,
                        "\(share) was not staged as nothing kept, \(skipped) not taken and \(oversized) too large: \(result)")
            let reason = result.nothingKeptReason(for: .sheaf)
            try require(reason == expected, "\(share): the share sheet would say \"\(reason ?? "nil")\", not \"\(expected)\"")
        }
        let notTaken = "Sheaf keeps PDFs and images only."
        let tooLarge = "Sheaf can add PDFs up to 1 GB and images up to 100 MB."
        try await expect("A PDF over 1 GB alone", [hugePDF], skipped: 0, oversized: 1, says: tooLarge)
        try await expect("An image over 100 MB alone", [hugeImage], skipped: 0, oversized: 1, says: tooLarge)
        try await expect("A link alone", [link], skipped: 1, oversized: 0, says: notTaken)
        try await expect("A link and a video", [link, movie], skipped: 2, oversized: 0, says: notTaken)
        try await expect("A PDF over 1 GB beside a link", [hugePDF, link], skipped: 1, oversized: 1, says: notTaken + " " + tooLarge)
        try await expect("A video beside a PDF over 1 GB", [movie, hugePDF], skipped: 1, oversized: 1, says: notTaken + " " + tooLarge)
        try await expect("An image over 100 MB beside a link", [hugeImage, link], skipped: 1, oversized: 1, says: notTaken + " " + tooLarge)

        // A share with nothing to stage and nothing counted keeps the sentence it had.
        let empty = SharedAttachmentStager.BatchResult().nothingKeptReason(for: .sheaf)
        try require(empty == notTaken, "A share with nothing staged or counted would say \"\(empty ?? "nil")\"")
        // A share that kept something does not fail, whatever it left out.
        let kept = try await staged([smallPDF, hugePDF, link])
        try require(kept.filenames.count == 1 && kept.skipped == 1 && kept.oversized == 1 && kept.nothingKeptReason(for: .sheaf) == nil,
                    "A share that kept a PDF was given a reason for keeping nothing: \(kept) \(kept.nothingKeptReason(for: .sheaf) ?? "nil")")
        print("PASS: a share with nothing kept says why: only too large, only not a PDF or an image, or both; a share that kept something gets no such reason")
    }

    /// Share to Sheaf keeps PDFs and images only: a PDF wins over a web address
    /// offered beside it, and links, text, movies and link previews are refused
    /// before anything is copied.
    private static func verifySheafPolicy(root: URL) async throws {
        let folder = root.appendingPathComponent("SheafShareChecks", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var sequence = 0
        func stage(_ provider: NSItemProvider) async throws -> URL {
            sequence += 1
            let name = try await SharedAttachmentStager.stage(provider, index: sequence, folder: folder,
                remainingBytes: IntakeEnvelope.maximumBatchBytes, policy: .sheaf, payloadTimeout: .seconds(5))
            return folder.appendingPathComponent(name)
        }
        func refused(_ provider: NSItemProvider, _ message: String) async throws {
            do {
                _ = try await stage(provider)
                throw Failure(message: message)
            } catch SharedAttachmentStager.StageError.unsupported { }
        }
        func dataProvider(_ entries: [(UTType, Data)], onLoad: @escaping @Sendable () -> Void = {}) -> NSItemProvider {
            let provider = NSItemProvider()
            for (type, data) in entries {
                provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { completion in
                    onLoad()
                    completion(data, nil)
                    return Progress(totalUnitCount: 1)
                }
            }
            return provider
        }

        let address = "https://example.org/synthetic-report"
        let pdfBytes = Data("%PDF-1.4\n% Synthetic Sheaf share check\n%%EOF\n".utf8)
        let linkLoaded = Mutex(false)
        let pdfAndLink = NSItemProvider()
        pdfAndLink.registerObject(URL(string: address)! as NSURL, visibility: .all)
        pdfAndLink.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
            linkLoaded.withLock { $0 = true }
            completion(Data(address.utf8), nil)
            return Progress(totalUnitCount: 1)
        }
        pdfAndLink.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { completion in
            completion(pdfBytes, nil)
            return Progress(totalUnitCount: 1)
        }
        try require(pdfAndLink.canLoadObject(ofClass: NSURL.self), "The synthetic PDF share did not offer its web address")
        let pdfResult = try await stage(pdfAndLink)
        try require(pdfResult.pathExtension == "pdf" && Data(contentsOf: pdfResult) == pdfBytes && !linkLoaded.withLock { $0 },
                    "A web address offered beside a PDF was staged instead of the PDF")

        let photoBytes = Data("Synthetic image original".utf8)
        let photo = dataProvider([(.png, photoBytes), (.plainText, Data("My photo caption".utf8))])
        let photoResult = try await stage(photo)
        try require(UTType(filenameExtension: photoResult.pathExtension)?.conforms(to: .image) == true
                    && Data(contentsOf: photoResult) == photoBytes, "A shared photo with a caption was not staged as the image")
        // Truncating an oversized caption to the probe limit would mistake its
        // URL prefix for the entire text and discard the image as a preview.
        let caption = root.appendingPathComponent("LargeCaption.txt")
        try Data((address + String(repeating: " ", count: 65_536) + "more text").utf8).write(to: caption)
        let captioned = dataProvider([(.png, photoBytes)])
        captioned.registerFileRepresentation(forTypeIdentifier: UTType.plainText.identifier, fileOptions: [],
                                            visibility: .all) { completion in
            completion(caption, false, nil)
            return Progress(totalUnitCount: 1)
        }
        let captionedResult = try await stage(captioned)
        try require(try Data(contentsOf: captionedResult) == photoBytes,
                    "A caption larger than the probe limit hid the original image")

        let movieLoaded = Mutex(false)
        try await refused(NSItemProvider(object: URL(string: address)! as NSURL), "A link-only share was staged under Sheaf")
        try await refused(dataProvider([(.url, Data(address.utf8))]), "A link given as data was staged under Sheaf")
        try await refused(dataProvider([(.plainText, Data("Synthetic shared prose".utf8))]), "A text-only share was staged under Sheaf")
        try await refused(dataProvider([(.text, Data(address.utf8))]), "A generic text link was staged under Sheaf")
        try await refused(dataProvider([(.mpeg4Movie, Data("Synthetic movie".utf8))]) { movieLoaded.withLock { $0 = true } },
                          "A movie share was staged under Sheaf")
        try require(!movieLoaded.withLock { $0 }, "Sheaf copied a movie it cannot keep")
        let previewLoaded = Mutex(false)
        try await refused(dataProvider([(.url, Data(address.utf8)), (.png, Data("preview bytes".utf8)),
                                        (.fileURL, Data("file:///unavailable-preview.html".utf8))]) { previewLoaded.withLock { $0 = true } },
                          "A browser link's preview image was staged under Sheaf")
        try require(!previewLoaded.withLock { $0 }, "Sheaf loaded a browser link or its preview")
        let textPreviewLoaded = Mutex(false)
        let textPreview = dataProvider([(.plainText, Data(address.utf8))])
        textPreview.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
            textPreviewLoaded.withLock { $0 = true }
            completion(Data("preview bytes".utf8), nil)
            return Progress(totalUnitCount: 1)
        }
        try await refused(textPreview, "A URL-only text share's preview image was staged under Sheaf")
        try require(!textPreviewLoaded.withLock { $0 }, "Sheaf copied the preview of a URL-only text share")

        let sources = root.appendingPathComponent("SheafShareSources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let textFile = sources.appendingPathComponent("Original.txt")
        try Data(address.utf8).write(to: textFile)
        try await refused(NSItemProvider(item: textFile as NSURL, typeIdentifier: UTType.fileURL.identifier),
                          "A text file URL was staged under Sheaf")
        let movieFile = sources.appendingPathComponent("Clip.mov")
        try Data("Synthetic movie".utf8).write(to: movieFile)
        try await refused(NSItemProvider(object: movieFile as NSURL), "A movie file URL was staged under Sheaf")

        let previewFile = sources.appendingPathComponent("Preview.png")
        try photoBytes.write(to: previewFile)
        let unavailablePDF = NSItemProvider(object: previewFile as NSURL)
        unavailablePDF.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { completion in
            completion(nil, NSError(domain: NSItemProvider.errorDomain, code: -1000))
            return Progress(totalUnitCount: 1)
        }
        do {
            _ = try await stage(unavailablePDF)
            throw Failure(message: "A failed PDF was replaced by its image preview from a file URL")
        } catch SharedAttachmentStager.StageError.provider {}

        let pdfFile = sources.appendingPathComponent("Synthetic Report.pdf")
        try pdfBytes.write(to: pdfFile)
        let filePDFs: [(String, NSItemProvider?)] = [
            ("file-URL item", NSItemProvider(item: pdfFile as NSURL, typeIdentifier: UTType.fileURL.identifier)),
            ("file URL object", NSItemProvider(object: pdfFile as NSURL)),
            ("file contents", NSItemProvider(contentsOf: pdfFile))
        ]
        for (form, filePDF) in filePDFs {
            guard let filePDF else { throw Failure(message: "The synthetic \(form) provider could not be made") }
            let result = try await stage(filePDF)
            try require(result.pathExtension == "pdf" && Data(contentsOf: result) == pdfBytes,
                        "A PDF shared as a \(form) was not staged with its exact bytes")
        }

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try require(names.count == 6 && names.allSatisfy({ name in
            let ext = (name as NSString).pathExtension
            return UTType(filenameExtension: ext).map { $0.conforms(to: .pdf) || $0.conforms(to: .image) } == true
        }), "Share to Sheaf left a link, text, movie or unpublished staging behind: \(names.sorted())")
        print("PASS: Share to Sheaf stages the PDF or image and nothing else: PDF over web address, exact bytes, file URLs, captioned photo; links, text, movies and link previews refused before copying")
    }

}

#if SHARE_INTAKE_CHECK_MAIN
@main
struct ShareIntakeCheckMain {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GatherShareChecks-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try await ShareIntakeChecks.run(root: root)
    }
}
#endif
