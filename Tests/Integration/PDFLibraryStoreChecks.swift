import Foundation
import CoreGraphics
import SwiftData
import CoreSpotlight
import Synchronization
import SheafCore

/// Frozen PDF schema from build 35, before the optional passage data existed.
/// Opening a store created with this model exercises SwiftData's migration.
private enum LibraryBeforePassages {
    @Model final class PDFRecord {
        @Attribute(.unique) var id: UUID
        var relativePath: String
        var sha256: String
        var byteCount: Int64
        var fileModifiedAt: Date?
        var addedAt: Date
        var title: String
        var titleIsCustom: Bool
        var context: String
        var tags: [String]
        var collectionIDs: [UUID]
        var hiddenAt: Date?
        var missingSince: Date?
        var processingStateRawValue: String
        var processingMessage: String?
        var textRevision: String?
        var insightsData: Data?
        var insightsVersion: Int?
        var analysisFailedRevision: String?
        var dismissedAutomaticTerms: [String]

        init(id: UUID, digest: String, collectionID: UUID) {
            self.id = id
            relativePath = "Original.pdf"
            sha256 = digest
            byteCount = 100
            addedAt = .now
            title = "My title"
            titleIsCustom = true
            context = "My notes"
            tags = ["research"]
            collectionIDs = [collectionID]
            processingStateRawValue = PDFProcessingState.ready.rawValue
            textRevision = "saved-text"
            dismissedAutomaticTerms = []
        }
    }
}

/// Exercises the local PDF library store against synthetic libraries in a
/// temporary folder. Never opens a real library and never touches a real PDF:
/// folder scans are supplied as values.
@main struct PDFLibraryStoreChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(description: message) }
    }

    private static let digestA = String(repeating: "a", count: 64)
    private static let digestB = String(repeating: "b", count: 64)
    private static let digestC = String(repeating: "c", count: 64)
    private static let day = Date(timeIntervalSince1970: 1_800_000_000)

    private static func file(_ path: String, _ digest: String?, bytes: Int64 = 100) throws -> PDFFileObservation {
        try PDFFileObservation(relativePath: path, sha256: digest, byteCount: bytes, modifiedAt: day)
    }

    @MainActor static func main() async throws {
        try await memoryPressureCallbackCrossesToMainActor()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SheafStoreChecks-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try scansKeepPersonalFields(root.appendingPathComponent("Scans"))
        try mixedScanKeepsRecordIdentity(root.appendingPathComponent("MixedScan"))
        try measuredMoveRestoresSize(root.appendingPathComponent("MeasuredMove"))
        try editsPersistAcrossLaunches(root.appendingPathComponent("Edits"))
        try passagesInExistingLibrary(root.appendingPathComponent("PassageMigration"))
        try await savedPassagesFollowTheirRecord(root.appendingPathComponent("Passages"))
        try await forgottenCollectionsAreNotChanged(root.appendingPathComponent("ForgottenCollections"))
        try await forgottenDraftsStayForgotten(root.appendingPathComponent("DraftLifetime"))
        try await draftCleanupStaysInItsDirectory(root.appendingPathComponent("DraftCleanup"))
        try await forgottenPDFsAreNotChanged(root.appendingPathComponent("Forgotten"))
        try damagedPassagesArePreserved(root.appendingPathComponent("DamagedPassages"))
        try archivedMembershipFollowsTheSavedPDF(root.appendingPathComponent("EditorArchives"))
        try editorSaveIsNotStoppedByARenameOrADeletedCollection(root.appendingPathComponent("EditorSaves"))
        try collectionMembershipChangesOnlyMembership(root.appendingPathComponent("Membership"))
        try exportedCollectionOrder(root.appendingPathComponent("ExportOrder"))
        try customTitleMatchesFilename(root.appendingPathComponent("EqualTitle"))
        try exportedMetadataImportsIntoAnotherLibrary(root.appendingPathComponent("Export"))
        try importCountsComeFromTheFile(root.appendingPathComponent("ImportCounts"))
        try importMatchingEdgeCases(root.appendingPathComponent("ImportMatching"))
        try await metadataFileSizeLimits(root.appendingPathComponent("MetadataSize"))
        try damagedExportSaysWhere()
        try cutOffExportIsCalledDamaged()
        try importMessageReadsRightAtEveryCount()
        try exportNameAndLibraryTotals()
        try hidingLeavesEverythingElseAlone(root.appendingPathComponent("Hide"))
        try collectionPromptsFollowTheirOriginalSelection(root.appendingPathComponent("CollectionPrompts"))
        try collectionsAreNamedArchivedAndDeleted(root.appendingPathComponent("Collections"))
        try collectionNameProblemsChangeNothing(root.appendingPathComponent("CollectionNames"))
        try savedChangeToOnePDFDoesNotReloadTheLibrary(root.appendingPathComponent("Reloads"))
        try libraryTreeReadsEachPDFOnce(root.appendingPathComponent("Tree"))
        try await removingMissingForgetsOnlyWhatWasCounted(root.appendingPathComponent("RemoveMissing"))
        try await hideUndoStaysWithItsWindow(root.appendingPathComponent("WindowUndo"))
        try await startingOverForgetsEverything(root.appendingPathComponent("StartOver"))
        try await orphanedCoversAreRemoved(root.appendingPathComponent("Covers"))
        try await missingPDFsKeepTheirSavedCovers(root.appendingPathComponent("MissingCovers"))
        try copiesOfOnePDFAreListedAsDuplicates(root.appendingPathComponent("Duplicates"))
        try tagsAreCountedOnceForEachSavedChange(root.appendingPathComponent("TagCompletions"))
        try chosenPDFsAreLookedUpInLibraryOrder(root.appendingPathComponent("ChosenPDFs"))
        try requestMadeBeforeTheSessionIsKeptForIt(root.appendingPathComponent("Requests"))
        try await shortcutEntities(root.appendingPathComponent("ShortcutEntities"))
        try await spotlightFollowsKeywords(root.appendingPathComponent("SpotlightKeywords"))
        try await spotlightOnActivation(root.appendingPathComponent("SpotlightActivation"))
        try await spotlightRecovers(root.appendingPathComponent("Spotlight"))
        try await spotlightTracksVisibilityDuringWrites(root.appendingPathComponent("SpotlightVisibility"))
        try await PDFFolderChecks.run(root: root)
        try await PDFIndexerChecks.run(root: root)
        try await ShareIntakeChecks.run(root: root)
        try await ContactSheetCollectionChecks.run(root: root)
        try await PDFOutlineChecks.run(root: root)
        try await ScanPDFWriterChecks.run(root: root)
        try await EditorDraftChecks.run(root: root)
    }

    @MainActor private static func denseCollectionMemberships() throws {
        // Detached fixtures can model legacy duplicate IDs that the store no longer writes.
        for count in [1, 100, 200] {
            let collections = (0..<count).map { PDFCollectionRecord(name: "Shelf \($0)") }
            let ids = collections.map(\.id)
            let records = try (0..<(count == 1 ? 2_000 : 50)).map { number in
                let item = PDFRecord(file: try file("Paper \(number).pdf", digestA), sha256: digestA)
                item.collectionIDs = ids
                if number == 0 { item.collectionIDs += [ids[0], UUID(), ids[0]] }
                if number == 1 { item.hiddenAt = day }
                return item
            }
            var times: [UInt64] = []
            for _ in 0..<11 {
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let outline = SheafOutline(documents: records, collections: collections, topics: [], sort: .newest, now: day)
                times.append(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
                try require(outline.recordReads == records.count, "Dense memberships read a record again")
                let wanted = records.filter { !$0.isHidden }.map(ObjectIdentifier.init)
                for id in ids {
                    try require(outline.members(of: .collection(id)).map(ObjectIdentifier.init) == wanted,
                                "Memberships duplicated, reordered or included hidden records")
                }
            }
            print("Outline median thread CPU over 11 builds (\(records.count) PDFs, \(count) memberships): \(times.sorted()[5]) ns")
        }
    }

    @MainActor private static func passagesInExistingLibrary(_ directory: URL) throws {
        let id = UUID(), collectionID: UUID
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let schema = Schema([LibraryBeforePassages.PDFRecord.self, PDFCollectionRecord.self])
            let configuration = ModelConfiguration("SheafLocal", schema: schema,
                url: directory.appendingPathComponent("Library.store"), cloudKitDatabase: .none)
            let old = try ModelContainer(for: schema, configurations: [configuration])
            let shelf = PDFCollectionRecord(name: "Reading")
            collectionID = shelf.id
            old.mainContext.insert(shelf)
            old.mainContext.insert(LibraryBeforePassages.PDFRecord(id: id, digest: digestA, collectionID: collectionID))
            try old.mainContext.save()
        }
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            guard let paper = store.document(id) else { throw Failure(description: "Upgrade lost the original PDF") }
            try require(!paper.hasSavedPassages && !paper.hasUnreadablePassages && paper.savedPassages.isEmpty &&
                        paper.title == "My title" && paper.titleIsCustom && paper.context == "My notes" &&
                        paper.tags == ["research"] && paper.collectionIDs == [collectionID] &&
                        store.collections.map(\.id) == [collectionID] && paper.textRevision == "saved-text",
                        "Opening an existing library changed its contents")
            try require(store.savePassage(in: paper, digest: digestA, page: 1, quote: "First page", note: ""),
                        "Could not add a passage to the upgraded store")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        guard let paper = reopened.document(id), let passage = paper.savedPassages.first else {
            throw Failure(description: "An upgraded library lost its passage")
        }
        try require(paper.hasSavedPassages && passage.title == "My title",
                    "An upgraded library lost the saved title across launches")
        try require(reopened.removePassage(in: paper, id: passage.id) && !paper.hasSavedPassages,
                    "Removing the last passage left a library entry")
        print("PASS: a pre-passage library upgrades in place and accepts its first saved passage")
    }

    @MainActor private static func savedPassagesFollowTheirRecord(_ directory: URL) async throws {
        let quote = "  A café 🪴\n第二行  "
        let id: UUID
        var original: SavedPassage
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            store.reconcile(observed: [try file("First.pdf", digestA)], scanIsComplete: true)
            guard let paper = store.documents.first else { throw Failure(description: "Missing passage fixture") }
            id = paper.id
            let reloads = store.reloadCount, revision = store.revision
            func save(_ page: Int, _ note: String = "") -> Bool {
                store.savePassage(in: paper, digest: digestA, page: page, quote: quote, note: note)
            }
            try require(!save(0) && !store.savePassage(in: paper, digest: digestA, page: 1, quote: " \n", note: ""),
                        "An empty quote or invalid page was accepted")
            try require(save(3, "My note") && save(3) && save(3, "My note") && !save(3, "Other note") &&
                        store.revision == revision + 1 && store.reloadCount == reloads && paper.savedPassages.count == 1,
                        "Repeated taps changed a passage or reloaded the library")
            guard let passage = paper.savedPassages.first else { throw Failure(description: "No saved passage") }
            original = passage
            try require(passage.quote == quote && passage.title == "First" && passage.digest == digestA &&
                        passage.page == 3 && passage.note == "My note", "The saved source or text changed")
            try require(save(4) && paper.savedPassages.map(\.page) == [4, 3],
                        "The same quote on two pages should remain distinct")
            guard let other = paper.savedPassages.first else { throw Failure(description: "Second passage missing") }
            try require(store.removePassage(in: paper, id: other.id) &&
                        !store.updatePassageNote(in: paper, id: other.id, note: "Stale") &&
                        paper.savedPassages == [passage], "Removing one passage changed another")
            store.reconcile(observed: [try file("Renamed.pdf", digestA)], scanIsComplete: true)
            try require(paper.title == "Renamed" && store.hide(paper) && !save(5) && paper.savedPassages == [passage],
                        "Rename or Hide changed the saved source or allowed a stale save")
        }
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            guard let paper = store.document(id) else { throw Failure(description: "Saved PDF did not reopen") }
            try require(paper.isHidden && paper.savedPassages == [original] && store.unhide(paper),
                        "A hidden PDF lost its saved passage on relaunch")
            store.reconcile(observed: [try file("Renamed.pdf", digestB)], scanIsComplete: true)
            try require(paper.sha256 == digestB && paper.savedPassages == [original] &&
                        !store.savePassage(in: paper, digest: digestA, page: 3, quote: quote, note: ""),
                        "Replacing a PDF rewrote a quote or allowed a stale save")
            original.note = "Edited\nlocally"
            try require(store.updatePassageNote(in: paper, id: original.id, note: original.note) &&
                        store.savePassage(in: paper, digest: digestB, page: 3, quote: quote, note: "") &&
                        paper.savedPassages.map(\.digest) == [digestB, digestA] && paper.savedPassages.last == original,
                        "A new version displaced the old quote or its note")
            store.reconcile(observed: [], scanIsComplete: true)
            try require(paper.isMissing && !store.savePassage(in: paper, digest: digestB, page: 5, quote: quote, note: ""),
                        "Find saved a new passage from a missing file")
        }
        let store = try PDFLibraryStore(storageDirectory: directory)
        guard let paper = store.document(id) else { throw Failure(description: "Missing PDF was forgotten") }
        try require(paper.savedPassages.last == original, "The passage was lost before removal")
        try require(await store.removeMissing() == 1 &&
                    !store.savePassage(in: paper, digest: digestB, page: 5, quote: quote, note: "") &&
                    !store.removePassage(in: paper, id: original.id), "Cleanup left a writable passage or lost edits early")
        store.reconcile(observed: [try file("Renamed.pdf", digestB)], scanIsComplete: true)
        try require(store.documents.first?.savedPassages.isEmpty == true, "Forgotten passages returned with a new record")
        print("PASS: saved passages retain their source through rename, replacement, hiding and relaunch until cleanup")
    }

    /// On the Mac, Settings is a window of its own, so the library window's editor and its
    /// questions about a PDF can still be open when Start Over or Remove PDFs No Longer in the
    /// Folder… forgets that PDF. Whatever is chosen in them then changes nothing, as a passage
    /// saved then changes nothing, and says why. A PDF the library still has is changed as before.
    @MainActor private static func forgottenCollectionsAreNotChanged(_ area: URL) async throws {
        let directory = area.appendingPathComponent("Library")
        let other = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Other"))
        guard let foreign = other.addCollection("Shelf") else { throw Failure(description: "No foreign collection") }
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            guard let before = store.addCollection("Shelf"), await store.startOver(),
                  let removed = store.addCollection("Shelf"), store.deleteCollection(removed),
                  let current = store.addCollection("Shelf") else {
                throw Failure(description: "Could not prepare the collection replacements")
            }
            store.reconcile(observed: [try file("Paper.pdf", digestA)], scanIsComplete: true, at: day)
            guard let paper = store.documents.first, store.setCollectionMembership(true, of: paper, in: current) else {
                throw Failure(description: "Could not add a live member")
            }
            let revision = store.revision
            for stale in [foreign, removed, before] {
                try require(!store.isInLibrary(stale) && store.documents(in: stale).isEmpty,
                            "A stale collection was treated as live")
                let actions: [() -> Bool] = [
                    { store.renameCollection(stale, to: "Changed") },
                    { store.setArchived(true, for: stale) },
                    { store.setArchived(false, for: stale) },
                    { store.setCollectionMembership(true, of: paper, in: stale) },
                    { store.setCollectionMembership(false, of: paper, in: stale) },
                    { store.deleteCollection(stale) }
                ]
                for action in actions {
                    store.errorMessage = nil
                    try require(!action() && store.errorMessage == "This collection is no longer in your library."
                                && store.revision == revision, "A stale action claimed success or affected the library")
                }
            }
            try require(other.isInLibrary(foreign) && foreign.name == "Shelf" && !foreign.isArchived,
                        "The other store's collection changed")
            try require(store.isInLibrary(current) && !current.isArchived && current.name == "Shelf"
                        && store.documents(in: current).map(\.id) == [paper.id]
                        && store.renameCollection(current, to: "Live"), "The replacement collection was damaged")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        try require(reopened.collections.map(\.name) == ["Live"] && reopened.documents.count == 1
                    && reopened.documents[0].collectionIDs == [reopened.collections[0].id],
                    "The surviving collection or membership did not persist")
        print("PASS: deleted, reset and foreign collections cannot affect current records or claim a successful edit")
    }

    @MainActor private static func forgottenPDFsAreNotChanged(_ directory: URL) async throws {
        /// What an editor opened on this PDF starts from.
        func opened(_ record: PDFRecord) -> MetadataEdit {
            MetadataEdit(title: record.title, context: record.context, tags: record.tags,
                         collectionIDs: Set(record.collectionIDs))
        }
        let keyword = KeywordEvidence(term: "tide", label: "Tide", score: 9, pageNumber: 1,
                                      snippet: "The tide turns twice a day.", source: "text")
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            store.reconcile(observed: [try file("Gone.pdf", digestA), try file("Kept.pdf", digestB)],
                            scanIsComplete: true, at: day)
            guard let gone = store.documents.first(where: { $0.relativePath == "Gone.pdf" }),
                  let kept = store.documents.first(where: { $0.relativePath == "Kept.pdf" }),
                  let shelf = store.addCollection("Shelf") else {
                throw Failure(description: "The library could not be set up")
            }
            try require(store.update(gone, title: "Gone title", context: "Gone note", tags: ["gone"], collectionIDs: [shelf.id]) &&
                        store.update(kept, title: "Kept title", context: "Kept note", tags: ["kept"], collectionIDs: [shelf.id]),
                        "An edit failed")

            /// Every change the library window can still ask for once `record` is forgotten by
            /// `action`: Save in an editor opened before, with a note typed since, and each other one.
            func requireNothingChanges(_ record: PDFRecord, opened: MetadataEdit, collection: PDFCollectionRecord,
                                       after action: String) async throws {
                let typed = MetadataEdit(title: opened.title, context: "Typed while Settings forgot the PDF",
                                         tags: opened.tags, collectionIDs: opened.collectionIDs)
                let attempts: [(String, () async -> Bool)] = [
                    ("Save in the editor", { store.update(record, baseline: opened, edited: typed) != nil }),
                    ("Hide", { store.hide(record) }),
                    ("Add to a collection", { store.setCollectionMembership(true, of: record, in: collection) }),
                    ("Show in Sheaf again", { store.unhide(record) }),
                    ("Remove from a collection", { store.setCollectionMembership(false, of: record, in: collection) }),
                    ("Save fields", { store.update(record, title: "Typed", context: "", tags: [], collectionIDs: []) }),
                    ("Rename File", { await store.renameFile(of: record, to: "Renamed") }),
                    ("Move to Trash", { await store.moveFileToTrash(record) }),
                    ("Add as tag", { store.acceptKeyword(keyword, for: record) }),
                    ("Not relevant", { store.dismissKeyword(keyword, for: record) }),
                    ("Restore dismissed keywords", { store.restoreDismissedKeywords(for: record) }),
                    ("Save a passage", { store.savePassage(in: record, digest: digestA, page: 1, quote: "A passage", note: "") }),
                ]
                let revision = store.revision
                for (name, attempt) in attempts {
                    store.errorMessage = nil
                    let saved = await attempt()
                    try require(!saved && store.errorMessage == "This PDF is no longer in your library.",
                                "\(name) on a PDF forgotten by \(action) \(saved ? "was saved" : "was not saved") and said: " +
                                (store.errorMessage ?? "nothing"))
                }
                try require(store.revision == revision, "A change to a PDF forgotten by \(action) was saved")
            }

            // Gone leaves the folder, and Remove PDFs No Longer in the Folder… forgets it.
            let goneID = gone.id, goneOpened = opened(gone)
            store.reconcile(observed: [try file("Kept.pdf", digestB)], scanIsComplete: true, at: day)
            try require(gone.isMissing && !gone.isHidden, "Gone was not missing, or was hidden, before it was forgotten")
            try require(await store.removeMissing() == 1 && store.document(goneID) == nil,
                        "Remove PDFs No Longer in the Folder… did not forget the PDF that is gone")
            try await requireNothingChanges(gone, opened: goneOpened, collection: shelf,
                                            after: "Remove PDFs No Longer in the Folder…")

            // The PDF the library still has is saved as before.
            let keptOpened = opened(kept)
            let keptTyped = MetadataEdit(title: keptOpened.title, context: "Kept note, edited",
                                         tags: keptOpened.tags, collectionIDs: keptOpened.collectionIDs)
            try require(store.update(kept, baseline: keptOpened, edited: keptTyped) == [] && kept.context == "Kept note, edited",
                        "A PDF still in the library could not be saved after another was forgotten")

            // Start Over forgets Kept, and Shelf with it. A collection made since is one it could be added to.
            let keptReopened = opened(kept)
            try require(!kept.isHidden, "Kept was hidden before it was forgotten")
            let startedOver = await store.startOver()
            try require(startedOver && store.documents.isEmpty && store.collections.isEmpty, "Starting over failed")
            guard let after = store.addCollection("After") else {
                throw Failure(description: "A collection could not be made after starting over")
            }
            try await requireNothingChanges(kept, opened: keptReopened, collection: after, after: "Start Over")
        }
        // Nothing was saved for either PDF: a relaunch lists neither, and the collection made since stays.
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        try require(reopened.documents.isEmpty && reopened.collections.map(\.name) == ["After"],
                    "A change to a forgotten PDF was saved: " + reopened.documents.map(\.relativePath).joined(separator: ", "))
        print("PASS: an editor or question left open while Start Over or Remove PDFs No Longer in the Folder… forgets its PDF changes nothing and says the PDF is no longer in the library, and a PDF still there is saved as before")
    }

    @MainActor private static func forgottenDraftsStayForgotten(_ directory: URL) async throws {
        let store = try PDFLibraryStore(storageDirectory: directory.appendingPathComponent("Library"))
        let a = try file("Gone.pdf", digestA), b = try file("Kept.pdf", digestB)
        store.reconcile(observed: [a, b], scanIsComplete: true)
        guard let gone = store.documents.first(where: { $0.relativePath == "Gone.pdf" }),
              let kept = store.documents.first(where: { $0.relativePath == "Kept.pdf" }) else {
            throw Failure(description: "Missing draft owners")
        }
        let id = gone.id, key = "pdf-" + id.uuidString, keptKey = "pdf-" + kept.id.uuidString
        let other = directory.appendingPathComponent("Independent/Drafts")
        let first = EditorDraftSession(directory: store.draftsDirectory, key: key)
        let pending = EditorDraftSession(directory: store.draftsDirectory, key: key)
        let retained = EditorDraftSession(directory: store.draftsDirectory, key: keptKey)
        let independent = EditorDraftSession(directory: other, key: key)
        let delayed = EditorDraftSession(directory: store.draftsDirectory, key: key, isCurrent: { store.isInLibrary(gone) })
        for session in [first, pending, retained, independent] {
            await session.load()
            try require(session.loaded, "Could not open draft")
            session.fields.title = "Keep my edit"
            session.changed()
        }
        await first.waitForWrites()
        store.reconcile(observed: [b], scanIsComplete: true)
        try require(await store.removeMissing(only: [id]) == [id], "Missing draft owner was not removed")
        await delayed.load()
        try require(!delayed.loaded, "An editor opened for an already forgotten record")
        pending.fields.context = "After the confirmation"
        pending.changed()
        await pending.close()
        await first.close()
        await retained.close()
        await independent.close()
        let names = try FileManager.default.contentsOfDirectory(atPath: store.draftsDirectory.path)
        try require(names.count == 1 && names[0].hasPrefix(keptKey + "-"), "A forgotten window put a draft back")
        let reopened = EditorDraftSession(directory: store.draftsDirectory, key: keptKey)
        let elsewhere = EditorDraftSession(directory: other, key: key)
        await reopened.load()
        await elsewhere.load()
        try require(reopened.restored && elsewhere.restored && reopened.fields.title == "Keep my edit" &&
                    elsewhere.fields.title == "Keep my edit", "Cleanup discarded a live draft outside the confirmed set")
        reopened.fields.context = "Last keystroke"
        reopened.changed()
        try require(await store.startOver(), "Could not confirm Start Over")
        await reopened.close()
        await elsewhere.close()
        try require(try FileManager.default.contentsOfDirectory(atPath: store.draftsDirectory.path).isEmpty &&
                    FileManager.default.contentsOfDirectory(atPath: other.path).count == 1,
                    "Closing after Start Over revived a draft or revoked the other library")
        print("PASS: closing old editors cannot revive forgotten drafts, and retained windows and libraries recover their writing")
    }

    @MainActor private static func draftCleanupStaysInItsDirectory(_ directory: URL) async throws {
        let manager = FileManager.default, bytes = Data("private test data".utf8)
        let store = try PDFLibraryStore(storageDirectory: directory.appendingPathComponent("Library"))
        store.reconcile(observed: [try file("Gone.pdf", digestA), try file("Kept.pdf", digestB)], scanIsComplete: true)
        guard let gone = store.documents.first(where: { $0.relativePath == "Gone.pdf" })?.id,
              let kept = store.documents.first(where: { $0.relativePath == "Kept.pdf" })?.id else {
            throw Failure(description: "No records to test draft cleanup")
        }
        let drafts = store.draftsDirectory, preserved = drafts.appendingPathComponent("Preserved")
        try manager.createDirectory(at: preserved, withIntermediateDirectories: true)
        func leaf(_ id: UUID) -> String { "pdf-" + id.uuidString + "-" + UUID().uuidString + ".json" }
        let first = drafts.appendingPathComponent(leaf(gone)), second = drafts.appendingPathComponent(leaf(gone))
        let other = drafts.appendingPathComponent(leaf(kept))
        let saved = preserved.appendingPathComponent(UUID().uuidString + "-" + leaf(gone))
        let lookalike = drafts.appendingPathComponent("pdf-" + gone.uuidString + "-example.json")
        let sibling = drafts.appendingPathComponent("Other.pdf")
        let unexpected = drafts.appendingPathComponent(leaf(gone)), nested = unexpected.appendingPathComponent("Keep.pdf")
        try manager.createDirectory(at: unexpected, withIntermediateDirectories: true)
        for url in [first, second, other, saved, lookalike, sibling, nested] { try bytes.write(to: url) }
        store.reconcile(observed: [try file("Kept.pdf", digestB)], scanIsComplete: true)
        try require(await store.removeMissing(only: [gone]) == [gone] && !manager.fileExists(atPath: first.path) &&
                    !manager.fileExists(atPath: second.path) && store.errorMessage?.contains("unsaved drafts") == true,
                    "The confirmed record and its drafts were not cleared or a directory was silently erased")
        for url in [other, saved, lookalike, sibling, nested] {
            try require(try Data(contentsOf: url) == bytes, "A targeted cleanup removed a neighbor")
        }
        try require(await store.startOver() && !manager.fileExists(atPath: other.path) &&
                    !manager.fileExists(atPath: saved.path), "Start Over left an app-owned draft")
        for url in [lookalike, sibling, nested] {
            try require(try Data(contentsOf: url) == bytes, "Start Over recursively cleared an unrelated entry")
        }

        let redirected = try PDFLibraryStore(storageDirectory: directory.appendingPathComponent("Redirected"))
        redirected.reconcile(observed: [try file("Gone.pdf", digestA)], scanIsComplete: true)
        guard let id = redirected.documents.first?.id else { throw Failure(description: "No redirected draft fixture") }
        let outside = directory.appendingPathComponent("OtherFolder"), external = outside.appendingPathComponent(leaf(id))
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try bytes.write(to: external)
        try manager.createSymbolicLink(at: redirected.draftsDirectory, withDestinationURL: outside)
        redirected.reconcile(observed: [], scanIsComplete: true)
        try require(await redirected.removeMissing(only: [id]) == [id] && redirected.errorMessage != nil &&
                    (try Data(contentsOf: external)) == bytes, "Remove Missing followed a redirected draft location")
        redirected.errorMessage = nil
        try require(await redirected.startOver() && redirected.errorMessage != nil &&
                    (try Data(contentsOf: external)) == bytes, "Start Over followed a redirected draft location")
        print("PASS: Settings removes only recognized draft files, respects recovery scope and leaves other directories intact")
    }

    @MainActor private static func damagedPassagesArePreserved(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        store.reconcile(observed: [try file("Damaged.pdf", digestA)], scanIsComplete: true)
        guard let paper = store.documents.first else { throw Failure(description: "Missing damage fixture") }
        let damaged = Data("[{".utf8)
        try require(store.saveProcessing { paper.savedPassagesData = damaged }, "Could not seed damaged passage data")
        try require(paper.hasSavedPassages && paper.hasUnreadablePassages &&
                    !store.savePassage(in: paper, digest: digestA, page: 1, quote: "Unrelated", note: "") &&
                    store.errorMessage != nil && paper.savedPassagesData == damaged, "Saving overwrote unreadable passages")
        print("PASS: damaged passage data is preserved and saving reports the problem")
    }

    /// Shown PDFs still in the folder with the same contents are listed under Duplicates.
    /// A hidden copy and a missing copy are not counted, and no other branch changes.
    @MainActor private static func copiesOfOnePDFAreListedAsDuplicates(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        let first = [try file("A.pdf", digestA), try file("Copies/Copy of A.pdf", digestA), try file("Old/A again.pdf", digestA),
                     try file("Gone/A.pdf", digestA), try file("B.pdf", digestB)]
        try require(store.reconcile(observed: first, scanIsComplete: true, at: day)?.added.count == 5, "The copies were not all recorded")
        func record(_ path: String) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == path }) else { throw Failure(description: "\(path) has no record") }
            return record
        }
        func duplicates() -> [String] {
            SheafOutline(documents: store.documents, collections: store.activeCollections, topics: [], sort: .title, now: day)
                .members(of: .duplicates).map(\.relativePath).sorted()
        }
        try require(duplicates() == ["A.pdf", "Copies/Copy of A.pdf", "Gone/A.pdf", "Old/A again.pdf"], "Four copies gave \(duplicates())")
        // A PDF's copies come from one index for each saved change, however often they are asked for.
        func copies(_ path: String) throws -> [String] { store.copies(of: try record(path)).map(\.relativePath).sorted() }
        let builds = store.copiesIndexBuildCount
        for _ in 0..<50 {
            try require(try copies("A.pdf") == ["Copies/Copy of A.pdf", "Gone/A.pdf", "Old/A again.pdf"] && (try copies("B.pdf")).isEmpty,
                        "A.pdf's copies were \(try copies("A.pdf"))")
        }
        try require(store.copiesIndexBuildCount == builds + 1, "100 questions built the index \(store.copiesIndexBuildCount - builds) times")
        // One copy leaves the folder and one is hidden: neither is counted or listed.
        _ = store.reconcile(observed: first.filter { $0.relativePath != "Gone/A.pdf" }, scanIsComplete: true, at: day)
        try require(try record("Gone/A.pdf").isMissing && store.hide(try record("Old/A again.pdf")), "The copies could not be set up")
        try require(duplicates() == ["A.pdf", "Copies/Copy of A.pdf"], "With one copy gone and one hidden: \(duplicates())")
        try require(try copies("A.pdf") == ["Copies/Copy of A.pdf"] && (try copies("Gone/A.pdf")).isEmpty
                    && (try copies("Old/A again.pdf")) == ["A.pdf", "Copies/Copy of A.pdf"],
                    "After a copy left and one was hidden, A.pdf's copies were \(try copies("A.pdf"))")
        // With one of the two left hidden, the other is no longer a copy of anything shown.
        try require(store.hide(try record("Copies/Copy of A.pdf")) && duplicates().isEmpty, "A PDF with no shown copy was listed: \(duplicates())")
        let outline = SheafOutline(documents: store.documents, collections: [], topics: [], sort: .newest, now: day)
        try require(outline.members(of: .all).count == 3 && outline.members(of: .hidden).count == 2 && outline.recordReads == 5,
                    "The other branches changed: \(outline.members(of: .all).count) shown, \(outline.members(of: .hidden).count) hidden")
        print("PASS: shown PDFs in the folder with the same contents are listed under Duplicates, and hidden or missing copies are not counted")
    }

    /// While a #word is typed in search, the field offers the shown PDFs' tags that complete it.
    /// Each letter typed went through every shown PDF's tags again, and so did each letter of any
    /// search with a # anywhere in it, though only a last word that begins with # is completed. The
    /// store counts the tags once for each saved change, and reads them only for such a word. What
    /// it offers is what counting them for each question offered: the same tags in the same order,
    /// quoted the same way, eight at most, and none that only a hidden PDF has. A passage saved in
    /// the meantime is seen by the next outline, which lists Saved Passages, and not by one built
    /// before it; once that PDF is hidden, the outline after that does not list it.
    @MainActor private static func tagsAreCountedOnceForEachSavedChange(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        let tagged: [(path: String, tags: [String])] = [
            ("Atlas.pdf", ["tables", "travel", "maps", "rivers", "2025"]), ("Ledger.pdf", ["taxes", "Tax returns", "talks"]),
            ("Receipts.pdf", ["Taxes", "receipts", "tariffs"]), ("Return.pdf", ["taxes", "tax returns", "2025"]),
            ("Tapestry.pdf", ["tapestry", "tariffs"])
        ]
        let hex = Array("12345")
        let observed = try tagged.indices.map { try file(tagged[$0].path, String(repeating: hex[$0], count: 64)) }
        try require(store.reconcile(observed: observed, scanIsComplete: true, at: day)?.added.count == tagged.count,
                    "The tagged PDFs were not recorded")
        func record(_ path: String) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == path }) else { throw Failure(description: "\(path) has no record") }
            return record
        }
        for (path, tags) in tagged {
            try require(store.update(try record(path), title: "", context: "", tags: tags, collectionIDs: []), "\(path) could not be tagged")
        }
        // Only a hidden PDF is tagged tapestry, and with its tags, tariffs would be used as often as tax returns.
        try require(store.hide(try record("Tapestry.pdf")), "Tapestry.pdf could not be hidden")
        func outline() -> SheafOutline { SheafOutline(documents: store.documents, collections: [], topics: [], sort: .newest, now: day) }
        let before = outline()
        try require(!before.hasVisiblePassages && !store.documents.contains(where: \.hasSavedPassages), "A PDF already has saved passages")
        /// What the search field offered: the shown PDFs' tags, counted again for each question.
        func offeredBefore(_ query: String) -> [SearchSuggestions.TagCompletion] {
            SearchSuggestions.tagCompletions(for: query, tags: store.visibleDocuments.flatMap(\.tags))
        }

        let reads = store.tagIndexBuildCount
        try require(store.tagCompletions(for: "#taxes rep").isEmpty && store.tagIndexBuildCount == reads,
                    "Completing \"#taxes rep\", whose last word is not a tag, read the library's tags")
        let first = store.tagCompletions(for: "#ta"), again = store.tagCompletions(for: "#ta")
        try require(store.tagIndexBuildCount == reads + 1,
                    "Completing \"#ta\" twice with nothing saved between read the library's tags \(store.tagIndexBuildCount - reads) times, not once")
        try require(first == again && first.map(\.completion) == ["#taxes ", "#\"Tax returns\" ", "#tables ", "#talks ", "#tariffs "],
                    "\"#ta\" was completed with \(first.map(\.completion)), then with \(again.map(\.completion))")
        for query in ["#", "#T", "#TAX", "#taxes", "#2", "#zz", "notes #ta", "#\"ta", "a#ta", "#ta "] {
            let offered = store.tagCompletions(for: query), wanted = offeredBefore(query)
            try require(offered == wanted,
                        "\"\(query)\" was completed with \(offered.map(\.completion)), where counting for it gives \(wanted.map(\.completion))")
        }
        let narrowed = store.tagCompletions(for: "#TÁXES #\"tax returns\" #ta")
        try require(narrowed.map(\.tag) == ["tables", "talks", "tariffs"] && store.tagIndexBuildCount == reads + 1,
                    "Active filters took a tag slot or made the store recount the library")
        let everyTag = store.tagCompletions(for: "#").count
        try require(everyTag == 8 && store.tagIndexBuildCount == reads + 1,
                    "Ten shown tags gave \"#\" \(everyTag) completions, or the tags were read again: \(store.tagIndexBuildCount - reads) reads")

        // A passage saved on a shown PDF: the outline built before says nothing of it, the next one
        // lists Saved Passages, and once that PDF is hidden, the one after that does not.
        let ledger = try record("Ledger.pdf")
        try require(store.savePassage(in: ledger, digest: ledger.sha256, page: 1, quote: "Returns are due in April", note: ""),
                    "No passage could be saved on Ledger.pdf")
        try require(!before.hasVisiblePassages, "The outline built before a passage was saved says a shown PDF has saved passages")
        try require(outline().hasVisiblePassages, "The outline built after a passage was saved on a shown PDF does not list Saved Passages")
        try require(store.hide(ledger) && !outline().hasVisiblePassages,
                    "With the only PDF that has a passage hidden, the outline still lists Saved Passages")

        // Hiding a PDF is a saved change: the next #word reads the tags once more, and the hidden PDF's are left out.
        let withoutLedger = store.tagCompletions(for: "#ta")
        try require(withoutLedger.map(\.completion) == ["#Taxes ", "#tables ", "#tariffs ", "#\"tax returns\" "] &&
                    withoutLedger == offeredBefore("#ta") && store.tagIndexBuildCount == reads + 2,
                    "With Ledger.pdf hidden, \"#ta\" was completed with \(withoutLedger.map(\.completion)) after \(store.tagIndexBuildCount - reads) reads of the tags")
        // So is a change to a PDF's tags.
        try require(store.update(try record("Atlas.pdf"), title: "", context: "", tags: ["tables", "taxonomy"], collectionIDs: []),
                    "Atlas.pdf could not be tagged again")
        let retagged = store.tagCompletions(for: "#tax")
        try require(retagged.contains { $0.tag == "taxonomy" } && retagged == offeredBefore("#tax") &&
                    store.tagCompletions(for: "#tax") == retagged && store.tagIndexBuildCount == reads + 3,
                    "After Atlas.pdf was tagged taxonomy, \"#tax\" was completed with \(retagged.map(\.completion)) after \(store.tagIndexBuildCount - reads) reads of the tags")
        print("PASS: the shown PDFs' tags are counted once for each saved change and only while a last word that begins with # is typed (none for \"#taxes rep\", one for \"#ta\" twice), offering what counting them for each question offered; a passage saved on a shown PDF is listed by the next outline and not by one built before it, and not once that PDF is hidden")
    }

    /// On the Mac, the menu bar's commands act on the chosen PDFs, each once, in library order. They
    /// were found by going through every record each time the sidebar was drawn, which is nearly
    /// always, because a branch's header is chosen whenever no PDF is. Each is now looked up by its
    /// ID: the same PDFs in the same order, hidden ones and those no longer in the folder included,
    /// in a time that does not grow with the library.
    @MainActor private static func chosenPDFsAreLookedUpInLibraryOrder(_ directory: URL) throws {
        func digest(_ number: Int) -> String { String(format: "%064x", number) }
        let store = try PDFLibraryStore(storageDirectory: directory)
        var observed = try (0..<1_000).map { try file("Box \($0 % 10)/Paper \($0).pdf", digest($0 + 1)) }
        try require(store.reconcile(observed: observed, scanIsComplete: true, at: day)?.added.count == 1_000,
                    "The first scan did not add 1,000 PDFs")
        /// What the commands were given: every record, filtered for the chosen ones.
        func filtered(_ ids: Set<UUID>) -> [PDFRecord] { store.documents.filter { ids.contains($0.id) } }
        func requireLibraryOrder(_ ids: Set<UUID>, count: Int, _ what: String) throws {
            let found = store.documents(withIDs: ids), wanted = filtered(ids)
            try require(found.count == count && found.map(ObjectIdentifier.init) == wanted.map(ObjectIdentifier.init),
                        "\(what), the chosen PDFs were \(found.map(\.relativePath)), not \(wanted.map(\.relativePath))")
        }
        // PDFs from all over the list, a branch's header, and an ID the library has no PDF for.
        let header = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        var chosen = Set([997, 3, 500, 41, 0, 999].map { store.documents[$0].id })
        chosen.formUnion([header, UUID()])
        try requireLibraryOrder(chosen, count: 6, "With six PDFs, a header and an unknown ID chosen")
        try require(store.documents(withIDs: []).isEmpty && store.documents(withIDs: [header]).isEmpty,
                    "With no PDF chosen, the commands were given some")

        // One chosen PDF is hidden and another leaves the folder. Both are still given to the commands, as before.
        let hidden = store.documents[500], gone = store.documents[41]
        observed.removeAll { $0.relativePath == gone.relativePath }
        _ = store.reconcile(observed: observed, scanIsComplete: true, at: day)
        try require(store.hide(hidden) && gone.isMissing, "A chosen PDF could not be hidden or found no longer in the folder")
        try requireLibraryOrder(chosen, count: 6, "With one hidden and one no longer in the folder")

        // A later scan lists three new PDFs first, which moves every other PDF along the list.
        let later = try (0..<3).map { try file("New \($0).pdf", digest(2_000 + $0)) }
        try require(store.reconcile(observed: observed + later, scanIsComplete: true, at: day.addingTimeInterval(86_400))?.added.count == 3
                    && store.documents[1].relativePath == "New 1.pdf", "A later scan did not list three new PDFs first")
        chosen.insert(store.documents[1].id)
        try requireLibraryOrder(chosen, count: 7, "After three PDFs were listed ahead of the others")

        // Looking them up must take less than a third of the main-thread CPU time that filtering the
        // library takes, the least of five runs of each. Filtering takes longer the more PDFs there are.
        func threadCPU(_ work: () -> Void) -> UInt64 {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            work()
            return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        }
        var lookedUp = UInt64.max, walked = UInt64.max
        for _ in 0..<5 {
            var found = 0, wanted = 0
            lookedUp = min(lookedUp, threadCPU { found = store.documents(withIDs: chosen).count })
            walked = min(walked, threadCPU { wanted = filtered(chosen).count })
            try require(found == 7 && wanted == 7, "\(found) chosen PDFs were looked up and \(wanted) filtered, not 7")
        }
        try require(lookedUp * 3 < walked,
                    "Looking up 7 chosen PDFs took \(lookedUp) ns of main-thread CPU and filtering \(store.documents.count) PDFs for them \(walked) ns. " +
                    "Looking them up must take less than a third, which going through the library does not")
        print("PASS: the PDFs chosen for a menu command are looked up by ID, each once, in library order, hidden ones and those no longer in the folder included, in a fraction of the time filtering the library takes")
    }

    @MainActor private static func shortcutEntities(_ directory: URL) async throws {
        let query = SheafPDFQuery()
        try require(SheafSession.current == nil, "An unrelated session was active")
        try require(try await query.suggestedEntities().isEmpty, "Suggested a PDF without a library")
        let suite = "Sheaf.ShortcutEntities." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: directory, preferences: preferences, intakeDirectory: nil)
        session.indexer.pause()
        let store = session.store
        let files = try (1...80).map { try file("Guide \($0).pdf", String(format: "%064x", $0)) }
        store.reconcile(observed: files, scanIsComplete: true)
        let hidden = store.documents[0], gone = store.documents[1]
        try require(store.hide(hidden), "Could not hide a Shortcuts fixture")
        store.reconcile(observed: files.filter { $0.relativePath != gone.relativePath }, scanIsComplete: true)
        let visible = store.visibleDocuments.filter { !$0.isMissing }
        try require(visible.count == 78 && gone.isMissing, "The library did not retain a missing PDF")
        SheafSession.current = session
        defer { SheafSession.current = nil }

        let expected = visible.prefix(50).map(\.id)
        try require(try await query.suggestedEntities().map(\.id) == expected, "Wrong visible suggestions")
        try require(try await query.entities(matching: " \n ").map(\.id) == expected, "Blank query changed the list")
        try require(try await query.entities(matching: "GUide pDf").map(\.id) == expected,
                    "The fifty-result limit was applied before visibility or matching")
        let ids = store.documents.reversed().map(\.id) + [UUID(), visible[0].id]
        try require(try await query.entities(for: ids).map(\.id) == visible.map(\.id),
                    "ID resolution changed library order, visibility, uniqueness or the uncapped count")
        let last = visible[77]
        try require(store.update(last, title: "Summer", context: "Private notes", tags: ["Whales"], collectionIDs: []),
                    "Could not edit the last Shortcuts fixture")
        let result = try await query.entities(matching: "WHaLes summer .pdf")
        try require(result.count == 1 && result[0].id == last.id && result[0].filename == last.filename &&
                    result[0].title == "Summer", "A late filename, tag and title match did not follow the edit")
        try require(try await query.entities(matching: "Private notes").isEmpty, "Shortcuts began searching notes")
        try require(store.hide(last), "Could not hide the selected PDF")
        try require(try await query.entities(for: [last.id]).isEmpty, "A newly hidden PDF remained selectable")
        let cancelled = Task { try await query.entities(matching: "Guide") }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure(description: "A cancelled Shortcuts query ran to completion")
        } catch is CancellationError {}
        await session.indexer.stop()
        print("PASS: Shortcuts resolves visible PDF IDs once in library order and limits only suggestions and text matches")
    }

    @MainActor private final class RecordingIndex: SheafSearchIndex {
        var enabled = true
        private(set) var availabilityChecks = 0
        var available: Bool {
            availabilityChecks += 1
            return enabled
        }
        var rows: [String: String] = [:]
        var keywordHistory: [String: [[String]]] = [:]
        var failAtBatch: Int?
        var resets: [String] = []
        var batches: [Int] = []
        private weak var previousItem: CSSearchableItem?
        private(set) var heldPreviousBatch = false
        var duringClear: (@MainActor () -> Void)?
        var duringRemoval: (@MainActor () -> Void)?
        var duringWrite: (@MainActor (Set<String>) async -> Void)?
        var writing = false
        var overlapped = false
        func clear(domain: String) async throws {
            if writing { overlapped = true }
            duringClear?()
            duringClear = nil
            resets.append(domain)
            if domain == SheafSpotlight.domain { rows.removeAll() }
        }
        func remove(_ identifiers: [String]) async throws {
            if writing { overlapped = true }
            duringRemoval?()
            duringRemoval = nil
            for id in identifiers { rows[id] = nil }
        }
        func submit(_ items: [CSSearchableItem]) async throws {
            if writing { overlapped = true }
            writing = true
            defer { writing = false }
            if previousItem != nil { heldPreviousBatch = true }
            previousItem = items.first
            batches.append(items.count)
            let interleave = duringWrite
            duringWrite = nil
            await interleave?(Set(items.map(\.uniqueIdentifier)))
            if batches.count == failAtBatch { throw CocoaError(.fileWriteUnknown) }
            for item in items where item.domainIdentifier == SheafSpotlight.domain {
                rows[item.uniqueIdentifier] = item.attributeSet.title
                keywordHistory[item.uniqueIdentifier, default: []].append(item.attributeSet.keywords ?? [])
            }
        }
    }

    @MainActor private static func spotlightFollowsKeywords(_ directory: URL) async throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        store.reconcile(observed: [try file("A.pdf", digestA), try file("B.pdf", digestB), try file("C.pdf", digestA)],
                        scanIsComplete: true)
        let paper = store.documents[0], other = store.documents[1], hidden = store.documents[2]
        try require(store.hide(hidden) && store.update(paper, title: "Mine", context: "Note", tags: ["own"], collectionIDs: []),
                    "Could not set up the Spotlight keyword check")
        let id = paper.id.uuidString, index = RecordingIndex()
        let publisher = SheafSpotlight(store: store, index: index, delay: .milliseconds(15))
        store.onChange = { [weak publisher] in publisher?.libraryChanged() }
        await publisher.refresh()
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                try require(ContinuousClock.now < deadline, "Timed out publishing keyword updates")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func insights(_ document: PDFRecord, _ word: String) -> DocumentInsights {
            let evidence = KeywordEvidence(term: word.lowercased(), label: word, score: 9, pageNumber: 1,
                                           snippet: "Text about " + word, source: "text")
            return DocumentInsights(originalSHA256: document.sha256, keywords: [evidence], sampledPages: 1, totalPages: 1)
        }
        let revision = store.revision
        // The next successful analysis replaces the first before the deadline.
        // Clearing it during the submitted write must follow, without overlap.
        index.duringWrite = { _ in
            store.saveProcessing(changingKeywordsOf: paper) { paper.insights = nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try require(store.saveProcessing(changingKeywordsOf: paper) { paper.insights = insights(paper, "Earlier") } &&
                    store.saveProcessing(changingKeywordsOf: paper) { paper.insights = insights(paper, "Tides") } &&
                    store.saveProcessing(changingKeywordsOf: hidden) { hidden.insights = insights(hidden, "Secret") },
                    "Could not save the keyword results")
        try await waitFor { index.keywordHistory[id]?.count == 3 }
        try require(index.keywordHistory[id] == [["own"], ["own", "Tides"], ["own"]] && index.batches == [2, 1, 1] &&
                    index.rows[other.id.uuidString] != nil && index.rows[hidden.id.uuidString] == nil &&
                    !index.overlapped && store.revision == revision && paper.tags == ["own"] && paper.context == "Note",
                    "Keyword publication lost personal fields, republished other records or missed a clear")
        // Page progress has no effect on Spotlight. A full catalog change
        // supersedes any outstanding keyword-only work for a hidden PDF.
        try require(store.saveProcessing { paper.processingMessage = "Reading" }, "No progress save")
        try require(store.saveProcessing(changingKeywordsOf: paper) { paper.insights = insights(paper, "Waves") } &&
                    store.hide(paper), "Could not hide a PDF during analysis")
        try await waitFor { index.rows[id] == nil }
        try require(index.batches == [2, 1, 1] && index.resets.count == 1 && index.rows.count == 1,
                    "Processing republished a hidden PDF or discarded an unrelated one")
        withExtendedLifetime(publisher) {}
        print("PASS: on-device search receives new and cleared keywords, coalesces analysis and respects Hide")
    }

    @MainActor private static func spotlightOnActivation(_ directory: URL) async throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        let files = [try file("One.pdf", digestA), try file("Two.pdf", digestB)]
        store.reconcile(observed: files, scanIsComplete: true)
        let index = RecordingIndex()
        let publisher = SheafSpotlight(store: store, index: index, delay: .milliseconds(10))
        func waitForCheck(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while index.availabilityChecks < count {
                try require(ContinuousClock.now < deadline, "Activation did not retry a pending Spotlight update")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        await publisher.refresh()
        let hidden = store.documents[0], visible = store.documents[1]
        index.enabled = false
        try require(store.hide(hidden), "Could not hide a title during unavailability")
        await publisher.refresh()
        try require(index.rows.count == 2 && index.availabilityChecks == 2, "The outage did not leave stale entries")
        for _ in 0..<10 { publisher.retryIfNeeded() }
        try await waitForCheck(3)
        try await Task.sleep(for: .milliseconds(50))
        try require(index.availabilityChecks == 3, "Activation polled an unavailable index")

        index.enabled = true
        let revision = store.revision
        publisher.retryIfNeeded()
        store.reconcile(observed: files, scanIsComplete: true)
        try await waitForCheck(4)
        try require(store.revision == revision && index.rows == [visible.id.uuidString: visible.title] &&
                    index.resets.count == 2 && index.batches == [2, 1],
                    "An unchanged scan did not recover the current visible set")
        publisher.retryIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        try require(index.availabilityChecks == 4, "A healthy activation asked for another publication")

        // Foregrounding during an incremental write can precede the error.
        try require(store.update(visible, title: "New", context: "", tags: [], collectionIDs: []), "No title change")
        index.failAtBatch = 3
        index.duringWrite = { _ in
            publisher.retryIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
        await publisher.refresh()
        try await waitForCheck(6)
        try require(!index.overlapped && index.rows == [visible.id.uuidString: "New"] &&
                    index.resets.count == 3 && index.batches == [2, 1, 1, 1],
                    "Activation overlapped or missed the failed in-flight submission")
        print("PASS: activation retries interrupted on-device search, removes hidden titles and leaves a healthy index idle")
    }

    @MainActor private static func spotlightTracksVisibilityDuringWrites(_ directory: URL) async throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        let files = try (1...502).map { try file("Paper \($0).pdf", digestA) }
        try require(store.reconcile(observed: files, scanIsComplete: true) != nil, "Seed Spotlight visibility check")
        let index = RecordingIndex()
        // The ordinary timer must not be needed to finish an in-flight refresh.
        let publisher = SheafSpotlight(store: store, index: index, delay: .seconds(60))
        store.onChange = { [weak publisher] in publisher?.libraryChanged() }
        let first = store.documents[0]
        index.duringClear = { store.hide(first) }
        var pendingID: String?
        index.duringWrite = { ids in
            guard let pending = store.visibleDocuments.first(where: { !ids.contains($0.id.uuidString) }),
                  let sent = store.visibleDocuments.first(where: { ids.contains($0.id.uuidString) }) else { return }
            pendingID = pending.id.uuidString
            store.hide(pending)
            store.hide(sent)
        }
        await publisher.refresh()
        func visibleRows() -> [String: String] {
            Dictionary(uniqueKeysWithValues: store.visibleDocuments.map { ($0.id.uuidString, $0.title) })
        }
        guard let pendingID else { throw Failure(description: "No later Spotlight batch to check") }
        try require(index.keywordHistory[first.id.uuidString] == nil && index.keywordHistory[pendingID] == nil &&
                    index.batches == [500] && index.rows.count == 499 && index.rows == visibleRows(),
                    "A later submission included a hidden PDF or failed to remove an in-flight row")

        let restored = store.visibleDocuments[0], edited = store.visibleDocuments[1]
        try require(store.hide(restored) && store.update(edited, title: "Edited", context: "", tags: [], collectionIDs: []),
                    "Set up a change while removing a Spotlight entry")
        index.duringRemoval = {
            store.unhide(restored)
            store.hide(edited)
        }
        await publisher.refresh()
        try require(index.batches == [500, 1] && index.resets.count == 1 && index.rows == visibleRows() &&
                    index.keywordHistory[edited.id.uuidString]?.count == 1 && index.keywordHistory[restored.id.uuidString]?.count == 2 &&
                    !index.overlapped && !index.heldPreviousBatch, "A removal lost an Undo or sent a newly hidden edit")
        print("PASS: on-device search rechecks visibility after clearing, removing and submitting a batch")
    }

    @MainActor private static func spotlightRecovers(_ directory: URL) async throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        let files = try (1...501).map { try file("Book \($0).pdf", digestA) }
        try require(store.reconcile(observed: files, scanIsComplete: true) != nil, "Seed Spotlight fixtures")
        let index = RecordingIndex()
        index.failAtBatch = 2
        let publisher = SheafSpotlight(store: store, index: index)
        await publisher.refresh()
        guard index.batches == [500, 1], index.rows.count == 500,
              let hidden = store.documents.first(where: { index.rows[$0.id.uuidString] != nil }) else {
            throw Failure(description: "The first Spotlight batch did not publish before the failure")
        }
        try require(!index.heldPreviousBatch, "The first batch was retained while submitting the second")
        try require(store.hide(hidden), "Hide a published entry")
        await publisher.refresh()
        let visible = Set(store.visibleDocuments.map { $0.id.uuidString })
        try require(visible.count == 500 && Set(index.rows.keys) == visible &&
                    index.resets == [SheafSpotlight.domain, SheafSpotlight.domain], "Retry retained a stale entry")
        let edited = store.visibleDocuments[0]
        try require(store.update(edited, title: "Earlier", context: "", tags: [], collectionIDs: []), "Edit")
        index.duringWrite = { _ in
            _ = store.update(edited, title: "Latest", context: "", tags: [], collectionIDs: [])
            await publisher.refresh()
        }
        await publisher.refresh()
        try require(!index.overlapped && index.rows[edited.id.uuidString] == "Latest" &&
                    index.batches == [500, 1, 500, 1, 1] && index.resets.count == 2, "Overlapping or stale Spotlight write")
    }

    /// A shortcut can ask for a PDF or a search before the library is open. The request
    /// waits for the session and is given to it once; with a session current it goes straight there.
    @MainActor private static func requestMadeBeforeTheSessionIsKeptForIt(_ directory: URL) throws {
        try require(SheafSession.current == nil && SheafSession.waitingRequest == nil, "A session or a request was already there")
        SheafSession.deliver(.search("zucchini"))
        SheafSession.deliver(.search("tide tables"))
        try require(SheafSession.waitingRequest == .search("tide tables"), "The latest request made before the session was not kept")
        let suite = "SheafRequestChecks-" + UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure(description: "No preferences") }
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: directory, preferences: preferences, intakeDirectory: nil)
        try require(session.openRequest == nil, "A new session had a request before it took the waiting one")
        session.takeWaitingRequest()
        try require(session.openRequest == .search("tide tables") && SheafSession.waitingRequest == nil,
                    "The session did not take the waiting request: \(String(describing: session.openRequest))")
        // Taking again changes nothing, and a current session gets requests directly.
        session.openRequest = nil
        session.takeWaitingRequest()
        try require(session.openRequest == nil, "A request was given twice")
        SheafSession.current = session
        defer { SheafSession.current = nil }
        let id = UUID()
        SheafSession.deliver(.document(id))
        try require(session.openRequest == .document(id) && SheafSession.waitingRequest == nil,
                    "A request made while a session was current did not reach it")
        print("PASS: a request made before the library is open waits for the session, and one made after goes straight to it")
    }

    /// A saved cover that belongs to no PDF is removed. A listed PDF's cover stays, and so
    /// does every file in the folder that is not a cover.
    private static func orphanedCoversAreRemoved(_ directory: URL) async throws {
        let covers = SheafCoverStore(directory: directory)
        let names = [digestA + ".jpg", digestB + ".jpg", "notes.txt", "short.jpg", digestC + ".png"]
        for name in names { try Data("x".utf8).write(to: directory.appendingPathComponent(name)) }
        let removed = await covers.removeOrphans(keeping: [digestA])
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        try require(removed == 1 && left == Set(names).subtracting([digestB + ".jpg"]),
                    "Removing orphaned covers removed \(removed) and left \(left.sorted())")
        let again = await covers.removeOrphans(keeping: [digestA])
        try require(again == 0, "A second pass removed \(again) more")
        let manager = FileManager.default
        let nested = directory.appendingPathComponent(digestC + ".jpg")
        try manager.createDirectory(at: nested, withIntermediateDirectories: false)
        let note = nested.appendingPathComponent("Note.txt")
        let marker = Data("not a cover".utf8)
        try marker.write(to: note)
        let symbolic = directory.appendingPathComponent(digestB + ".jpg")
        let hard = directory.appendingPathComponent(String(repeating: "e", count: 64) + ".jpg")
        try manager.createSymbolicLink(at: symbolic, withDestinationURL: note)
        try manager.linkItem(at: note, to: hard)
        try require(await covers.removeOrphans(keeping: [digestA]) == 0, "A directory or a link counted as a cover")
        for item in [note, symbolic, hard] {
            try require(try Data(contentsOf: item) == marker, "Cleanup changed a non-cover")
        }

        let parent = directory.deletingLastPathComponent()
        try manager.moveItem(at: directory, to: parent.appendingPathComponent("OriginalCovers"))
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        let other = directory.appendingPathComponent(digestB + ".jpg")
        try marker.write(to: other)
        try require(await covers.removeOrphans(keeping: []) == 0, "Cleanup followed a replaced cache directory")
        let moved = parent.appendingPathComponent("OtherCovers")
        try manager.moveItem(at: directory, to: moved)
        try manager.createSymbolicLink(at: directory, withDestinationURL: moved)
        let redirected = SheafCoverStore(directory: directory)
        try require(await redirected.removeOrphans(keeping: []) == 0, "Cleanup entered a linked cache")
        try require(try Data(contentsOf: other) == marker, "Another folder lost its file")
        print("PASS: saved covers that belong to no PDF are removed, and nothing else in the covers folder is")
    }

    /// A PDF no longer in the folder shows the cover saved while it was there, after a relaunch
    /// and after the covers in memory are let go. Only the saved cover is read: the folder is not
    /// opened for it, and with no cover saved it has none. A PDF in the folder whose cover is not
    /// saved yet is still looked for there.
    private static func missingPDFsKeepTheirSavedCovers(_ directory: URL) async throws {
        let files = directory.appendingPathComponent("Files"), saved = directory.appendingPathComponent("Covers")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let paper = files.appendingPathComponent("Paper.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 400)
        guard let context = CGContext(paper as CFURL, mediaBox: &box, nil) else {
            throw Failure(description: "Could not create the synthetic PDF")
        }
        context.beginPDFPage(nil)
        context.fill(box)
        context.endPDFPage()
        context.closePDF()
        let chosen = PDFFolder(supportDirectory: directory)
        try await chosen.choose(files)
        let digest = try await chosen.digest(of: paper)
        guard let drawn = await SheafCoverStore(directory: saved).cover(sha256: digest, relativePath: "Paper.pdf", in: chosen) else {
            throw Failure(description: "The synthetic PDF's cover was not drawn")
        }

        // The PDF is moved out of the folder and Sheaf is opened again: nothing is in memory,
        // and the folder is opened only when something asks for a file in it.
        try FileManager.default.moveItem(at: paper, to: directory.appendingPathComponent("Trashed.pdf"))
        let opened = Mutex(0)
        let system = PDFFolderFileServices.system
        var services = system
        services.beginAccess = { url in
            opened.withLock { $0 += 1 }
            return system.beginAccess(url)
        }
        let folder = PDFFolder(supportDirectory: directory, services: services)
        let covers = SheafCoverStore(directory: saved)
        let shown = await covers.load(sha256: digest, relativePath: "Paper.pdf", missing: true, in: folder)
        try require(shown?.width == drawn.width && shown?.height == drawn.height && covers.remembered(digest) === shown,
                    "A PDF no longer in the folder lost its saved cover after a relaunch")
        let row = await covers.load(sha256: digest, relativePath: "Paper.pdf", missing: true, in: folder, size: .row)
        try require(row.map { $0.height <= 160 && $0.width < $0.height } == true && covers.remembered(digest, size: .row) === row,
                    "A PDF no longer in the folder lost its saved cover in a row")
        await covers.releaseMemory()
        let again = await covers.load(sha256: digest, relativePath: "Paper.pdf", missing: true, in: folder)
        try require(again?.width == drawn.width && again?.height == drawn.height,
                    "A PDF no longer in the folder lost its saved cover when memory was let go")
        let none = await covers.load(sha256: digestB, relativePath: "Other.pdf", missing: true, in: folder)
        try require(none == nil && covers.remembered(digestB) == nil, "A PDF no longer in the folder got a cover none was saved for")
        try require(opened.withLock { $0 } == 0, "The folder was opened for a PDF no longer in it")

        // A PDF in the folder whose cover is not saved yet is still looked for there, which the
        // count above would have seen for a PDF no longer in the folder.
        _ = await covers.load(sha256: digestB, relativePath: "Other.pdf", missing: false, in: folder)
        try require(opened.withLock { $0 } > 0, "A PDF in the folder was not looked for there")
        print("PASS: a PDF no longer in the folder shows the cover saved for it after a relaunch and after memory is let go, without its folder being opened, and has none if none was saved")
    }

    /// Remove PDFs No Longer in the Folder… counts the missing PDFs when it is tapped, and its
    /// question names that count. Confirming forgets only the PDFs counted, and only those still
    /// missing: one that leaves the folder while the question is open keeps its record, what was
    /// written on it, and its unsaved edits, and so does a counted one whose file comes back.
    @MainActor private static func removingMissingForgetsOnlyWhatWasCounted(_ directory: URL) async throws {
        let gone: UUID, kept: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            store.reconcile(observed: [try file("A.pdf", digestA), try file("B.pdf", digestB), try file("C.pdf", digestC)],
                            scanIsComplete: true, at: day)
            guard let a = store.documents.first(where: { $0.relativePath == "A.pdf" }),
                  let b = store.documents.first(where: { $0.relativePath == "B.pdf" }),
                  let c = store.documents.first(where: { $0.relativePath == "C.pdf" }) else {
                throw Failure(description: "The library could not be set up")
            }
            gone = a.id
            kept = b.id
            try require(store.update(a, title: "Old draft", context: "Superseded", tags: [], collectionIDs: []) &&
                        store.update(b, title: "Kept title", context: "Kept note", tags: ["kept"], collectionIDs: []),
                        "An edit failed")
            // Edits typed and not yet saved, kept where the editor keeps them.
            try FileManager.default.createDirectory(at: store.draftsDirectory, withIntermediateDirectories: true)
            let draftA = store.draftsDirectory.appendingPathComponent("pdf-" + a.id.uuidString + "-" + UUID().uuidString + ".json")
            let draftB = store.draftsDirectory.appendingPathComponent("pdf-" + b.id.uuidString + "-" + UUID().uuidString + ".json")
            for draft in [draftA, draftB] { try Data("{}".utf8).write(to: draft) }
            // This harness has no event loop, so the group is closed by hand.
            let undo = UndoManager()
            undo.groupsByEvent = false
            store.undoManager = undo
            undo.beginUndoGrouping()
            try require(store.hide(c), "Hide failed")
            undo.endUndoGrouping()
            try require(undo.canUndo, "Hide registered no Undo")

            // A leaves the folder, and the user taps Remove 1 PDF No Longer in the Folder….
            store.reconcile(observed: [try file("B.pdf", digestB), try file("C.pdf", digestC)], scanIsComplete: true, at: day)
            let counted = Set(store.missingDocuments.map(\.id))
            let question = PDFLibraryStore.removeMissingTitle(count: counted.count)
            try require(counted == [gone] && question == "Remove 1 PDF that is no longer in the folder?",
                        "The question did not name the one PDF counted: \(question)")
            // Before the user confirms, B leaves the folder too.
            store.reconcile(observed: [try file("C.pdf", digestC)], scanIsComplete: true, at: day)
            try require(b.isMissing && store.missingDocuments.count == 2, "B did not go missing before the confirmation")

            // Confirming forgets A only.
            let forgotten = await store.removeMissing(only: counted)
            try require(forgotten == [gone] && store.document(gone) == nil && store.document(kept) === b,
                        "Confirming Remove 1 PDF… forgot \(forgotten?.count ?? 0) PDFs and left " +
                        store.documents.map(\.relativePath).sorted().joined(separator: ", "))
            try require(b.isMissing && b.title == "Kept title" && b.context == "Kept note" && b.tags == ["kept"] &&
                        c.isHidden && !c.isMissing && store.documents.count == 2,
                        "Confirming changed a PDF it did not forget")
            try require(!FileManager.default.fileExists(atPath: draftA.path) && FileManager.default.fileExists(atPath: draftB.path),
                        "Confirming kept the forgotten PDF's unsaved edits, or discarded another PDF's")
            try require(!undo.canUndo, "Undo was kept for a library that has forgotten PDFs")
        }

        // What was confirmed lasts across a relaunch, and so does everything else.
        let store = try PDFLibraryStore(storageDirectory: directory)
        guard let b = store.document(kept), let c = store.documents.first(where: { $0.relativePath == "C.pdf" }) else {
            throw Failure(description: "A PDF that was not forgotten is gone after a relaunch")
        }
        try require(store.document(gone) == nil && store.documents.count == 2 && b.isMissing && b.title == "Kept title" &&
                    b.context == "Kept note" && b.tags == ["kept"] && c.isHidden,
                    "The removal did not last across a relaunch, or took more with it")
        // B is counted next, and its file comes back before the user confirms: nothing is forgotten.
        let counted = Set(store.missingDocuments.map(\.id))
        try require(counted == [kept], "B was not counted as missing")
        store.reconcile(observed: [try file("B.pdf", digestB), try file("C.pdf", digestC)], scanIsComplete: true, at: day)
        let none = Set<UUID>()
        let returned = await store.removeMissing(only: counted)
        let present = await store.removeMissing(only: [c.id, UUID()])
        let empty = await store.removeMissing(only: [])
        try require(returned == none && present == none && empty == none,
                    "A PDF that is in the folder, or no PDF, was forgotten")
        try require(store.document(kept) === b && !b.isMissing && b.title == "Kept title" && b.context == "Kept note" &&
                    store.documents.count == 2, "A counted PDF whose file came back was forgotten or changed")
        let several = PDFLibraryStore.removeMissingTitle(count: 2)
        try require(several == "Remove 2 PDFs that are no longer in the folder?", "The question for two PDFs read: \(several)")
        print("PASS: Remove PDFs No Longer in the Folder… names the PDFs it counted and forgets only those still missing, keeping one that left the folder while it asked")
    }

    /// On the Mac each window has its own Undo, and the library and reader pass their window's
    /// undo manager. Hide and Show are undone in the window where they happened and offered in
    /// no other, whichever window opened last, and closing a window leaves the other its Undo.
    /// Hiding several PDFs together is one step in its window. Remove PDFs No Longer in the
    /// Folder… and Start Over end Hide and Show in every window.
    @MainActor private static func hideUndoStaysWithItsWindow(_ directory: URL) async throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        store.reconcile(observed: [try file("A.pdf", digestA), try file("B.pdf", digestB), try file("C.pdf", digestC)],
                        scanIsComplete: true, at: day)
        guard let a = store.documents.first(where: { $0.relativePath == "A.pdf" }),
              let b = store.documents.first(where: { $0.relativePath == "B.pdf" }),
              let c = store.documents.first(where: { $0.relativePath == "C.pdf" }) else {
            throw Failure(description: "The library could not be set up")
        }
        let hideName = PDFLibraryStore.hideTitle(includesMissing: false)
        /// Runs `action` as one step in a window. This harness has no event loop, so the window's
        /// group is closed by hand.
        func step(in window: UndoManager, _ action: () -> Bool) -> Bool {
            window.beginUndoGrouping()
            defer { window.endUndoGrouping() }
            return action()
        }
        let first = UndoManager()
        first.groupsByEvent = false
        weak var closedWindow: UndoManager?
        try autoreleasepool {
            // A second window opens. The library view used to hand the store the undo manager of
            // whichever window appeared last, and every Hide was undone there.
            let second = UndoManager()
            second.groupsByEvent = false
            closedWindow = second
            store.undoManager = second

            try require(step(in: first) { store.hide(a, undoManager: first) } && a.isHidden, "Hide in the first window failed")
            try require(first.canUndo && first.undoActionName == hideName && !second.canUndo,
                        "A PDF hidden in the first window is not undone there: the first window offers “\(first.undoActionName)”, " +
                        "the second “\(second.undoActionName)”")
            try require(step(in: second) { store.hide(b, undoManager: second) } && b.isHidden, "Hide in the second window failed")
            try require(second.canUndo && second.undoActionName == hideName,
                        "A PDF hidden in the second window is not undone there")
            // Undo in the first window shows A again and leaves B hidden, and its Redo stays in the first.
            first.undo()
            try require(!a.isHidden && b.isHidden && first.canRedo && !first.canUndo && second.canUndo && !second.canRedo,
                        "Undo in the first window did not show its PDF again, or changed the second window's")
            first.redo()
            try require(a.isHidden && first.canUndo && first.undoActionName == hideName && !second.canRedo,
                        "Redo in the first window did not hide its PDF again there")
            second.undo()
            try require(!b.isHidden && a.isHidden && second.canRedo && first.canUndo,
                        "Undo in the second window did not show its PDF again, or changed the first window's")
        }
        // The second window is closed, and its undo manager has gone with it.
        try require(closedWindow == nil && store.undoManager == nil, "The closed window's undo manager is still held")
        try require(step(in: first) { store.hide(c, undoManager: first) } && c.isHidden, "Hide after the second window closed failed")
        try require(first.canUndo && first.undoActionName == hideName,
                    "With the second window closed, a PDF hidden in the first window is not undone there")
        first.undo()
        try require(!c.isHidden && a.isHidden, "Undo after the second window closed did not show the PDF again")

        // Several PDFs hidden together are one step in their window, as the library's batch Hide makes them.
        first.beginUndoGrouping()
        let hidBoth = store.hide(b, undoManager: first) && store.hide(c, undoManager: first)
        first.setActionName(PDFLibraryStore.hideTitle(count: 2, includesMissing: false))
        first.endUndoGrouping()
        try require(hidBoth && b.isHidden && c.isHidden && first.undoActionName == "Hide 2 PDFs in Sheaf (files stay in your folder)",
                    "Hiding two PDFs together was not one step: “\(first.undoActionName)”")
        first.undo()
        try require(!b.isHidden && !c.isHidden && a.isHidden, "One Undo did not show both PDFs hidden together again")

        // Remove PDFs No Longer in the Folder… and Start Over end Hide and Show in every window.
        let other = UndoManager()
        other.groupsByEvent = false
        try require(step(in: first) { store.unhide(a, undoManager: first) } && step(in: other) { store.hide(b, undoManager: other) } &&
                    first.canUndo && other.canUndo, "Show and Hide in two windows registered no Undo")
        store.reconcile(observed: [try file("A.pdf", digestA), try file("B.pdf", digestB)], scanIsComplete: true, at: day)
        try require(await store.removeMissing() == 1 && !first.canUndo && !first.canRedo && !other.canUndo,
                    "Remove PDFs No Longer in the Folder… left Undo in a window")
        try require(step(in: first) { store.hide(a, undoManager: first) } && step(in: other) { store.unhide(b, undoManager: other) } &&
                    first.canUndo && other.canUndo, "Hide and Show in two windows registered no Undo")
        try require(await store.startOver(), "Starting over failed")
        try require(!first.canUndo && !other.canUndo, "Start Over left Undo in a window")
        print("PASS: Hide and Show are undone in the window where they happened and in no other, also once the other window closes; a batch Hide is one step, and Remove PDFs… and Start Over end them in every window")
    }

    /// Start Over removes every record and collection, so the next scan lists the
    /// folder as it is now: nothing written before returns, even for the same contents,
    /// and a PDF that is gone is not listed. It stays that way across a relaunch.
    @MainActor private static func startingOverForgetsEverything(_ directory: URL) async throws {
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            store.reconcile(observed: [try file("old-name.pdf", digestA), try file("Gone.pdf", digestB)],
                            scanIsComplete: true, at: day)
            guard let paper = store.documents.first(where: { $0.relativePath == "old-name.pdf" }),
                  let shelf = store.addCollection("Shelf") else { throw Failure(description: "The library could not be set up") }
            try require(store.update(paper, title: "My title", context: "A note", tags: ["kept"], collectionIDs: [shelf.id]),
                        "An edit failed")
            try require(store.savePassage(in: paper, digest: digestA, page: 2, quote: "A saved passage", note: ""),
                        "Saving a passage before cleanup failed")
            store.reconcile(observed: [try file("old-name.pdf", digestA)], scanIsComplete: true)
            try require(store.documents.count == 2 && store.documents.contains(where: \.isMissing),
                        "A PDF gone from the folder was not kept as missing before starting over")

            // The gentler cleanup first: only the PDF that is gone goes.
            try require(await store.removeMissing() == 1 && store.documents.count == 1 && store.document(paper.id) === paper &&
                        paper.title == "My title" && paper.collectionIDs == [shelf.id] && paper.hasSavedPassages &&
                        store.collections.count == 1,
                        "Removing missing PDFs touched a PDF that is still in the folder, or a collection")
            try require(await store.removeMissing() == 0, "Removing missing PDFs removed something when none was missing")

            try require(await store.startOver(), "Starting over failed")
            try require(store.documents.isEmpty && store.collections.isEmpty, "Starting over left a record or a collection")
            let fresh = store.reconcile(observed: [try file("New name.pdf", digestA)], scanIsComplete: true)
            try require(fresh?.added.count == 1 && fresh?.moved.isEmpty == true && store.documents.count == 1,
                        "The scan after starting over did not list the folder afresh")
            guard let listed = store.documents.first else { throw Failure(description: "No PDF was listed") }
            try require(listed.id != paper.id && listed.title == "New name" && !listed.titleIsCustom && listed.context.isEmpty &&
                        listed.tags.isEmpty && listed.collectionIDs.isEmpty && !listed.hasSavedPassages &&
                        listed.processingState == .queued,
                        "A PDF listed after starting over carried something from before")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        try require(reopened.documents.map(\.relativePath) == ["New name.pdf"] && reopened.collections.isEmpty,
                    "Starting over did not last across a relaunch")
        print("PASS: starting over forgets every PDF and collection, and the next scan lists the folder as it is")
    }

    @MainActor private final class PressureCallbackProbe {
        var received = 0
    }

    @MainActor private static func memoryPressureCallbackCrossesToMainActor() async throws {
        let probe = PressureCallbackProbe()
        // Exercise the production callback on the same global queue as the
        // memory-pressure source, without creating actual memory pressure.
        let source = DispatchSource.makeUserDataAddSource(queue: .global(qos: .utility))
        SheafSession.installMemoryPressureHandler(on: source) {
            MainActor.assertIsolated()
            probe.received += 1
        }
        source.resume()
        defer { source.cancel() }
        source.add(data: 1)
        let deadline = ContinuousClock.now + .seconds(5)
        while probe.received == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(probe.received == 1, "The memory-pressure callback did not arrive exactly once on MainActor")
        print("PASS: the production memory-pressure callback safely crosses from a global dispatch queue to MainActor")
    }

    @MainActor private static func mixedScanKeepsRecordIdentity(_ directory: URL) throws {
        let originalID: UUID, keptID: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            store.reconcile(observed: [try file("Original.pdf", digestA), try file("Kept.pdf", digestB)],
                            scanIsComplete: true, at: day)
            guard let original = store.documents.first(where: { $0.relativePath == "Original.pdf" }),
                  let kept = store.documents.first(where: { $0.relativePath == "Kept.pdf" }) else {
                throw Failure(description: "Initial scan lost a PDF")
            }
            originalID = original.id
            keptID = kept.id
            try require(store.update(original, title: "My title", context: "My note", tags: [], collectionIDs: []),
                        "Could not annotate the original")
            let observed = try [file("Z.pdf", digestA), file("Kept.pdf", digestB, bytes: 250),
                                file("A.pdf", digestA), file("Z.pdf", digestA)]
            store.reconcile(observed: observed, scanIsComplete: true)
            try require(kept.byteCount == 250 && original.byteCount == 100 && original.relativePath == "A.pdf",
                        "The scan applied a measurement or a move to the wrong PDF")
            let revision = store.revision
            let repeated = store.reconcile(observed: observed, scanIsComplete: true)
            try require(repeated?.isEmpty == true && store.revision == revision, "A repeated scan changed the catalog")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        guard let original = reopened.document(originalID), let kept = reopened.document(keptID),
              let copy = reopened.documents.first(where: { $0.relativePath == "Z.pdf" }) else {
            throw Failure(description: "The mixed scan did not persist all three PDFs")
        }
        try require(reopened.documents.count == 3 && kept.relativePath == "Kept.pdf" && kept.byteCount == 250 &&
                    original.relativePath == "A.pdf" && original.title == "My title" && original.context == "My note" &&
                    copy.id != originalID && copy.context.isEmpty && copy.title == "Z",
                    "A new copy displaced an existing PDF or inherited its notes")
        print("PASS: a mixed scan updates the right record and keeps a moved PDF separate from its new copy after reopening")
    }

    @MainActor private static func measuredMoveRestoresSize(_ directory: URL) throws {
        let id: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            store.reconcile(observed: [try file("Then.pdf", digestA, bytes: 0)], scanIsComplete: true)
            guard let record = store.documents.first else { throw Failure(description: "Missing move fixture") }
            id = record.id
            try require(store.update(record, title: "Mine", context: "Keep", tags: ["travel"], collectionIDs: []),
                        "Could not annotate move fixture")
            let moved = try file("Now.pdf", digestA, bytes: 250)
            let partial = store.reconcile(observed: [moved], scanIsComplete: false)
            try require(partial?.waiting == ["Now.pdf"] && !record.isMissing &&
                        record.relativePath == "Then.pdf" && record.byteCount == 0, "A partial scan assumed a move")
            let complete = store.reconcile(observed: [moved], scanIsComplete: true)
            try require(complete?.moved.first?.id == id && store.document(id) === record && record.byteCount == 250,
                        "A confirmed move kept an unknown size")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        guard let record = reopened.document(id) else { throw Failure(description: "Lost a moved record") }
        try require(record.relativePath == "Now.pdf" && record.byteCount == 250 && record.title == "Mine" &&
                    record.context == "Keep" && record.tags == ["travel"], "A moved PDF lost metadata on reopen")
        let waiting = reopened.reconcile(observed: [try file("Cloud.pdf", nil, bytes: 250)], scanIsComplete: true)
        try require(waiting?.waiting == ["Cloud.pdf"] && waiting?.missing.isEmpty == true && !record.isMissing,
                    "A same-size unavailable file left the moved PDF marked missing")
        print("PASS: a verified move restores an unknown size before the next scan checks for missing PDFs")
    }

    @MainActor private static func scansKeepPersonalFields(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        try require(store.documents.isEmpty && store.collections.isEmpty, "A new library was not empty")

        let firstScan = store.reconcile(observed: [
            try file("Inbox/Scan 1.pdf", digestA), try file("Report.pdf", digestB), try file("Cloud.pdf", nil)
        ], scanIsComplete: true, at: day)
        try require(firstScan?.added.count == 2 && firstScan?.waiting == ["Cloud.pdf"], "The first scan planned the wrong additions")
        try require(store.documents.count == 2, "A PDF without readable contents was added before it could be identified")
        guard let scan = store.documents.first(where: { $0.relativePath == "Inbox/Scan 1.pdf" }),
              let report = store.documents.first(where: { $0.relativePath == "Report.pdf" }) else {
            throw Failure(description: "The first scan did not add its PDFs")
        }
        try require(scan.title == "Scan 1" && !scan.titleIsCustom && scan.processingState == .queued && scan.addedAt == day,
                    "A new PDF did not start with its file name as title, queued")
        guard let shelf = store.addCollection("Taxes") else { throw Failure(description: "A collection could not be added") }
        try require(store.update(scan, title: "Scan 1", context: "From the accountant", tags: ["#tax", "Tax", "2025"],
                                 collectionIDs: [shelf.id, UUID()]), "An edit failed")
        try require(scan.tags == ["tax", "2025"] && scan.collectionIDs == [shelf.id] && !scan.titleIsCustom,
                    "An edit did not normalize tags, drop an unknown collection, or keep the file-name title")
        try require(store.update(report, title: " Annual report ", context: "", tags: [], collectionIDs: []),
                    "A title edit failed")
        try require(report.title == "Annual report" && report.titleIsCustom, "A written title was not kept as the user's own")
        scan.processingState = .ready; report.processingState = .ready
        try store.container.mainContext.save()

        // Rename one file, move the other. Each keeps its record and personal fields.
        let scanID = scan.id, reportID = report.id
        let renamed = store.reconcile(observed: [
            try file("Taxes/2025 return.pdf", digestA), try file("Archive/Report.pdf", digestB)
        ], scanIsComplete: true)
        try require(renamed?.moved.count == 2 && renamed?.added.isEmpty == true && renamed?.missing.isEmpty == true,
                    "A rename and a move were not both recognized")
        try require(store.documents.count == 2 && store.document(scanID) === scan && store.document(reportID) === report,
                    "A renamed PDF became a new record")
        try require(scan.relativePath == "Taxes/2025 return.pdf" && scan.title == "2025 return" &&
                    scan.context == "From the accountant" && scan.tags == ["tax", "2025"] && scan.collectionIDs == [shelf.id],
                    "A renamed PDF lost personal fields or did not follow its new file name")
        try require(report.relativePath == "Archive/Report.pdf" && report.title == "Annual report",
                    "A moved PDF lost the title its user wrote")
        try require(scan.processingState == .ready, "A rename discarded finished processing of unchanged contents")

        // New contents at the same path: same record, processing starts over.
        let revised = store.reconcile(observed: [
            try file("Taxes/2025 return.pdf", digestC, bytes: 250), try file("Archive/Report.pdf", digestB)
        ], scanIsComplete: true)
        try require(revised?.revised.map(\.id) == [scanID], "Changed contents were not recognized")
        try require(scan.sha256 == digestC && scan.byteCount == 250 && scan.processingState == .queued &&
                    scan.context == "From the accountant" && store.documents.count == 2,
                    "Changed contents lost personal fields or kept stale processing")

        // An incomplete scan that does not reach a file says nothing about it.
        let partial = store.reconcile(observed: [try file("Archive/Report.pdf", digestB)], scanIsComplete: false)
        try require(partial?.missing.isEmpty == true && !scan.isMissing, "An incomplete scan marked a PDF missing")

        // A complete scan marks it missing and keeps the record. It returns with its file.
        let gone = store.reconcile(observed: [try file("Archive/Report.pdf", digestB)], scanIsComplete: true, at: day)
        try require(gone?.missing == [scanID] && scan.missingSince == day && store.documents.count == 2,
                    "A PDF that left the folder was not kept as missing")
        let later = day.addingTimeInterval(60)
        _ = store.reconcile(observed: [try file("Archive/Report.pdf", digestB)], scanIsComplete: true, at: later)
        try require(scan.missingSince == day, "A repeated scan reset when a PDF went missing")
        let back = store.reconcile(observed: [
            try file("Returned/2025.pdf", digestC, bytes: 250), try file("Archive/Report.pdf", digestB)
        ], scanIsComplete: true)
        try require(back?.moved.map(\.id) == [scanID] && !scan.isMissing && scan.context == "From the accountant" &&
                    store.documents.count == 2, "A returning PDF did not reclaim its record")

        // A scan that changes nothing saves nothing.
        let revision = store.revision
        let idle = store.reconcile(observed: [
            try file("Returned/2025.pdf", digestC, bytes: 250), try file("Archive/Report.pdf", nil, bytes: 0)
        ], scanIsComplete: true)
        try require(idle?.isEmpty == true && store.revision == revision && report.byteCount == 100,
                    "An unchanged folder republished the library or trusted a placeholder's size")
        print("PASS: scans add PDFs, follow renames and moves by content, keep personal fields across revisions, and keep missing PDFs")
    }

    @MainActor private static func editsPersistAcrossLaunches(_ directory: URL) throws {
        let id: UUID, shelfID: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            _ = store.reconcile(observed: [try file("Paper.pdf", digestA)], scanIsComplete: true, at: day)
            guard let paper = store.documents.first, let shelf = store.addCollection("Reading") else {
                throw Failure(description: "Persistence fixtures missing")
            }
            id = paper.id; shelfID = shelf.id
            let baseline = MetadataEdit(title: paper.title, context: "", tags: [], collectionIDs: [])
            var edited = baseline
            edited.context = "Read before Friday"; edited.collectionIDs = [shelfID]
            // Tags change elsewhere while the editor is open; the editor did not touch them.
            try require(store.update(paper, title: paper.title, context: "", tags: ["urgent"], collectionIDs: []),
                        "A concurrent tag edit failed")
            try require(store.update(paper, baseline: baseline, edited: edited) == [],
                        "An editor save reported a conflict for fields it did not share")
            try require(paper.tags == ["urgent"] && paper.context == "Read before Friday" && paper.collectionIDs == [shelfID],
                        "An editor save overwrote a field it did not touch")
            var stale = baseline
            stale.context = "A different note"
            try require(store.update(paper, baseline: baseline, edited: stale) == [.context] &&
                        paper.context == "Read before Friday", "Two different edits of one field were not reported")
            try require(store.update(paper, title: "  ", context: paper.context, tags: paper.tags, collectionIDs: [shelfID]) &&
                        paper.title == "Paper" && !paper.titleIsCustom, "An empty title did not return to the file name")
            try require(store.hide(paper, at: day), "Hide failed")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        guard let paper = reopened.document(id) else { throw Failure(description: "A saved PDF was not found after reopening") }
        try require(paper.relativePath == "Paper.pdf" && paper.sha256 == digestA && paper.context == "Read before Friday" &&
                    paper.tags == ["urgent"] && paper.collectionIDs == [shelfID] && paper.hiddenAt == day && paper.addedAt == day,
                    "Saved fields changed across a relaunch")
        try require(reopened.collections.map(\.id) == [shelfID], "A saved collection was not found after reopening")
        print("PASS: edits, collections, and hidden state persist across launches; editor saves keep untouched fields")
    }

    /// The editor keeps what is typed, and the values its fields started from, across closes
    /// and launches, so anything can happen between the typing and Save. A file renamed in
    /// Files or Finder and a collection deleted since are not edits a person made elsewhere:
    /// Save must not ask for the typing to be given up over them.
    @MainActor private static func editorSaveIsNotStoppedByARenameOrADeletedCollection(_ directory: URL) throws {
        /// What an editor opened on this PDF now starts from.
        func opened(_ record: PDFRecord) -> MetadataEdit {
            MetadataEdit(title: record.title, context: record.context, tags: record.tags,
                         collectionIDs: Set(record.collectionIDs))
        }
        func said(_ conflicts: Set<MetadataEdit.Field>?) -> String {
            conflicts.map { "\($0.map(\.rawValue).sorted())" } ?? "the save failed"
        }
        let store = try PDFLibraryStore(storageDirectory: directory)
        _ = store.reconcile(observed: [try file("Scan 3.pdf", digestA), try file("Letter.pdf", digestB)],
                            scanIsComplete: true, at: day)
        guard let scan = store.documents.first(where: { $0.relativePath == "Scan 3.pdf" }),
              let letter = store.documents.first(where: { $0.relativePath == "Letter.pdf" }) else {
            throw Failure(description: "Editor save fixtures missing")
        }

        // A title is typed, and the file is renamed before Save.
        let scanOpened = opened(scan)
        var scanTyped = scanOpened
        scanTyped.title = "Water bill March"
        _ = store.reconcile(observed: [try file("2026-03 water.pdf", digestA), try file("Letter.pdf", digestB)],
                            scanIsComplete: true)
        try require(scan.relativePath == "2026-03 water.pdf" && scan.title == "2026-03 water" && !scan.titleIsCustom,
                    "A renamed PDF with no written title did not take its new file name as its title")
        let titleSave = store.update(scan, baseline: scanOpened, edited: scanTyped)
        try require(titleSave == [],
                    "A typed title was called a conflict because its file was renamed: \(said(titleSave))")
        try require(scan.title == "Water bill March" && scan.titleIsCustom && scan.relativePath == "2026-03 water.pdf",
                    "A typed title was not kept as the user's own after its file was renamed")

        // Notes are typed and the title is left alone: the title still follows the file.
        let letterOpened = opened(letter)
        var letterNoted = letterOpened
        letterNoted.context = "Reply by June"
        _ = store.reconcile(observed: [try file("2026-03 water.pdf", digestA), try file("Letter from the council.pdf", digestB)],
                            scanIsComplete: true)
        let notesSave = store.update(letter, baseline: letterOpened, edited: letterNoted)
        try require(notesSave == [] && letter.context == "Reply by June",
                    "A notes edit was not saved after its file was renamed: \(said(notesSave))")
        try require(letter.title == "Letter from the council" && !letter.titleIsCustom,
                    "An untouched title did not follow its file's new name, or became the user's own")

        // The title field is emptied, which asks for the file name, and the file is renamed before Save.
        let letterReopened = opened(letter)
        var letterEmptied = letterReopened
        letterEmptied.title = ""
        _ = store.reconcile(observed: [try file("2026-03 water.pdf", digestA), try file("Council letter.pdf", digestB)],
                            scanIsComplete: true)
        let emptiedSave = store.update(letter, baseline: letterReopened, edited: letterEmptied)
        try require(emptiedSave == [] && letter.title == "Council letter" && !letter.titleIsCustom &&
                    letter.context == "Reply by June",
                    "An emptied title did not return to the new file name after a rename: \(said(emptiedSave))")

        // A collection is added in the editor, and another the PDF was in is deleted before Save.
        guard let old = store.addCollection("Old"), let new = store.addCollection("New"),
              let kept = store.addCollection("Kept"), let gone = store.addCollection("Gone") else {
            throw Failure(description: "Editor save collections missing")
        }
        try require(store.update(letter, title: letter.title, context: letter.context, tags: letter.tags,
                                 collectionIDs: [old.id]) && letter.collectionIDs == [old.id], "A membership fixture edit failed")
        let letterInOld = opened(letter)
        var letterJoinsNew = letterInOld
        letterJoinsNew.collectionIDs.insert(new.id)
        try require(store.deleteCollection(old) && letter.collectionIDs.isEmpty, "Deleting a collection left membership behind")
        let collectionSave = store.update(letter, baseline: letterInOld, edited: letterJoinsNew)
        try require(collectionSave == [],
                    "A collection added in the editor was called a conflict because another was deleted: \(said(collectionSave))")
        try require(letter.collectionIDs == [new.id] && store.documents(in: new).map(\.id) == [letter.id],
                    "A collection added in the editor was not saved after another was deleted")

        // What a person changed elsewhere is still theirs to choose between. Notes:
        let letterBeforeNotes = opened(letter)
        var letterOtherNotes = letterBeforeNotes
        letterOtherNotes.context = "Reply by July"
        try require(store.update(letter, title: letter.title, context: "Replied", tags: letter.tags,
                                 collectionIDs: Set(letter.collectionIDs)), "A notes edit elsewhere failed")
        try require(store.update(letter, baseline: letterBeforeNotes, edited: letterOtherNotes) == [.context] &&
                    letter.context == "Replied", "Notes changed elsewhere were replaced or not reported")

        // A title somebody wrote elsewhere, over a title that was only the file name when the editor opened.
        let letterBeforeTitle = opened(letter)
        var letterOtherTitle = letterBeforeTitle
        letterOtherTitle.title = "Council"
        try require(store.update(letter, title: "Letter about the bins", context: letter.context, tags: letter.tags,
                                 collectionIDs: Set(letter.collectionIDs)) && letter.titleIsCustom, "A title edit elsewhere failed")
        try require(store.update(letter, baseline: letterBeforeTitle, edited: letterOtherTitle) == [.title] &&
                    letter.title == "Letter about the bins" && letter.titleIsCustom,
                    "A title written elsewhere was replaced or not reported")

        // Membership of a collection that is still there, taken away elsewhere beside a deleted one.
        try require(store.update(scan, title: scan.title, context: scan.context, tags: scan.tags,
                                 collectionIDs: [kept.id, gone.id]) && scan.titleIsCustom, "A membership fixture edit failed")
        let scanInBoth = opened(scan)
        var scanJoinsNew = scanInBoth
        scanJoinsNew.collectionIDs.insert(new.id)
        try require(store.deleteCollection(gone) && store.setCollectionMembership(false, of: scan, in: kept) &&
                    scan.collectionIDs.isEmpty, "A membership change elsewhere failed")
        try require(store.update(scan, baseline: scanInBoth, edited: scanJoinsNew) == [.collections] &&
                    scan.collectionIDs.isEmpty && scan.title == "Water bill March",
                    "Membership changed elsewhere was replaced or not reported")
        print("PASS: an editor save keeps a typed title after its file was renamed and ignores a deleted collection (an untouched title still follows its file, an emptied title returns to the new file name, and notes, a written title, and membership of a collection that is still there stay conflicts when changed elsewhere)")
    }

    @MainActor private static func archivedMembershipFollowsTheSavedPDF(_ directory: URL) throws {
        let expected: Set<UUID>
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            store.reconcile(observed: [try file("Draft.pdf", digestA)], scanIsComplete: true)
            guard let paper = store.documents.first, let old = store.addCollection("Old"),
                  let recent = store.addCollection("Recent"), let first = store.addCollection("First"),
                  let second = store.addCollection("Second"), let third = store.addCollection("Third") else {
                throw Failure(description: "Missing archive fixtures")
            }
            func snapshot() -> MetadataEdit {
                MetadataEdit(title: paper.title, context: paper.context, tags: paper.tags,
                             collectionIDs: Set(paper.collectionIDs))
            }
            try require(store.setCollectionMembership(true, of: paper, in: old), "Missing initial membership")
            let baseline = snapshot()
            var draft = baseline
            draft.collectionIDs.insert(first.id)
            draft.context = "Keep this note"
            try require(store.setCollectionMembership(false, of: paper, in: old)
                        && store.setCollectionMembership(true, of: paper, in: recent)
                        && store.setArchived(true, for: old) && store.setArchived(true, for: recent),
                        "Could not change the memberships before archiving")
            try require(store.update(paper, baseline: baseline, edited: draft) == []
                        && Set(paper.collectionIDs) == [recent.id, first.id] && paper.context == draft.context,
                        "A hidden membership blocked a save or changed with a stale draft")

            let opened = snapshot()
            var typed = opened
            typed.collectionIDs = [old.id, second.id, UUID()] // A stale draft can include a deleted ID.
            try require(store.editorCollectionIDs([], current: opened.collectionIDs) == [recent.id],
                        "An empty edit dropped the current archived membership")
            try require(store.setCollectionMembership(true, of: paper, in: third), "Could not edit another active group")
            let beforeConflict = store.revision
            try require(store.update(paper, baseline: opened, edited: typed) == [.collections]
                        && store.revision == beforeConflict && Set(paper.collectionIDs) == [recent.id, first.id, third.id],
                        "A live conflict was lost or changed the library")
            // Keep my edit puts today's saved IDs into the baseline and keeps the typed IDs.
            let current = snapshot()
            expected = [recent.id, second.id]
            try require(store.editorCollectionIDs(typed.collectionIDs, current: current.collectionIDs) == expected
                        && store.update(paper, baseline: current, edited: typed) == []
                        && Set(paper.collectionIDs) == expected, "The preview or Keep my edit changed an archive")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        try require(reopened.documents.count == 1 && Set(reopened.documents[0].collectionIDs) == expected
                    && reopened.documents[0].context == "Keep this note", "Archived choices did not persist")
        print("PASS: recovered edits preserve current archived memberships and still ask about active conflicts")
    }

    @MainActor private static func collectionMembershipChangesOnlyMembership(_ directory: URL) throws {
        // Native UUID ordering must match the order written by earlier builds.
        let boundaries = ["00000000-0000-0000-0000-0000000000FF", "00000000-0000-0000-0000-000000000100",
                          "80000000-0000-0000-0000-000000000000", "7FFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
                          "00000000-0000-0000-8000-000000000000", "00000000-0000-0000-7FFF-FFFFFFFFFFFF"]
            .compactMap { UUID(uuidString: $0) }
        try require(boundaries.count == 6 && boundaries.sorted() == boundaries.sorted(by: { $0.uuidString < $1.uuidString }),
                    "Native UUID order differs from the saved membership order")
        let id: UUID, readingID: UUID, oldID: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            _ = store.reconcile(observed: [try file("Notes/Paper.pdf", digestA)], scanIsComplete: true, at: day)
            guard let paper = store.documents.first, let reading = store.addCollection("Reading"),
                  let old = store.addCollection("Old") else {
                throw Failure(description: "Membership fixtures missing")
            }
            id = paper.id; readingID = reading.id; oldID = old.id
            try require(store.update(paper, title: "My paper", context: "Kept note", tags: ["kept"], collectionIDs: [oldID]),
                        "A membership fixture edit failed")
            try require(store.setArchived(true, for: old), "Archiving a fixture collection failed")
            try require(paper.titleIsCustom, "A written title was not kept as the user's own")
            // Renaming the file to the title the user wrote makes that title equal the
            // file name's default. It is still the user's title, and a membership
            // change must not turn it back into a default one.
            _ = store.reconcile(observed: [try file("Notes/My paper.pdf", digestA)], scanIsComplete: true, at: day)
            try require(paper.relativePath == "Notes/My paper.pdf" && paper.title == "My paper" && paper.titleIsCustom,
                        "A file renamed to its written title lost that title's protection")

            try require(store.setCollectionMembership(true, of: paper, in: reading), "Adding a PDF to a collection failed")
            try require(Set(paper.collectionIDs) == [readingID, oldID] && store.documents(in: reading).map(\.id) == [id],
                        "Adding a PDF to a collection did not add it, or dropped an archived collection's membership")
            try require(store.setCollectionMembership(true, of: paper, in: reading) && paper.collectionIDs.count == 2,
                        "Adding a PDF to a collection it is in twice duplicated its membership")
            try require(paper.title == "My paper" && paper.titleIsCustom && paper.context == "Kept note" && paper.tags == ["kept"],
                        "Adding a PDF to a collection changed its other fields")

            try require(store.setCollectionMembership(false, of: paper, in: reading), "Removing a PDF from a collection failed")
            try require(paper.collectionIDs == [oldID] && store.documents(in: reading).isEmpty,
                        "Removing a PDF from one collection did not remove it, or removed an archived collection's membership")
            try require(paper.title == "My paper" && paper.titleIsCustom && paper.context == "Kept note" && paper.tags == ["kept"],
                        "Removing a PDF from a collection changed its other fields")
            try require(store.setCollectionMembership(true, of: paper, in: reading), "Adding a PDF back to a collection failed")
        }
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        guard let paper = reopened.document(id) else { throw Failure(description: "A PDF was not found after reopening") }
        let savedOrder = [readingID, oldID].sorted { $0.uuidString < $1.uuidString }
        try require(paper.collectionIDs == savedOrder && paper.title == "My paper" && paper.titleIsCustom &&
                    paper.context == "Kept note" && paper.tags == ["kept"],
                    "A membership change did not persist, or changed other fields across a relaunch")
        print("PASS: one collection can be added to or removed from a PDF without touching its other fields")
    }

    @MainActor private static func exportedCollectionOrder(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        _ = store.reconcile(observed: [try file("Atlas.pdf", digestA), try file("Notes.pdf", digestB)],
                            scanIsComplete: true, at: day)
        let names = ["Shelf 10", "Åland", "Shelf 2", "東京", "Élan"]
        let entries = names.map { PDFLibraryExport.CollectionEntry(name: $0, archived: $0 == "Shelf 2") }
        let papers = store.documents.map {
            PDFLibraryExport.PDFEntry(sha256: $0.sha256, relativePath: $0.relativePath, title: nil, notes: "", tags: [],
                                      collections: $0.sha256 == digestA ? names : ["Élan"])
        }
        let change = store.importMetadata(PDFLibraryExport(exportedAt: day, collections: entries, pdfs: papers), at: day)
        try require(change?.filled == 2 && change?.collectionsCreated == names.count, "Collection order setup failed")
        let expected = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let export = store.exportMetadata(at: day)
        try require(export.pdfs.map(\.collections) == [expected, ["Élan"]] && export.collections.map(\.name) == expected &&
                    export.collections.filter(\.archived).map(\.name) == ["Shelf 2"], "Export changed membership order")
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        try require(try reopened.exportMetadata(at: day).encoded() == export.encoded(), "Collection order changed on reopen")
        let original = reopened.collections
        try reopened.refresh()
        try require(original.count == names.count && reopened.collections.map(\.name) == expected &&
                    zip(original, reopened.collections).allSatisfy { $0 === $1 }, "Reload changed collection order or identity")
        guard let shelf = original.first(where: { $0.name == "Shelf 10" }) else {
            throw Failure(description: "Collection to rename missing")
        }
        let renamed = names.map { $0 == "Shelf 10" ? "Shelf 1" : $0 }
        try require(reopened.renameCollection(shelf, to: "Shelf 1") &&
                    reopened.collections.map(\.name) == renamed.sorted { $0.localizedStandardCompare($1) == .orderedAscending } &&
                    reopened.collections.filter(\.isArchived).map(\.name) == ["Shelf 2"], "Reload ignored a collection rename")
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        try require(PDFLibraryStore.collectionOrder(of: [("Shelf", ids[1]), ("Shelf", ids[0])]) == [1, 0],
                    "A tie in collection names ignored UUID order")
        print("PASS: collections and exported memberships keep localized order and archived names across launches")
    }

    @MainActor private static func customTitleMatchesFilename(_ directory: URL) throws {
        let original = directory.appendingPathComponent("Original")
        let matching = try file("Atlas.pdf", digestA)
        do {
            let store = try PDFLibraryStore(storageDirectory: original)
            _ = store.reconcile(observed: [try file("Scan.pdf", digestA)], scanIsComplete: true)
            guard let paper = store.documents.first else { throw Failure(description: "Title fixture missing") }
            try require(store.update(paper, title: "Atlas", context: "", tags: [], collectionIDs: []), "Title failed")
            _ = store.reconcile(observed: [matching], scanIsComplete: true)
            let opened = MetadataEdit(title: paper.title, context: paper.context, tags: [], collectionIDs: [])
            var edited = opened
            edited.context = "See page 3"
            try require(store.update(paper, baseline: opened, edited: edited) == [] && paper.titleIsCustom,
                        "Editing only notes turned a written title into a file name")
        }
        let source = try PDFLibraryStore(storageDirectory: original)
        let exported = try PDFLibraryExport.decode(source.exportMetadata().encoded())
        try require(exported.pdfs.first?.title == "Atlas" && exported.pdfs.first?.notes == "See page 3",
                    "The written title or note was lost on reopening or export")
        let destination = try PDFLibraryStore(storageDirectory: directory.appendingPathComponent("Destination"))
        _ = destination.reconcile(observed: [matching], scanIsComplete: true)
        try require(destination.importMetadata(exported)?.filled == 1 &&
                    destination.importMetadata(exported)?.filled == 0, "Import failed or repeated changes")
        for store in [source, destination] {
            _ = store.reconcile(observed: [try file("Maps.pdf", digestA)], scanIsComplete: true)
            guard let paper = store.documents.first else { throw Failure(description: "Title fixture lost") }
            try require(paper.title == "Atlas" && paper.titleIsCustom && paper.context == "See page 3",
                        "A later rename replaced a written or imported title")
            try require(store.update(paper, title: "", context: paper.context, tags: [], collectionIDs: []),
                        "Clearing the title failed")
            _ = store.reconcile(observed: [try file("Roads.pdf", digestA)], scanIsComplete: true)
            try require(paper.title == "Roads" && !paper.titleIsCustom && store.exportMetadata().pdfs.first?.title == nil,
                        "Clearing the title did not restore file-name tracking")
        }
        print("PASS: a written title matching the filename survives notes, reopening, export, import and a later rename")
    }

    @MainActor private static func exportedMetadataImportsIntoAnotherLibrary(_ directory: URL) throws {
        let digestD = String(repeating: "d", count: 64), digestE = String(repeating: "e", count: 64)
        let source = try PDFLibraryStore(storageDirectory: directory.appendingPathComponent("A"))
        _ = source.reconcile(observed: [
            try file("Paper.pdf", digestA), try file("Scan.pdf", digestC), try file("Gone.pdf", digestD)
        ], scanIsComplete: true, at: day.addingTimeInterval(-60))
        _ = source.reconcile(observed: [
            try file("Paper.pdf", digestA), try file("Work/Report.pdf", digestB), try file("Scan.pdf", digestC)
        ], scanIsComplete: true, at: day)
        guard let paperA = source.documents.first(where: { $0.relativePath == "Paper.pdf" }),
              let reportA = source.documents.first(where: { $0.relativePath == "Work/Report.pdf" }),
              let scanA = source.documents.first(where: { $0.relativePath == "Scan.pdf" }),
              let reading = source.addCollection("Reading"), let work = source.addCollection("Work") else {
            throw Failure(description: "Export fixtures missing")
        }
        try require(source.update(paperA, title: "Field notes", context: "Read on the train", tags: ["field", "2025"],
                                  collectionIDs: [reading.id]) &&
                    source.update(reportA, title: "Annual report", context: "Check page 4", tags: ["work"],
                                  collectionIDs: [work.id]) &&
                    source.update(scanA, title: scanA.title, context: "From the first device", tags: ["scan"],
                                  collectionIDs: [reading.id]) &&
                    source.setArchived(true, for: work, at: day) && source.hide(scanA, at: day),
                    "Export fixture edits failed")

        let export = source.exportMetadata(at: day)
        let data = try export.encoded()
        try require(source.documents.first?.relativePath == "Work/Report.pdf" &&
                    export.pdfs.map(\.relativePath) == ["Gone.pdf", "Paper.pdf", "Scan.pdf", "Work/Report.pdf"],
                    "Export used library order or lost a missing or hidden PDF")
        let reopenedSource = try PDFLibraryStore(storageDirectory: directory.appendingPathComponent("A"))
        try require(try reopenedSource.exportMetadata(at: day).encoded() == data,
                    "The same export changed after reopening the library")
        let text = String(decoding: data, as: UTF8.self)
        try require(try PDFLibraryExport.decode(data) == export, "An exported file did not read back as written")
        try require(export.pdfs.count == 4 && export.pdfs.allSatisfy { !$0.relativePath.hasPrefix("/") } &&
                    !text.contains(directory.path) && !text.contains("file://"),
                    "An export left out a PDF or wrote an absolute path")
        try require(export.pdfs.first { $0.relativePath == "Scan.pdf" }?.title == nil &&
                    export.pdfs.first { $0.relativePath == "Paper.pdf" }?.title == "Field notes" &&
                    export.collections == [.init(name: "Reading", archived: false), .init(name: "Work", archived: true)],
                    "An export listed a file-name title as written, or lost a collection's archived state")
        var wrongFormat = export; wrongFormat.format = "Something else"
        var newer = export; newer.version = PDFLibraryExport.currentVersion + 1
        try require((try? PDFLibraryExport.decode(wrongFormat.encoded())) == nil &&
                    (try? PDFLibraryExport.decode(newer.encoded())) == nil &&
                    (try? PDFLibraryExport.decode(Data("{}".utf8))) == nil,
                    "A file that is not this export, or one from a newer version, was accepted")

        // Another device: the same PDFs, one renamed, one title already written, notes of its own, and a PDF of its own.
        let otherDirectory = directory.appendingPathComponent("B")
        let paperID: UUID, reportID: UUID, scanID: UUID, ownID: UUID
        do {
            let other = try PDFLibraryStore(storageDirectory: otherDirectory)
            _ = other.reconcile(observed: [
                try file("Paper.pdf", digestA), try file("Renamed report.pdf", digestB), try file("Scan.pdf", digestC),
                try file("Own.pdf", digestE)
            ], scanIsComplete: true, at: day)
            guard let paper = other.documents.first(where: { $0.relativePath == "Paper.pdf" }),
                  let report = other.documents.first(where: { $0.relativePath == "Renamed report.pdf" }),
                  let scan = other.documents.first(where: { $0.relativePath == "Scan.pdf" }),
                  let own = other.documents.first(where: { $0.relativePath == "Own.pdf" }) else {
                throw Failure(description: "Import fixtures missing")
            }
            paperID = paper.id; reportID = report.id; scanID = scan.id; ownID = own.id
            try require(other.update(paper, title: "My own title", context: "", tags: ["mine"], collectionIDs: []) &&
                        other.update(scan, title: scan.title, context: "Written here", tags: [], collectionIDs: []),
                        "Import fixture edits failed")

            let first = other.importMetadata(try PDFLibraryExport.decode(data), at: day)
            try require(first?.matched == 3, "An import reported \(String(describing: first)) matched PDFs instead of 3")
            try require(first?.unmatched == 1 && first?.kept == 2 && first?.filled == 3,
                        "An import did not count the PDF with no match, the two that kept this device's title or notes, " +
                        "and the three it filled: \(String(describing: first))")
            try require(first?.collectionsCreated == 2,
                        "An import that created two collections reported \(String(describing: first))")
            guard let readingB = other.collections.first(where: { $0.name == "Reading" }),
                  let workB = other.collections.first(where: { $0.name == "Work" }) else {
                throw Failure(description: "An import did not create the exported collections")
            }
            try require(other.collections.count == 2 && !readingB.isArchived && workB.isArchived,
                        "An import created the wrong collections or lost their archived state")
            try require(paper.title == "My own title" && paper.titleIsCustom && paper.context == "Read on the train" &&
                        paper.tags == ["mine", "field", "2025"] && paper.collectionIDs == [readingB.id],
                        "An import replaced a written title, or did not add notes, tags, and collection to an exact match")
            try require(report.relativePath == "Renamed report.pdf" && report.title == "Annual report" && report.titleIsCustom &&
                        report.context == "Check page 4" && report.tags == ["work"] && report.collectionIDs == [workB.id],
                        "An import did not carry fields to a renamed PDF matched by its contents")
            try require(scan.title == "Scan" && !scan.titleIsCustom && scan.context == "Written here" &&
                        scan.tags == ["scan"] && scan.collectionIDs == [readingB.id],
                        "An import replaced notes this device had, or did not merge tags and collections")
            try require(own.title == "Own" && own.context.isEmpty && own.tags.isEmpty && own.collectionIDs.isEmpty,
                        "An import changed a PDF the file does not list")
            try require(other.documents.count == 4 && other.documents.allSatisfy { !$0.isHidden && !$0.isMissing },
                        "An import created or removed a PDF, or hid or marked one missing")

            let revision = other.revision
            let second = other.importMetadata(export, at: day)
            try require(second?.matched == 3 && second?.filled == 0 && second?.unmatched == 1 && second?.kept == 2 &&
                        other.revision == revision &&
                        other.collections.count == 2 && paper.tags == ["mine", "field", "2025"] &&
                        paper.collectionIDs == [readingB.id] && scan.context == "Written here",
                        "A second import of the same file changed the library")
            try require(second?.collectionsCreated == 0,
                        "A second import reported collections it did not create: \(String(describing: second))")
        }
        let reopened = try PDFLibraryStore(storageDirectory: otherDirectory)
        guard let paper = reopened.document(paperID), let report = reopened.document(reportID),
              let scan = reopened.document(scanID), let own = reopened.document(ownID) else {
            throw Failure(description: "An imported library lost a PDF across a relaunch")
        }
        try require(paper.title == "My own title" && paper.context == "Read on the train" &&
                    report.title == "Annual report" && report.context == "Check page 4" &&
                    scan.context == "Written here" && scan.tags == ["scan"] && own.tags.isEmpty &&
                    reopened.collections.map(\.name) == ["Reading", "Work"] && !scan.isHidden,
                    "Imported fields did not persist across a relaunch")
        print("PASS: exported titles, notes, tags, and collections import into another library, filling only empty fields and merging tags and collections")
    }

    /// A hand-built file read into a library with PDFs of its own. Every count
    /// differs from the others, so one taken from the wrong side or by another
    /// rule gives a different number: 6 matched, 4 filled, 2 kept, 5 unmatched,
    /// 1 collection created, and 3 PDFs here that the file does not list.
    @MainActor private static func importCountsComeFromTheFile(_ directory: URL) throws {
        func digest(_ pair: String) -> String { String(repeating: pair, count: 32) }
        func entry(_ path: String, _ pair: String, title: String? = nil, notes: String = "", tags: [String] = [],
                   collections: [String] = []) -> PDFLibraryExport.PDFEntry {
            .init(sha256: digest(pair), relativePath: path, title: title, notes: notes, tags: tags, collections: collections)
        }
        let store = try PDFLibraryStore(storageDirectory: directory)
        _ = store.reconcile(observed: [
            try file("Both.pdf", digest("01")), try file("Notes only.pdf", digest("02")),
            try file("Titled.pdf", digest("03")), try file("Spaced.pdf", digest("04")),
            try file("Empty.pdf", digest("05")), try file("Moved here.pdf", digest("06")),
            try file("Only here 1.pdf", digest("a1")), try file("Only here 2.pdf", digest("a2")),
            try file("Only here 3.pdf", digest("a3"))
        ], scanIsComplete: true, at: day)
        func record(_ path: String) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == path }) else {
                throw Failure(description: "Import count fixture is missing \(path)")
            }
            return record
        }
        let both = try record("Both.pdf"), notesOnly = try record("Notes only.pdf"), titled = try record("Titled.pdf")
        let spaced = try record("Spaced.pdf"), empty = try record("Empty.pdf"), moved = try record("Moved here.pdf")
        guard let shelf = store.addCollection("Existing shelf") else {
            throw Failure(description: "Import count fixture could not add a collection")
        }
        try require(store.update(both, title: "Mine", context: "My note", tags: [], collectionIDs: []) &&
                    store.update(notesOnly, title: notesOnly.title, context: "Written here", tags: [], collectionIDs: []) &&
                    store.update(titled, title: "Kept title", context: "Only here", tags: [], collectionIDs: []) &&
                    store.update(spaced, title: "Same", context: "Same note", tags: [], collectionIDs: []) &&
                    store.update(empty, title: empty.title, context: "", tags: [], collectionIDs: [shelf.id]),
                    "Import count fixture edits failed")

        let export = PDFLibraryExport(exportedAt: day, collections: [
            .init(name: "existing shelf", archived: false), .init(name: "New shelf", archived: false)
        ], pdfs: [
            // Title and notes both differ from this device's: one PDF kept, not two.
            entry("Both.pdf", "01", title: "Theirs", notes: "Their note"),
            // Only the notes differ: kept, and it gains a tag.
            entry("Notes only.pdf", "02", notes: "Written there", tags: ["added"]),
            // The file has no title and no notes for it, so nothing was kept against the file; it gains a collection.
            entry("Titled.pdf", "03", collections: ["existing shelf"]),
            // Only spaces and line ends differ: not kept, and nothing to gain.
            entry("Spaced.pdf", "04", title: "  Same \n", notes: " Same note\n"),
            // Keep the membership already here and add the new one just once.
            entry("Empty.pdf", "05", title: "From the file", notes: "File note", tags: ["x"],
                  collections: ["New shelf", "new SHELF"]),
            // The same contents under another name on the other device.
            entry("Moved there.pdf", "06", notes: "Carried"),
            // Five PDFs this device does not have. A collection only they name is not made.
            entry("Elsewhere 1.pdf", "b1", title: "Away", notes: "Not here", tags: ["away"], collections: ["Never made"]),
            entry("Elsewhere 2.pdf", "b2"), entry("Elsewhere 3.pdf", "b3"), entry("Elsewhere 4.pdf", "b4"),
            entry("Elsewhere 5.pdf", "b5", notes: "Not here either")
        ])
        let first = store.importMetadata(try PDFLibraryExport.decode(export.encoded()), at: day)
        try require(first?.matched == 6 && first?.filled == 4 && first?.kept == 2 && first?.unmatched == 5,
                    "An import where 6 PDFs match, 4 gain something, 2 keep a differing title or notes, and 5 in the file " +
                    "have no PDF here counted \(String(describing: first))")
        try require(first?.collectionsCreated == 1 && store.collections.map(\.name) == ["Existing shelf", "New shelf"],
                    "An import that created one collection reported \(String(describing: first)) " +
                    "and left \(store.collections.map(\.name))")
        guard let newShelf = store.collections.first(where: { $0.name == "New shelf" }) else {
            throw Failure(description: "An import did not create the collection the file lists")
        }
        try require(both.title == "Mine" && both.context == "My note" && both.tags.isEmpty && both.collectionIDs.isEmpty &&
                    spaced.title == "Same" && spaced.context == "Same note" && spaced.tags.isEmpty &&
                    spaced.collectionIDs.isEmpty,
                    "An import changed a PDF it reported as not filled")
        try require(notesOnly.context == "Written here" && notesOnly.tags == ["added"] && !notesOnly.titleIsCustom &&
                    titled.title == "Kept title" && titled.context == "Only here" && titled.collectionIDs == [shelf.id] &&
                    empty.title == "From the file" && empty.titleIsCustom && empty.context == "File note" &&
                    empty.tags == ["x"] &&
                    empty.collectionIDs == [shelf.id, newShelf.id].sorted(by: { $0.uuidString < $1.uuidString }) &&
                    moved.relativePath == "Moved here.pdf" && moved.context == "Carried" && !moved.titleIsCustom,
                    "An import did not fill the four PDFs it reported as filled, or replaced what one already had")
        try require(store.documents.count == 9 &&
                    store.documents.filter { $0.relativePath.hasPrefix("Only here") }.allSatisfy {
                        !$0.titleIsCustom && $0.context.isEmpty && $0.tags.isEmpty && $0.collectionIDs.isEmpty
                    }, "An import created a PDF, or changed one the file does not list")

        let revision = store.revision
        let memberships = empty.collectionIDs
        let second = store.importMetadata(export, at: day)
        try require(empty.collectionIDs == memberships && second?.matched == 6 && second?.filled == 0 &&
                    second?.kept == 2 && second?.unmatched == 5 &&
                    second?.collectionsCreated == 0 && store.revision == revision && store.collections.count == 2,
                    "A second import of the hand-built file counted \(String(describing: second)) or changed the library")

        // Every PDF in this file matches and gains nothing, but the file lists a collection this device does not have.
        let onlyACollection = PDFLibraryExport(exportedAt: day, collections: [.init(name: "Ideas", archived: false)], pdfs: [
            entry("Both.pdf", "01", title: "Mine", notes: "My note"), entry("Spaced.pdf", "04", title: "Same", notes: "Same note")
        ])
        let third = store.importMetadata(onlyACollection, at: day)
        try require(third?.matched == 2 && third?.filled == 0 && third?.kept == 0 && third?.unmatched == 0 &&
                    store.collections.map(\.name) == ["Existing shelf", "Ideas", "New shelf"] && both.collectionIDs.isEmpty,
                    "An import of a file that only adds a collection counted \(String(describing: third)) " +
                    "and left \(store.collections.map(\.name))")
        try require(third?.collectionsCreated == 1,
                    "An import that created a collection and filled no PDF reported \(String(describing: third))")
        let said = third?.message(total: onlyACollection.pdfs.count, fillLater: nil) ?? ""
        try require(said == "Imported. 2 of 2 PDFs in the file match a PDF here. 1 collection from the file was added. " +
                    "No PDF got anything new. Nothing this device already had was replaced.",
                    "An import that only created a collection said: \(said)")
        let archive = PDFLibraryExport(exportedAt: day, collections: [.init(name: "Archive", archived: true)], pdfs: [])
        let added = store.importMetadata(try PDFLibraryExport.decode(archive.encoded()), at: day)
        let savedRevision = store.revision
        let repeated = store.importMetadata(archive, at: day)
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        try require(added?.matched == 0 && added?.unmatched == 0 && added?.filled == 0 && added?.kept == 0 &&
                    added?.collectionsCreated == 1 && repeated?.collectionsCreated == 0 && store.revision == savedRevision &&
                    reopened.documents.count == 9 && reopened.collections.contains { $0.name == "Archive" && $0.isArchived },
                    "Importing only an archived collection changed PDF counts or lost the collection")
        print("PASS: importing an archived collection without PDF entries saves it once")
        print("PASS: an import counts the file's PDFs that match, gain something, keep a differing title or notes, and have no PDF here, each PDF once, and the collections it created")
    }

    /// The matching rule's edges: contents and path together, then contents only
    /// one PDF here has, then path. A path match comes last, a hash two PDFs here
    /// share matches neither, a PDF is matched once however many entries share
    /// its contents, and collections are matched by name whatever the capitals,
    /// keeping the archived state this device gave them.
    @MainActor private static func importMatchingEdgeCases(_ directory: URL) throws {
        func digest(_ pair: String) -> String { String(repeating: pair, count: 32) }
        func entry(_ path: String, _ pair: String, notes: String = "", tags: [String] = [],
                   collections: [String] = []) -> PDFLibraryExport.PDFEntry {
            .init(sha256: digest(pair), relativePath: path, title: nil, notes: notes, tags: tags, collections: collections)
        }
        let store = try PDFLibraryStore(storageDirectory: directory)
        _ = store.reconcile(observed: [
            try file("Revised.pdf", digest("11")),
            try file("Copy 1.pdf", digest("21")), try file("Copy 2.pdf", digest("21")),
            try file("Single.pdf", digest("31")),
            try file("Here.pdf", digest("41")), try file("Elsewhere.pdf", digest("42"))
        ], scanIsComplete: true, at: day)
        func record(_ path: String) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == path }) else {
                throw Failure(description: "Import matching fixture is missing \(path)")
            }
            return record
        }
        let revised = try record("Revised.pdf"), copy1 = try record("Copy 1.pdf"), copy2 = try record("Copy 2.pdf")
        let single = try record("Single.pdf"), here = try record("Here.pdf"), elsewhere = try record("Elsewhere.pdf")
        guard let reading = store.addCollection("reading"), let open = store.addCollection("Open shelf") else {
            throw Failure(description: "Import matching fixture could not add its collections")
        }
        try require(store.documents.count == 6 && !reading.isArchived && !open.isArchived,
                    "Import matching fixture did not start with six PDFs and two open collections")

        let export = PDFLibraryExport(exportedAt: day, collections: [
            .init(name: "Reading", archived: false), .init(name: "Open shelf", archived: true)
        ], pdfs: [
            // Same path, other contents, and no PDF here has those contents: matched by path.
            entry("Revised.pdf", "12", notes: "Revised note", tags: ["revised"], collections: ["Reading"]),
            // Contents two PDFs here share, at a path not here: neither is matched by contents.
            entry("Copy elsewhere.pdf", "21", notes: "Shared", tags: ["shared"]),
            // Two entries with the contents of one PDF here: the first claims it, the second is left over.
            entry("First copy.pdf", "31", notes: "First", tags: ["first"]),
            entry("Second copy.pdf", "31", notes: "Second", tags: ["second"], collections: ["Open shelf"]),
            // A path here with other contents that one PDF here has: contents win, the path comes last.
            entry("Here.pdf", "42", notes: "By contents", tags: ["contents"])
        ])
        let result = store.importMetadata(try PDFLibraryExport.decode(export.encoded()), at: day)
        try require(result?.matched == 3 && result?.filled == 3 && result?.kept == 0 && result?.unmatched == 2 &&
                    result?.collectionsCreated == 0,
                    "An import with 3 PDFs matched once each, 3 filled, 2 left over, and no new collection " +
                    "counted \(String(describing: result))")

        try require(revised.context == "Revised note" && revised.tags == ["revised"] &&
                    revised.collectionIDs == [reading.id] && revised.sha256 == digest("11") &&
                    revised.relativePath == "Revised.pdf",
                    "An entry whose path matched and whose contents differed did not fill that PDF, or changed its file")
        try require(copy1.context.isEmpty && copy1.tags.isEmpty && copy1.collectionIDs.isEmpty &&
                    copy2.context.isEmpty && copy2.tags.isEmpty && copy2.collectionIDs.isEmpty,
                    "An entry whose contents two PDFs here share filled one of them")
        try require(single.context == "First" && single.tags == ["first"] && single.collectionIDs.isEmpty,
                    "A PDF claimed by one entry took fields from a second entry with the same contents: " +
                    "notes “\(single.context)”, tags \(single.tags)")
        try require(elsewhere.context == "By contents" && elsewhere.tags == ["contents"] &&
                    here.context.isEmpty && here.tags.isEmpty && here.collectionIDs.isEmpty,
                    "An entry was matched by its path before its contents")

        let collectionIDs = Set(store.collections.map(\.id))
        let names = store.collections.map(\.name)
        try require(store.collections.count == 2 && collectionIDs == [reading.id, open.id] && reading.name == "reading",
                    "An import made a second collection for a name that differs only in capitals, or renamed one: \(names)")
        try require(!reading.isArchived && !open.isArchived && store.archivedCollections.isEmpty,
                    "An import archived a collection this device has open")
        try require(store.documents.count == 6 && store.documents.allSatisfy { !$0.isHidden && !$0.isMissing && !$0.titleIsCustom },
                    "An import created or removed a PDF, hid or marked one missing, or wrote a title")
        let repeated = [" Élan ", "E\u{301}lan", "reading", " Trail ", "TRAIL", " "]
        let memberships = PDFLibraryExport(exportedAt: day, collections: [
            .init(name: "Élan", archived: true), .init(name: "ÉLAN", archived: false)
        ], pdfs: [
            entry("Revised.pdf", "11", collections: repeated),
            entry("Single.pdf", "31", collections: repeated),
            entry("Absent.pdf", "99", collections: ["Unmatched"])
        ])
        let additions = store.importMetadata(memberships, at: day)
        guard let elan = store.collections.first(where: { $0.name == "Élan" }),
              let trail = store.collections.first(where: { $0.name == "Trail" }) else {
            throw Failure(description: "Repeated membership fixture lost a collection")
        }
        let expected: Set<UUID> = [reading.id, elan.id, trail.id]
        try require(additions?.collectionsCreated == 2 && additions?.unmatched == 1 && additions?.filled == 2 &&
                    store.collections.count == 4 && elan.isArchived && !trail.isArchived &&
                    Set(revised.collectionIDs) == expected && Set(single.collectionIDs) == expected,
                    "Repeated names changed membership, archive state or unmatched collections")
        let revision = store.revision
        try require(store.importMetadata(memberships, at: day)?.filled == 0 && store.revision == revision,
                    "Repeating the membership import wrote the same values again")
        print("PASS: import matches by path last, matches no PDF by contents two PDFs share, claims each PDF once, and joins collections by name keeping their archived state")
    }

    @MainActor private static func metadataFileSizeLimits(_ area: URL) async throws {
        let export = PDFLibraryExport(exportedAt: day, collections: [.init(name: "To read", archived: true)], pdfs: [
            .init(sha256: digestA, relativePath: "Été/図.pdf", title: "A title", notes: "三\n\"two\"",
                  tags: ["C#"], collections: ["To read"])
        ])
        let pretty = try export.encoded()
        try require(pretty.contains(10) && (try export.encoded(maximumBytes: pretty.count)) == pretty,
                    "The normal export lost its formatting at the byte limit")
        let compact = try export.encoded(maximumBytes: pretty.count - 1)
        try require(compact.count < pretty.count && (try PDFLibraryExport.decode(compact)) == export
                    && (try export.encoded(maximumBytes: compact.count)) == compact, "Compact export lost fields")
        do {
            _ = try export.encoded(maximumBytes: compact.count - 1)
            throw Failure(description: "An export its reader could not accept was offered")
        } catch PDFLibraryExport.WriteError.tooLarge {}

        let manager = FileManager.default
        try manager.createDirectory(at: area, withIntermediateDirectories: true)
        let file = area.appendingPathComponent("Saved.json"), link = area.appendingPathComponent("Link.json")
        try compact.write(to: file)
        try require(try await PDFLibraryExport.read(from: file) == export, "A complete export did not reopen")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        do {
            _ = try await PDFLibraryExport.read(from: link)
            throw Failure(description: "The metadata reader followed a symbolic link")
        } catch PDFLibraryExport.ReadError.unreadableFile {}
        let large = area.appendingPathComponent("Large.json")
        try Data().write(to: large)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(PDFLibraryExport.maximumByteCount) + 1)
        try handle.close()
        do {
            _ = try await PDFLibraryExport.read(from: large)
            throw Failure(description: "The reader accepted an oversized file")
        } catch PDFLibraryExport.ReadError.tooLarge {}
        try require(try Data(contentsOf: file) == compact, "Reading changed the export")
        print("PASS: metadata exports fit the import limit without losing fields and picked files are read within it")
    }

    @MainActor private static func damagedExportSaysWhere() throws {
        let export = PDFLibraryExport(exportedAt: day, collections: [.init(name: "Reading", archived: false)], pdfs: [
            .init(sha256: digestA, relativePath: "First.pdf", title: nil, notes: "", tags: [], collections: []),
            .init(sha256: digestB, relativePath: "Work/Second.pdf", title: "Second", notes: "Kept", tags: ["a"],
                  collections: ["Reading"])
        ])
        /// `text`, when given, replaces part of what was written: damage a JSON object cannot hold.
        func damaged(_ edit: (inout [String: Any]) -> Void,
                     replacing text: (old: String, new: String)? = nil) throws -> PDFLibraryExport.ReadError? {
            guard var object = try JSONSerialization.jsonObject(with: export.encoded()) as? [String: Any] else {
                throw Failure(description: "An export did not encode as a JSON object")
            }
            edit(&object)
            var data = try JSONSerialization.data(withJSONObject: object)
            if let text {
                let written = String(decoding: data, as: UTF8.self)
                try require(written.contains(text.old), "The export has no \(text.old) to damage")
                data = Data(written.replacingOccurrences(of: text.old, with: text.new).utf8)
            }
            do {
                _ = try PDFLibraryExport.decode(data)
                return nil
            } catch let error as PDFLibraryExport.ReadError {
                return error
            }
        }
        func editPDF(_ index: Int, _ change: @escaping (inout [String: Any]) -> Void) -> (inout [String: Any]) -> Void {
            { object in
                var pdfs = object["pdfs"] as? [[String: Any]] ?? []
                change(&pdfs[index])
                object["pdfs"] = pdfs
            }
        }

        for path in ["", "/Outside.pdf", "../Elsewhere.pdf", "Work/Note.txt"] {
            let problem = try damaged(editPDF(1) { $0["relativePath"] = path })
            try require(problem == .damaged(entry: "PDF 2 in the file", field: "path"),
                        "A valid hash concealed an invalid path")
        }
        for hash in ["", "short", String(repeating: "z", count: 64)] {
            let problem = try damaged(editPDF(1) { $0["sha256"] = hash })
            try require(problem == .damaged(entry: "the PDF at “Work/Second.pdf”", field: "content hash"),
                        "A matching path concealed an invalid content hash")
        }
        try require(try PDFLibraryExport.decode(export.encoded()) == export,
                    "A valid export was rejected after reading a damaged one")

        let badTags = try damaged(editPDF(1) { $0["tags"] = 5 })
        try require(badTags == .damaged(entry: "the PDF at “Work/Second.pdf”", field: "tags"),
                    "A wrong-typed field was reported as \(String(describing: badTags))")
        let text = badTags?.errorDescription ?? ""
        try require(text.contains("Work/Second.pdf") && text.contains("tags") && !text.contains("not a Sheaf export"),
                    "A damaged export's message did not name the PDF and the field: \(text)")
        let missingNotes = try damaged(editPDF(0) { $0["notes"] = nil })
        try require(missingNotes == .damaged(entry: "the PDF at “First.pdf”", field: "notes"),
                    "A missing field was reported as \(String(describing: missingNotes))")
        let badCollection = try damaged { object in
            object["collections"] = [["name": "Reading", "archived": "yes"]]
        }
        try require(badCollection == .damaged(entry: "the collection “Reading”", field: "archived state"),
                    "A damaged collection was reported as \(String(describing: badCollection))")
        let noPath = try damaged(editPDF(1) { $0["relativePath"] = 7 })
        try require(noPath == .damaged(entry: "PDF 2 in the file", field: "path"),
                    "A PDF with an unreadable path was reported as \(String(describing: noPath))")
        let older = try damaged { $0["version"] = 0 }
        try require(older == .notAnExport, "A version below 1 was reported as \(String(describing: older))")
        let future = PDFLibraryExport.currentVersion + 1
        let incompatible = try damaged { object in
            object["version"] = future
            object["pdfs"] = "different representation"
        }
        let foreign = try damaged { object in
            object["format"] = "Another format"
            object["exportedAt"] = false
        }
        try require(incompatible == .newerVersion(future) && foreign == .notAnExport,
                    "An incompatible body took precedence over its format or version")
        let badDate = try damaged { $0["exportedAt"] = "yesterday" }
        try require(badDate == .damaged(entry: "the file", field: "export date"),
                    "An export date that is not a date was reported as \(String(describing: badDate))")

        // Text with an invalid escape is reported with no key, as a bad date is. With a good date
        // in the file the message must not blame the date, or any other field it cannot name.
        let unnamed = "This Sheaf export is damaged: part of the file cannot be read. Nothing was imported."
        let badText: [(what: String, old: String, new: String)] = [
            ("an invalid escape in a PDF's notes", "\"Kept\"", "\"C:\\q\""),
            ("half a surrogate pair in a PDF's notes", "\"Kept\"", "\"\\ud800\""),
            ("the second half of a surrogate pair in a PDF's path", "\"First.pdf\"", "\"\\udc00.pdf\""),
            ("an invalid escape in a PDF's tag", "[\"a\"]", "[\"\\q\"]"),
            ("an invalid escape in a collection's name", "\"name\":\"Reading\"", "\"name\":\"\\q\""),
            ("a control character in a PDF's notes", "\"Kept\"", "\"Ke\u{1}pt\"")
        ]
        for (what, old, new) in badText {
            let said = try damaged({ _ in }, replacing: (old, new))?.errorDescription ?? "no error"
            try require(!said.contains("export date"),
                        "An export with a good date and \(what) was said to have a damaged export date: \(said)")
            try require(said == unnamed, "An export with \(what) was described as: \(said)")
        }
        // The date is still named when it is damaged too, or is itself the text that cannot be read.
        let badDateAndText = try damaged({ $0["exportedAt"] = "yesterday" }, replacing: ("\"Kept\"", "\"C:\\q\""))
        try require(badDateAndText == .damaged(entry: "the file", field: "export date"),
                    "A bad export date beside an invalid escape was reported as \(String(describing: badDateAndText))")
        let badTextInDate = try damaged({ $0["exportedAt"] = "then" }, replacing: ("\"then\"", "\"\\q\""))
        try require(badTextInDate == .damaged(entry: "the file", field: "export date"),
                    "An export date with an invalid escape was reported as \(String(describing: badTextInDate))")

        // The whole sentence, for each of the twelve fields and each way an entry is named.
        let sentences: [(field: String, error: PDFLibraryExport.ReadError?, names: String)] = try [
            ("sha256", damaged(editPDF(0) { $0["sha256"] = nil }), "the content hash of the PDF at “First.pdf”"),
            ("relativePath", noPath, "the path of PDF 2 in the file"),
            ("title", damaged(editPDF(1) { $0["title"] = 3 }), "the title of the PDF at “Work/Second.pdf”"),
            ("notes", missingNotes, "the notes of the PDF at “First.pdf”"),
            ("tags", badTags, "the tags of the PDF at “Work/Second.pdf”"),
            ("collections", damaged(editPDF(1) { $0["collections"] = [3] }), "the collections of the PDF at “Work/Second.pdf”"),
            ("collections", damaged { $0["collections"] = nil }, "the collections of the file"),
            ("name", damaged { $0["collections"] = [["archived": false]] }, "the name of collection 1 in the file"),
            ("archived", badCollection, "the archived state of the collection “Reading”"),
            ("exportedAt", badDate, "the export date of the file"),
            ("exportedAt", damaged { $0["exportedAt"] = nil }, "the export date of the file"),
            ("exportedAt", damaged { $0["exportedAt"] = 5 }, "the export date of the file"),
            ("pdfs", damaged { $0["pdfs"] = nil }, "the list of PDFs of the file"),
            // The format and version are read before the rest, so decoding never reports them as damaged.
            ("format", .damaged(entry: "the file", field: "format"), "the format of the file"),
            ("version", .damaged(entry: "the file", field: "version"), "the version of the file")
        ]
        for (field, error, names) in sentences {
            try require(error?.errorDescription ==
                        "This Sheaf export is damaged: \(names) cannot be read. Nothing was imported.",
                        "A damaged \(field) was described as: \(error?.errorDescription ?? "no error")")
        }

        // The Settings message says what was filled, what was kept, and when importing again will fill the rest.
        let result = PDFLibraryExport.ImportResult(matched: 3, filled: 1, kept: 2, unmatched: 1)
        let later = result.message(total: 4, fillLater: .scanning)
        let final = result.message(total: 4, fillLater: nil)
        try require(later.contains("3 of 4 PDFs") && later.contains("1 PDF got") && later.contains("2 kept") &&
                    later.contains("1 has no PDF here yet") && later.contains("Import the file again"),
                    "An import message left out a count or the advice to import again: \(later)")
        try require(!final.contains("again") && final.contains("1 has no PDF here."),
                    "An import message suggested importing again with nothing left to wait for: \(final)")
        print("PASS: a damaged export says where it is damaged, an older version is refused, and the import message counts filled, kept, and unmatched PDFs")
    }

    /// A copy or transfer that stops partway leaves a file that is not valid JSON, so no
    /// field of it can be read. A file that still holds the format name is the user's
    /// export and is called damaged; a file that does not is still called not an export.
    private static func cutOffExportIsCalledDamaged() throws {
        let export = PDFLibraryExport(exportedAt: day, collections: [
            .init(name: "Reading", archived: false), .init(name: "Work", archived: true)
        ], pdfs: (1...6).map { number in
            .init(sha256: String(repeating: String(number), count: 64), relativePath: "Papers/Paper \(number).pdf",
                  title: number.isMultiple(of: 2) ? "Paper \(number)" : nil, notes: "Notes on paper \(number)",
                  tags: ["tag\(number)"], collections: [number.isMultiple(of: 3) ? "Work" : "Reading"])
        })
        let whole = try export.encoded()
        try require(try PDFLibraryExport.decode(whole) == export, "An export of six PDFs did not read back as written")
        let formatName = Data(PDFLibraryExport.formatName.utf8)
        guard let name = whole.range(of: formatName), let listOfPDFs = whole.range(of: Data("\"pdfs\"".utf8)),
              let lastBrace = whole.lastIndex(of: UInt8(ascii: "}")) else {
            throw Failure(description: "An export was written without its format name, its list of PDFs, or its last brace")
        }
        /// What `decode` says about a file it refuses; nil when it reads the file as an export.
        func refusal(_ data: Data) throws -> PDFLibraryExport.ReadError? {
            do {
                _ = try PDFLibraryExport.decode(data)
                return nil
            } catch let error as PDFLibraryExport.ReadError {
                return error
            }
        }
        let damagedText = "This Sheaf export is damaged: part of the file cannot be read. Nothing was imported."

        // A transfer that stopped inside the list of PDFs, and one that lost only the last byte.
        let cutAt60 = Data(whole.prefix(whole.count * 6 / 10))
        try require(name.upperBound < listOfPDFs.lowerBound && cutAt60.count > listOfPDFs.upperBound &&
                    cutAt60.range(of: formatName) != nil && cutAt60.count < lastBrace,
                    "An export cut at 60 % of its bytes does not end inside its list of PDFs, after its format name")
        let cut = try refusal(cutAt60)
        try require(cut == .damagedSomewhere,
                    "An export cut at 60 % of its bytes was reported as \(String(describing: cut))")
        try require(cut?.errorDescription == damagedText,
                    "An export cut at 60 % of its bytes was described as: \(cut?.errorDescription ?? "no error")")
        let noLastBrace = try refusal(Data(whole.prefix(upTo: lastBrace)))
        try require(noLastBrace == .damagedSomewhere,
                    "An export without its last brace was reported as \(String(describing: noLastBrace))")

        // Wherever the copy stopped, a cut-off export is never read as a whole one, and from the end
        // of its format name on it is called damaged. The keys are written in order, so only the
        // collections and the export date come before the name: a file that stops there holds
        // nothing that says it is Sheaf's, and keeps the message any other file gets.
        var calledDamaged = 0, calledNotAnExport = 0
        for length in 0...lastBrace {
            let holdsName = length >= name.upperBound
            let said = try refusal(Data(whole.prefix(length)))
            try require(said == (holdsName ? .damagedSomewhere : .notAnExport),
                        "An export cut after \(length) of its \(whole.count) bytes, \(holdsName ? "with" : "without") its format name, was reported as \(String(describing: said))")
            if holdsName { calledDamaged += 1 } else { calledNotAnExport += 1 }
        }
        try require(calledNotAnExport > 0 && calledDamaged > calledNotAnExport,
                    "The cuts tried did not cover the export on both sides of its format name")

        // Files that never held the format name are not Sheaf's, whole or cut off.
        let empty = try refusal(Data())
        try require(empty == .notAnExport, "An empty file was reported as \(String(describing: empty))")
        let otherObject = try refusal(Data(#"{"version":1,"exportedAt":"2027-01-15T08:00:00Z","collections":[],"pdfs":[]}"#.utf8))
        try require(otherObject == .notAnExport,
                    "A JSON object without the format name was reported as \(String(describing: otherObject))")
        var other = export; other.format = "Something else"
        let otherWhole = try other.encoded()
        let otherFormat = try refusal(otherWhole), otherCut = try refusal(Data(otherWhole.prefix(otherWhole.count * 6 / 10)))
        try require(otherFormat == .notAnExport && otherCut == .notAnExport,
                    "A file in another format was reported as \(String(describing: otherFormat)) whole and \(String(describing: otherCut)) cut off")
        let notJSON = try refusal(Data("%PDF-1.7\n1 0 obj\n".utf8))
        try require(notJSON == .notAnExport, "A file that is not JSON was reported as \(String(describing: notJSON))")
        print("PASS: a cut-off export is called damaged (six PDFs cut at 60 % of its bytes, without its last brace, and at each of \(calledDamaged) lengths from the end of its format name on; an empty file, the \(calledNotAnExport) lengths before the format name, a JSON object without the format name, another format whole or cut off, and a file that is not JSON stay “not a Sheaf export”)")
    }

    /// Every sentence the import message has for 0, 1, and 2 of each count, written
    /// out here as the user reads it, in every combination the counts allow.
    /// An export is named for its day in the device's time zone, and Settings' totals count
    /// hidden PDFs apart and leave out the size of files that are gone.
    private static func exportNameAndLibraryTotals() throws {
        let instant = Date(timeIntervalSince1970: 1_796_428_800) // 2026-12-05 00:00 UTC
        guard let utc = TimeZone(identifier: "UTC"), let pacific = TimeZone(identifier: "America/Los_Angeles") else {
            throw Failure(description: "No time zones")
        }
        let name = PDFLibraryExport.defaultFilename(on: instant, timeZone: utc)
        try require(name == PDFLibraryExport.formatName + " 2026-12-05"
                    && PDFLibraryExport.defaultFilename(on: instant, timeZone: pacific).hasSuffix(" 2026-12-04"),
                    "The export's name is \(name)")
        let totals = PDFLibraryTotals([(isHidden: false, isMissing: false, byteCount: Int64(100)),
                                       (isHidden: true, isMissing: false, byteCount: 200),
                                       (isHidden: false, isMissing: true, byteCount: 300)])
        try require(totals.shown == 2 && totals.hidden == 1 && totals.bytes == 300, "The library's totals are \(totals)")
        let boundary = PDFLibraryTotals([(isHidden: false, isMissing: false, byteCount: Int64.max - 1),
                                         (true, false, 1), (true, true, .max), (false, false, .min)])
        try require(boundary.bytes == .max && boundary.shown == 2 && boundary.hidden == 2,
                    "An exact library total or a filtered size was lost at the limit")
        let damaged = PDFLibraryTotals([(isHidden: true, isMissing: false, byteCount: Int64.max),
                                        (false, false, 1), (true, false, 42), (false, true, 10)])
        try require(damaged.bytes == 0 && damaged.shown == 2 && damaged.hidden == 2,
                    "A damaged total left a partial size or stopped counting PDFs")
        print("PASS: an export is named for its day, and the library's totals count hidden PDFs apart and no missing file's size")
    }

    private static func importMessageReadsRightAtEveryCount() throws {
        typealias Result = PDFLibraryExport.ImportResult
        // By matched, then by unmatched: the file lists that many PDFs together.
        let opening = [
            ["Imported. 0 of 0 PDFs in the file match a PDF here.", "Imported. 0 of 1 PDF in the file match a PDF here.",
             "Imported. 0 of 2 PDFs in the file match a PDF here."],
            ["Imported. 1 of 1 PDF in the file matches a PDF here.", "Imported. 1 of 2 PDFs in the file matches a PDF here.",
             "Imported. 1 of 3 PDFs in the file matches a PDF here."],
            ["Imported. 2 of 2 PDFs in the file match a PDF here.", "Imported. 2 of 3 PDFs in the file match a PDF here.",
             "Imported. 2 of 4 PDFs in the file match a PDF here."]
        ]
        let created = [nil, "1 collection from the file was added.", "2 collections from the file were added."]
        let filled = [nil, "1 PDF got titles, notes, tags, or collections from the file.",
                      "2 PDFs got titles, notes, tags, or collections from the file."]
        let kept = ["Nothing this device already had was replaced.", "1 kept the title or notes this device already had.",
                    "2 kept the title or notes this device already had."]
        let noPDFHere: [(later: Result.FillLater?, says: [String?])] = [
            (nil, [nil, "1 has no PDF here.", "2 have no PDF here."]),
            (.scanning, [nil, "1 has no PDF here yet. Import the file again when the folder scan finishes to fill it in.",
                         "2 have no PDF here yet. Import the file again when the folder scan finishes to fill them in."]),
            (.downloading,
             [nil, "1 has no PDF here yet. Import the file again once the PDFs in iCloud are downloaded to fill it in.",
              "2 have no PDF here yet. Import the file again once the PDFs in iCloud are downloaded to fill them in."]),
            (.noFolder, [nil, "1 has no PDF here yet. Import the file again after you choose a folder to fill it in.",
                         "2 have no PDF here yet. Import the file again after you choose a folder to fill them in."])
        ]
        var read = 0
        for matched in 0...2 {
            for filledCount in 0...matched {
                for keptCount in 0...matched {
                    for unmatched in 0...2 {
                        for createdCount in 0...2 {
                            for (later, says) in noPDFHere {
                                // With no PDF filled, the message says so only when a PDF matched, and
                                // says "Nothing new" only when no collection was added either.
                                let nothingFilled = matched == 0 ? nil
                                    : createdCount == 0 ? "Nothing new was added." : "No PDF got anything new."
                                let sentences: [String?] = [opening[matched][unmatched], created[createdCount],
                                                            filledCount == 0 ? nothingFilled : filled[filledCount],
                                                            kept[keptCount], says[unmatched]]
                                let expected = sentences.compactMap { $0 }.joined(separator: " ")
                                let said = Result(matched: matched, filled: filledCount, kept: keptCount, unmatched: unmatched,
                                                  collectionsCreated: createdCount)
                                    .message(total: matched + unmatched, fillLater: later)
                                try require(said == expected, "An import message read “\(said)” instead of “\(expected)”")
                                read += 1
                            }
                        }
                    }
                }
            }
        }
        try require(read == 504, "The import messages for 0, 1, and 2 of each count were not all read: \(read)")

        // One PDF left to fill is "it", whatever it is waiting for.
        let one = Result(matched: 3, filled: 1, kept: 2, unmatched: 1)
        let start = "Imported. 3 of 4 PDFs in the file match a PDF here. 1 PDF got titles, notes, tags, or collections " +
            "from the file. 2 kept the title or notes this device already had. 1 has no PDF here yet. Import the file again "
        try require(one.message(total: 4, fillLater: .scanning) == start + "when the folder scan finishes to fill it in." &&
                    one.message(total: 4, fillLater: .downloading) ==
                        start + "once the PDFs in iCloud are downloaded to fill it in." &&
                    one.message(total: 4, fillLater: .noFolder) == start + "after you choose a folder to fill it in.",
                    "An import message with one PDF left to fill read: \(one.message(total: 4, fillLater: .scanning))")
        print("PASS: the import message reads right for 0, 1, and 2 of each count, says “it” for one PDF left to fill, and says when collections were added")
    }

    @MainActor private static func hidingLeavesEverythingElseAlone(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        _ = store.reconcile(observed: [try file("A.pdf", digestA), try file("B.pdf", digestB)], scanIsComplete: true)
        guard let a = store.documents.first(where: { $0.relativePath == "A.pdf" }),
              let shelf = store.addCollection("Shelf") else { throw Failure(description: "Hide fixtures missing") }
        try require(store.update(a, title: "Kept", context: "Kept note", tags: ["kept"], collectionIDs: [shelf.id]), "Edit failed")
        try require(store.hide(a) && a.isHidden, "Hide failed")
        try require(store.visibleDocuments.map(\.relativePath) == ["B.pdf"] && store.hiddenDocuments.map(\.id) == [a.id] &&
                    store.documents.count == 2 && store.documents(in: shelf).isEmpty,
                    "A hidden PDF still appeared in the library, or its record was removed")
        // Scans keep following a hidden PDF, and never unhide it.
        _ = store.reconcile(observed: [try file("Moved/A.pdf", digestA), try file("B.pdf", digestB)], scanIsComplete: true)
        try require(a.isHidden && a.relativePath == "Moved/A.pdf" && a.title == "Kept" && store.documents.count == 2,
                    "A scan unhid a PDF or lost track of it")
        try require(store.unhide(a) && !a.isHidden && a.context == "Kept note" && a.tags == ["kept"] &&
                    store.documents(in: shelf).map(\.id) == [a.id], "Unhide lost personal fields or membership")
        print("PASS: hiding a PDF only hides it; scans still follow it and its fields return when shown again")
    }

    @MainActor private static func collectionPromptsFollowTheirOriginalSelection(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        store.reconcile(observed: [try file("A.pdf", digestA)], scanIsComplete: true)
        guard let paper = store.documents.first, let collection = store.addCollection("Spring"),
              let target = store.collectionTarget(for: collection) else {
            throw Failure(description: "No collection prompt fixture")
        }
        try require(store.setCollectionMembership(true, of: paper, in: collection) &&
                    store.addCollection("Other") != nil && store.activeCollection(matching: target) === collection,
                    "An unrelated library edit invalidated an open prompt")
        try require(store.renameCollection(collection, to: "SPRING") && target.name == "Spring" &&
                    store.activeCollection(matching: target) == nil && paper.collectionIDs == [target.id],
                    "A rename still allowed the old collection prompt to act")
        guard let renamed = store.collectionTarget(for: collection) else {
            throw Failure(description: "A fresh rename prompt could not resolve the live collection")
        }
        try require(store.setArchived(true, for: collection) && store.activeCollection(matching: renamed) == nil &&
                    store.collectionTarget(for: collection) == nil && paper.collectionIDs == [target.id],
                    "An archived collection stayed available for a sidebar action")
        try require(store.setArchived(false, for: collection), "Could not restore the collection")
        guard let current = store.activeCollection(matching: renamed), store.deleteCollection(current),
              let replacement = store.addCollection(renamed.name) else {
            throw Failure(description: "Could not replace the restored collection")
        }
        try require(store.collectionTarget(for: collection) == nil && store.activeCollection(matching: renamed) == nil &&
                    store.setCollectionMembership(true, of: paper, in: replacement) && replacement.id != renamed.id &&
                    paper.collectionIDs == [replacement.id], "A retired collection prompt targeted a same-name replacement")
        print("PASS: collection prompts require the same active ID and name after edits, archiving and deletion")
    }

    @MainActor private static func collectionsAreNamedArchivedAndDeleted(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        _ = store.reconcile(observed: [try file("A.pdf", digestA), try file("B.pdf", digestB)], scanIsComplete: true)
        guard let a = store.documents.first(where: { $0.relativePath == "A.pdf" }),
              let b = store.documents.first(where: { $0.relativePath == "B.pdf" }),
              let receipts = store.addCollection("  Receipts "), let manuals = store.addCollection("manuals") else {
            throw Failure(description: "Collection fixtures missing")
        }
        try require(receipts.name == "Receipts" && store.collections.map(\.name) == ["manuals", "Receipts"],
                    "Collections were not trimmed and listed by name")
        try require(store.addCollection("receipts") == nil && store.errorMessage == "A collection with that name already exists." &&
                    store.addCollection("   ") == nil && store.collections.count == 2, "A duplicate or empty collection name was accepted")
        try require(!store.renameCollection(manuals, to: "RECEIPTS") && manuals.name == "manuals" &&
                    store.renameCollection(manuals, to: "Manuals") && manuals.name == "Manuals",
                    "Renaming allowed a duplicate or refused a change of capitals")
        try require(store.update(a, title: a.title, context: "", tags: [], collectionIDs: [receipts.id, manuals.id]) &&
                    store.update(b, title: b.title, context: "", tags: [], collectionIDs: [receipts.id]), "Membership edit failed")
        try require(Set(store.documents(in: receipts).map(\.id)) == [a.id, b.id], "Membership was not saved")

        try require(store.setArchived(true, for: receipts) && store.activeCollections.map(\.id) == [manuals.id] &&
                    store.archivedCollections.map(\.id) == [receipts.id] && a.collectionIDs.contains(receipts.id),
                    "Archiving changed membership or left the collection listed")
        try require(store.setArchived(false, for: receipts) && store.activeCollections.count == 2, "Restoring an archived collection failed")

        try require(store.deleteCollection(receipts) && store.collections.map(\.id) == [manuals.id] &&
                    a.collectionIDs == [manuals.id] && b.collectionIDs.isEmpty && store.documents.count == 2,
                    "Deleting a collection left membership behind or removed a PDF")
        print("PASS: collections reject duplicate names, archive without losing members, and delete without touching PDFs")
    }

    /// The view asks this before creating or renaming, so the alert can keep what
    /// was typed. Asking must never add, rename, save, or set the store's error.
    @MainActor private static func collectionNameProblemsChangeNothing(_ directory: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: directory)
        guard let receipts = store.addCollection("Receipts"), let manuals = store.addCollection("Manuals"),
              let old = store.addCollection("Old taxes"), store.setArchived(true, for: old) else {
            throw Failure(description: "Collection name fixtures missing")
        }
        let revision = store.revision
        let names = store.collections.map(\.name)
        let blank = store.collectionNameProblem("  \n ")
        let otherCase = store.collectionNameProblem(" receipts ")
        let archived = store.collectionNameProblem("OLD TAXES")
        let renamingToOther = store.collectionNameProblem("manuals", excluding: receipts.id)
        try require(blank == "Give the collection a name.", "A blank name was not reported: \(blank ?? "nil")")
        try require(otherCase?.contains("\u{201C}Receipts\u{201D} already exists") == true,
                    "A name taken in another case was not reported: \(otherCase ?? "nil")")
        try require(archived?.contains("archived") == true && archived?.contains("\u{201C}Old taxes\u{201D}") == true &&
                    archived?.contains("Settings") == true,
                    "A name taken by an archived collection did not say so and where to restore it: \(archived ?? "nil")")
        try require(renamingToOther?.contains("\u{201C}Manuals\u{201D} already exists") == true,
                    "Renaming to another collection's name was not reported")
        try require(store.collectionNameProblem("RECEIPTS", excluding: receipts.id) == nil &&
                    store.collectionNameProblem(" Receipts ", excluding: receipts.id) == nil &&
                    store.collectionNameProblem("Old taxes", excluding: old.id) == nil &&
                    store.collectionNameProblem("Reading") == nil && store.collectionNameProblem("Receipts 2") == nil,
                    "A collection's own name, or a free name, was reported as a problem")
        try require(store.errorMessage == nil && store.revision == revision && store.collections.map(\.name) == names &&
                    receipts.name == "Receipts" && manuals.name == "Manuals" && old.isArchived,
                    "Asking about a collection name changed the store")
        print("PASS: a collection name problem is reported without changing anything: blank, taken in another case, taken by an archived collection, and not the collection's own name")
    }

    /// A saved change to one PDF's own fields adds and removes nothing and moves
    /// nothing in the list, so it must not fetch and sort every PDF again. A
    /// reload, when one is needed, must read each record's two sort fields once
    /// and not in every comparison. This counts that work with the store's own
    /// counters. It times nothing, so a busy machine cannot fail it or pass it.
    ///
    /// The count is of reads made before the sort, and no counter can see a field
    /// read from a record, so the count alone would pass a sort that reads records
    /// again as it compares them. The sort is therefore one that cannot:
    /// `PDFLibraryStore.listOrder(of:)` is handed the dates and paths that were
    /// read and no record, so the counted reads are the only ones it can use. This
    /// calls it with the scans' dates and paths, with no store and no record, and
    /// requires the order each reload left the list in. A reload that reads no
    /// key fails the count. One that read every key and then ordered the records
    /// with some other sort of its own would not be noticed here.
    @MainActor private static func savedChangeToOnePDFDoesNotReloadTheLibrary(_ directory: URL) throws {
        func digest(_ number: Int) -> String { String(format: "%064x", number) }
        // 2,000 PDFs from one scan share one date, so their paths alone order them.
        // Eight from a later scan are saved after them and must be listed before them.
        let later = day.addingTimeInterval(86_400), latest = day.addingTimeInterval(172_800)
        var scanned: [(path: String, added: Date, digest: String)] = (0..<2_000).map {
            ("Box \($0 % 7)/Paper \($0).pdf", day, digest($0 + 1))
        }
        var expected: [String] = []
        /// The order the list must have, worked out from what the scans were given.
        func orderExpected() {
            expected = scanned.sorted { $0.added != $1.added ? $0.added > $1.added : $0.path < $1.path }.map(\.path)
        }
        func observed() throws -> [PDFFileObservation] { try scanned.map { try file($0.path, $0.digest) } }
        /// The store's ordering needs only dates and paths: given the scans' own,
        /// in the order they were scanned, it must give the order the list has.
        func requireOrderFromKeysAlone(_ what: String) throws {
            let keys = scanned.map { (addedAt: $0.added, relativePath: $0.path) }
            let order = PDFLibraryStore.listOrder(of: keys)
            try require(order.count == keys.count && order.map { keys[$0].relativePath } == expected,
                        "\(what): the store's ordering, given \(keys.count) dates and paths and no record, " +
                        "did not put them newest first and then by path")
        }
        let keyword = KeywordEvidence(term: "Tidal Range", label: "Tidal range", score: 9, pageNumber: 1,
                                      snippet: "the tidal range at the harbour", source: "text")

        let paperID: UUID, newestID: UUID, shelfID: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: directory)
            var changes = 0
            store.onChange = { changes += 1 }
            let firstScan = try observed()
            try require(store.reconcile(observed: firstScan, scanIsComplete: true, at: day)?.added.count == 2_000,
                        "The first scan did not add 2,000 PDFs")
            scanned += (0..<8).map { ("New \($0).pdf", later, digest(10_000 + $0)) }
            orderExpected()
            let secondScan = try observed()
            try require(store.reconcile(observed: secondScan, scanIsComplete: true, at: later)?.added.count == 8,
                        "The second scan did not add eight newer PDFs")
            guard let shelf = store.addCollection("Shelf") else { throw Failure(description: "Reload fixtures missing") }
            try require(store.documents.count == 2_008 && store.documents.map(\.relativePath) == expected,
                        "2,008 scanned PDFs were not listed newest first and then by path")
            let paper = store.documents[1_000], newest = store.documents[0]
            paperID = paper.id; newestID = newest.id; shelfID = shelf.id

            /// Runs one change and reports what the store did for it.
            func work(_ change: () -> Bool) -> (saved: Bool, revisions: Int, changes: Int, reloads: Int, keyReads: Int) {
                let revision = store.revision, calls = changes
                let reloads = store.reloadCount, keyReads = store.sortKeyReadCount
                let saved = change()
                return (saved, store.revision - revision, changes - calls,
                        store.reloadCount - reloads, store.sortKeyReadCount - keyReads)
            }
            func requireNoReload(_ what: String, _ change: () -> Bool) throws {
                let listed = store.documents.map { ObjectIdentifier($0) }
                let done = work(change)
                try require(done.saved, "\(what) was not saved")
                try require(done.reloads == 0 && done.keyReads == 0,
                            "\(what) reloaded the library \(done.reloads) time(s), reading sort fields " +
                            "\(done.keyReads) times for \(store.documents.count) PDFs")
                try require(done.revisions == 1 && done.changes == 1,
                            "\(what) advanced the revision by \(done.revisions) and reported \(done.changes) changes, not one of each")
                try require(store.documents.map { ObjectIdentifier($0) } == listed &&
                            store.documents.map(\.relativePath) == expected,
                            "\(what) left the list with other records, or not newest first and then by path")
            }
            func requireOneReload(_ what: String, _ change: () -> Bool) throws {
                let done = work(change)
                try require(done.saved, "\(what) was not saved")
                try require(done.reloads == 1, "\(what) reloaded the library \(done.reloads) times, not once")
                try require(done.keyReads == store.documents.count,
                            "\(what) read sort fields \(done.keyReads) times for \(store.documents.count) PDFs, not once for each")
                try require(done.revisions == 1 && done.changes == 1,
                            "\(what) advanced the revision by \(done.revisions) and reported \(done.changes) changes, not one of each")
                try require(store.documents.map(\.relativePath) == expected,
                            "\(what) did not leave the list newest first and then by path")
                try requireOrderFromKeysAlone(what)
            }

            // The seven changes to one PDF's own fields. Each is saved and seen at once.
            try requireNoReload("Hiding one PDF") { store.hide(paper, at: day) }
            try require(paper.hiddenAt == day && store.visibleDocuments.count == 2_007 &&
                        store.hiddenDocuments.map(\.id) == [paperID], "A PDF hidden without a reload was still listed as shown")
            try requireNoReload("Showing one PDF again") { store.unhide(paper) }
            try require(!paper.isHidden && store.visibleDocuments.count == 2_008 && store.hiddenDocuments.isEmpty,
                        "A PDF shown again without a reload was still listed as hidden")
            try requireNoReload("Saving one PDF's title, notes and tags") {
                store.update(paper, title: "Tide tables", context: "Read by Friday", tags: ["tides"], collectionIDs: [])
            }
            try require(paper.title == "Tide tables" && paper.titleIsCustom && paper.context == "Read by Friday" &&
                        paper.tags == ["tides"] && store.document(paperID) === paper,
                        "An edit saved without a reload did not keep what was written")
            try requireNoReload("Adding one PDF to a collection") { store.setCollectionMembership(true, of: paper, in: shelf) }
            try require(store.documents(in: shelf).map(\.id) == [paperID],
                        "A PDF added to a collection without a reload was not listed in it")
            try requireNoReload("Accepting a suggested keyword") { store.acceptKeyword(keyword, for: paper) }
            try require(paper.tags == ["tides", "Tidal range"], "An accepted keyword did not join the PDF's tags")
            try requireNoReload("Dismissing a suggested keyword") { store.dismissKeyword(keyword, for: paper) }
            try require(paper.dismissedAutomaticTerms == ["tidal range"], "A dismissed keyword was not remembered")
            try requireNoReload("Restoring dismissed keywords") { store.restoreDismissedKeywords(for: paper) }
            try require(paper.dismissedAutomaticTerms.isEmpty, "Dismissed keywords were not restored")

            // A reload by itself, as at launch: one read of the sort fields for each PDF.
            let reload = work { (try? store.refresh()) != nil }
            try require(reload.saved && reload.reloads == 1 && reload.revisions == 1 && reload.changes == 0,
                        "A reload did not run once and advance the revision once")
            try require(reload.keyReads == store.documents.count,
                        "A reload read sort fields \(reload.keyReads) times for \(store.documents.count) PDFs, not once for each")
            try require(store.documents.map(\.relativePath) == expected && store.document(paperID) === paper,
                        "A reload did not leave the same records newest first and then by path")
            try requireOrderFromKeysAlone("A reload")

            // Changes that can add a record, move one in the list, or change the
            // collections still reload, once each.
            guard let moving = scanned.firstIndex(where: { $0.path == paper.relativePath }) else {
                throw Failure(description: "The edited PDF was not one of the scanned PDFs")
            }
            scanned[moving].path = "Atlas/Tide tables.pdf"
            orderExpected()
            let movedScan = try observed()
            try requireOneReload("A scan that found a PDF moved") {
                store.reconcile(observed: movedScan, scanIsComplete: true, at: latest)?.moved.map(\.id) == [paperID]
            }
            try require(store.document(paperID) === paper && paper.relativePath == "Atlas/Tide tables.pdf" &&
                        paper.title == "Tide tables" && store.documents.firstIndex { $0 === paper } == 8,
                        "A moved PDF did not keep its record and take its new place in the list")
            scanned.append(("Added last.pdf", latest, digest(20_000)))
            orderExpected()
            let addedScan = try observed()
            try requireOneReload("A scan that found a new PDF") {
                store.reconcile(observed: addedScan, scanIsComplete: true, at: latest)?.added.count == 1
            }
            try require(store.documents.count == 2_009 && store.documents[0].relativePath == "Added last.pdf" &&
                        store.documents[1] === newest, "A new PDF was not listed first")
            var added: PDFCollectionRecord?
            try requireOneReload("Adding a collection") { added = store.addCollection("Another"); return added != nil }
            guard let another = added else { throw Failure(description: "A collection could not be added") }
            try require(store.collections.map(\.name) == ["Another", "Shelf"], "A new collection was not listed by name")
            try requireOneReload("Renaming a collection") { store.renameCollection(another, to: "Zoology") }
            try require(store.collections.map(\.name) == ["Shelf", "Zoology"], "A renamed collection did not move in the list")
            try requireNoReload("Adding another PDF to a collection") { store.setCollectionMembership(true, of: newest, in: another) }
            try requireOneReload("Archiving a collection") { store.setArchived(true, for: another, at: day) }
            try require(store.activeCollections.map(\.id) == [shelfID] && newest.collectionIDs == [another.id],
                        "An archived collection was still listed, or lost its member")
            try requireOneReload("Deleting a collection") { store.deleteCollection(another) }
            try require(store.collections.map(\.id) == [shelfID] && newest.collectionIDs.isEmpty,
                        "A deleted collection was still listed, or left membership behind")
            let export = PDFLibraryExport(exportedAt: day, collections: [], pdfs: [
                .init(sha256: newest.sha256, relativePath: newest.relativePath, title: nil, notes: "", tags: ["imported"],
                      collections: [])
            ])
            try requireOneReload("An import that filled one PDF") { store.importMetadata(export, at: day)?.filled == 1 }
            try require(newest.tags == ["imported"], "An import did not add its tag")

            // After reloads, moves and additions a change to one PDF still saves without one.
            try requireNoReload("Hiding the PDF listed second") { store.hide(newest, at: day) }
            try requireNoReload("Dismissing a keyword of a hidden PDF") { store.dismissKeyword(keyword, for: newest) }
            try require(store.hiddenDocuments.map(\.id) == [newestID] && store.visibleDocuments.count == 2_008,
                        "A PDF hidden after a reload was still listed as shown")
        }

        // Everything saved without a reload is there after a relaunch, whose one
        // reload reads the sort fields once for each PDF and gives the same order.
        let reopened = try PDFLibraryStore(storageDirectory: directory)
        guard let paper = reopened.document(paperID), let newest = reopened.document(newestID) else {
            throw Failure(description: "A PDF changed without a reload was not found after reopening")
        }
        try require(reopened.reloadCount == 1 && reopened.sortKeyReadCount == 2_009 && reopened.documents.count == 2_009,
                    "Opening 2,009 PDFs took \(reopened.reloadCount) reloads and \(reopened.sortKeyReadCount) reads of sort fields")
        try require(reopened.documents.map(\.relativePath) == expected,
                    "A reopened library was not listed newest first and then by path")
        try requireOrderFromKeysAlone("Reopening the library")
        try require(paper.title == "Tide tables" && paper.titleIsCustom && paper.context == "Read by Friday" &&
                    paper.tags == ["tides", "Tidal range"] && paper.collectionIDs == [shelfID] && !paper.isHidden &&
                    paper.dismissedAutomaticTerms.isEmpty && paper.relativePath == "Atlas/Tide tables.pdf",
                    "A change to one PDF saved without a reload was lost across a relaunch")
        try require(newest.hiddenAt == day && newest.dismissedAutomaticTerms == ["tidal range"] &&
                    newest.tags == ["imported"] && newest.collectionIDs.isEmpty,
                    "A hidden PDF's saved changes were lost across a relaunch")
        print("PASS: a saved change to one PDF does not reload the library, and a reload sorts on keys read once")
    }

    /// The library tree shows a count on every branch, open or closed, each time
    /// it is drawn. `SheafOutline` must give every branch the PDFs, in the order,
    /// that filtering the whole library for that branch gives. The filters are
    /// written out here as the tree applied them, one for each branch. And for the
    /// whole tree it must take less than a third of the main-thread CPU time that
    /// those filters take, the least of three runs of each. Going through the
    /// library again for each branch takes as long as the filters do, so it cannot
    /// pass. The time is the thread's own, so time spent waiting on a busy machine
    /// is not in it. The outline's own count of the records it read is held to one
    /// for each PDF as well, but that is the outline's word and not the proof.
    @MainActor private static func libraryTreeReadsEachPDFOnce(_ directory: URL) throws {
        try denseCollectionMemberships()
        func digest(_ number: Int) -> String { String(format: "%064x", number) }
        let now = day.addingTimeInterval(90 * 86_400)
        let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? .distantPast
        let store = try PDFLibraryStore(storageDirectory: directory)

        // 2,000 PDFs from one scan, long before the week Recent covers. Each file
        // name is in five folders, so five PDFs share each title.
        var scanned: [(path: String, digest: String)] = (0..<2_000).map {
            ("Box \($0 % 7)/Paper \($0 % 400).pdf", digest($0 + 1))
        }
        func observed(without gone: Set<Int> = []) throws -> [PDFFileObservation] {
            try scanned.indices.filter { !gone.contains($0) }.map { try file(scanned[$0].path, scanned[$0].digest) }
        }
        let firstScan = try observed()
        try require(store.reconcile(observed: firstScan, scanIsComplete: true, at: day)?.added.count == 2_000,
                    "The first scan did not add 2,000 PDFs")
        // Twelve more from a second before that week began, twelve from the moment
        // it began, and twelve from yesterday. They are scanned 2,000 to 2,035.
        let laterScans = [("Before", cutoff.addingTimeInterval(-1)), ("Edge", cutoff), ("Late", now.addingTimeInterval(-86_400))]
        for (name, added) in laterScans {
            let first = scanned.count
            scanned += (0..<12).map { ("\(name) \($0).pdf", digest(10_000 + first + $0)) }
            let scan = try observed()
            try require(store.reconcile(observed: scan, scanIsComplete: true, at: added)?.added.count == 12,
                        "A later scan did not add twelve PDFs")
        }

        // Six collections with members, one with none, and an archived one with
        // members, which has no branch. One PDF in ten has a title of its own.
        // Everything below is decided by a PDF's place in `scanned`.
        let shelves = ["Atlas", "Bills", "Charts", "Drafts", "Essays", "Fieldwork"]
        let titles = ["Zebra crossing", "alpha", "Alpha", "Ångström", "Paper 7", "paper 7", "Tide tables 2",
                      "Tide tables 10", "Paper 31", "Émile"]
        var entries: [PDFLibraryExport.PDFEntry] = []
        for (index, file) in scanned.enumerated() {
            var names = shelves.indices.filter { index % ($0 + 5) == 1 }.map { shelves[$0] }
            if index % 11 == 4 { names.append("Old") }
            let title: String? = index % 10 == 3 ? titles[(index / 10) % titles.count] : nil
            entries.append(.init(sha256: file.digest, relativePath: file.path, title: title, notes: "", tags: [],
                                 collections: names))
        }
        var listed: [PDFLibraryExport.CollectionEntry] = shelves.map { .init(name: $0, archived: false) }
        listed += [.init(name: "Empty", archived: false), .init(name: "Old", archived: true)]
        let imported = store.importMetadata(PDFLibraryExport(exportedAt: day, collections: listed, pdfs: entries), at: day)
        try require(imported?.matched == 2_036 && imported?.collectionsCreated == 8 &&
                    store.activeCollections.count == 7 && store.archivedCollections.map(\.name) == ["Old"],
                    "The tree's collections and titles could not be set up")

        let byPath = Dictionary(store.documents.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        let records = scanned.compactMap { byPath[$0.path] }
        try require(records.count == 2_036 && store.documents.count == 2_036, "A scanned PDF has no record")
        let ids = records.map(\.id)

        // Half have been read. Some could not be read and some need review.
        let statesSaved = store.saveProcessing {
            for (index, record) in records.enumerated() {
                if index % 41 == 9 { record.processingState = .failed }
                else if index % 43 == 11 { record.processingState = .review }
                else if index % 2 == 0 { record.processingState = .ready }
            }
        }
        try require(statesSaved, "Reading results could not be saved")

        // A complete scan no longer finds 23 of them: one added just before
        // Recent's week, one added as it began, and 21 older ones.
        let gone = Set(records.indices.filter { $0 % 97 == 5 } + [2_001, 2_013])
        let lastScan = try observed(without: gone)
        try require(gone.count == 23 &&
                    store.reconcile(observed: lastScan, scanIsComplete: true, at: now)?.missing.count == 23,
                    "A complete scan did not mark 23 PDFs as no longer in the folder")

        // 46 are hidden: every 53rd, one of which is recent, and seven that the other
        // kinds of branch would list if they were shown. The first of the seven is
        // in all 24 automatic collections, the second in all six collections, the
        // third is no longer in the folder, the fourth could not be read, the fifth
        // needs review, and the last two are recent.
        let hiddenIndices = Set(records.indices.filter { $0 % 53 == 2 } + [0, 1, 5, 9, 54, 2_012, 2_024])
        for index in hiddenIndices.sorted() {
            try require(store.hide(records[index], at: now), "A PDF could not be hidden")
        }
        try require(hiddenIndices.count == 46 && store.hiddenDocuments.count == 46 && store.visibleDocuments.count == 1_990,
                    "46 of 2,036 PDFs were not hidden")

        // 24 automatic collections, grouped as Sheaf groups them, from keywords the
        // PDFs share. They still name the hidden PDFs, and two PDFs the library does not have.
        let subjects = (0..<24).map { "subject " + String(UnicodeScalar(UInt8(97 + $0))) }
        func insights(_ index: Int) -> DocumentInsights {
            let keywords = subjects.indices.filter { index % ($0 + 3) == 0 }.map {
                KeywordEvidence(term: subjects[$0], label: subjects[$0].capitalized, score: 9, pageNumber: 1 + index % 5,
                                snippet: "about " + subjects[$0], source: "text")
            }
            return DocumentInsights(originalSHA256: digest(index + 1), keywords: keywords, sampledPages: 5, totalPages: 5)
        }
        var grouped = ids.enumerated().map { InsightDocument(id: $1, insights: insights($0)) }
        grouped += [InsightDocument(id: UUID(), insights: insights(0)), InsightDocument(id: UUID(), insights: insights(0))]
        let topics = try LibraryOrganizer.organize(grouped).collections
        try require(topics.count == 24 && Set(topics.map(\.id)) == Set(subjects), "24 automatic collections were not made")
        try require(topics.allSatisfy { topic in
            topic.members[ids[0]] != nil && topic.members.keys.contains { store.document($0) == nil }
        }, "Each automatic collection was to name a hidden PDF and a PDF the library does not have")

        /// What a branch was built to hold, from the numbers above, so that the
        /// filters are held to something other than themselves.
        func built(_ scope: SheafScope) -> Set<UUID> {
            let shown = records.indices.filter { !hiddenIndices.contains($0) }
            let indices: [Int]
            switch scope {
            case .all: indices = shown
            case .recent: indices = shown.filter { $0 >= 2_012 }
            case .needsAttention: indices = shown.filter { $0 % 41 == 9 || $0 % 43 == 11 || gone.contains($0) }
            case .hidden: indices = Array(hiddenIndices)
            // Every PDF here has contents of its own.
            case .duplicates: indices = []
            case .topic(let id):
                guard let subject = subjects.firstIndex(of: id) else { return [] }
                indices = shown.filter { $0 % (subject + 3) == 0 }
            case .collection(let id):
                guard let name = store.collections.first(where: { $0.id == id })?.name,
                      let shelf = shelves.firstIndex(of: name) else { return [] }
                indices = shown.filter { $0 % (shelf + 5) == 1 }
            }
            return Set(indices.map { ids[$0] })
        }

        /// The CPU time, in nanoseconds, that this thread spends in `work`.
        func threadCPU(_ work: () -> Void) -> UInt64 {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            work()
            return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        }
        func milliseconds(_ nanoseconds: UInt64) -> String { String(format: "%.1f", Double(nanoseconds) / 1_000_000) }
        try require(Thread.isMainThread, "The tree is built on the main thread, and so must this check be")

        /// Builds the outline for each sort order and holds every branch it is
        /// given against the filter the tree applied for that branch. Where it is
        /// `timed`, the outline must also take less than a third of the main-thread
        /// CPU time of those filters.
        func requireBranchesMatchFilters(_ what: String, collections: [PDFCollectionRecord],
                                         topics: [SmartCollection], branches: Int, timed: Bool = false) throws {
            /// One branch's PDFs as the tree found them before: a filter of the whole
            /// library for each branch, then a sort of that branch when the sort is Title.
            func filtered(_ scope: SheafScope, sort: SheafSort) -> [PDFRecord] {
                let documents: [PDFRecord]
                switch scope {
                case .all: documents = store.visibleDocuments
                case .recent: documents = store.visibleDocuments.filter { $0.addedAt >= cutoff }
                case .needsAttention:
                    documents = store.visibleDocuments.filter { [.failed, .review].contains($0.processingState) || $0.isMissing }
                case .hidden: documents = store.hiddenDocuments
                case .duplicates:
                    let inFolder = store.visibleDocuments.filter { !$0.isMissing }
                    let copies = Dictionary(grouping: inFolder, by: \.sha256).filter { $0.value.count > 1 }
                    documents = inFolder.filter { copies[$0.sha256] != nil }
                case .topic(let id):
                    let members = topics.first { $0.id == id }?.members ?? [:]
                    documents = store.visibleDocuments.filter { members[$0.id] != nil }
                case .collection(let id): documents = store.visibleDocuments.filter { $0.collectionIDs.contains(id) }
                }
                guard sort == .title else { return documents }
                return documents.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
            var scopes: [SheafScope] = [.all, .recent, .needsAttention, .hidden]
            scopes += topics.map { SheafScope.topic($0.id) }
            scopes += collections.map { SheafScope.collection($0.id) }
            try require(scopes.count == branches, "\(what), the tree has \(scopes.count) branches, not \(branches)")
            for sort in SheafSort.allCases {
                let outline = SheafOutline(documents: store.documents, collections: collections, topics: topics,
                                           sort: sort, now: now)
                try require(outline.recordReads == store.documents.count,
                            "\(what), sorted by \(sort.label), the tree's \(scopes.count) branches took " +
                            "\(outline.recordReads) reads of a PDF's record for \(store.documents.count) PDFs, not one for each")
                for scope in scopes {
                    let found = outline.members(of: scope), wanted = filtered(scope, sort: sort)
                    try require(Set(wanted.map(\.id)) == built(scope) && wanted.count == built(scope).count,
                                "\(what), the filter for branch \(scope.treeID) does not give the PDFs it was built to hold")
                    guard found.map({ ObjectIdentifier($0) }) != wanted.map({ ObjectIdentifier($0) }) else { continue }
                    let shorter = min(found.count, wanted.count)
                    let place = (0..<shorter).first { found[$0] !== wanted[$0] } ?? shorter
                    throw Failure(description: "\(what), sorted by \(sort.label), branch \(scope.treeID) lists " +
                                  "\(found.count) PDFs where its filter gives \(wanted.count); they first differ at place \(place)")
                }
                guard timed else { continue }
                // What the tree does at each update, done both ways: the PDFs of every
                // branch, open or closed, for its count. Three runs of each, in turn,
                // so that neither way gets the quieter moment; the least of each counts.
                var together = UInt64.max, apart = UInt64.max
                for _ in 0..<3 {
                    var listed = 0, wanted = 0
                    together = min(together, threadCPU {
                        let outline = SheafOutline(documents: store.documents, collections: collections, topics: topics,
                                                   sort: sort, now: now)
                        for scope in scopes { listed += outline.members(of: scope).count }
                    })
                    apart = min(apart, threadCPU {
                        for scope in scopes { wanted += filtered(scope, sort: sort).count }
                    })
                    try require(listed == wanted, "\(what), sorted by \(sort.label), the tree's branches list " +
                                "\(listed) PDFs in all where their filters give \(wanted)")
                }
                try require(together * 3 < apart,
                            "\(what), sorted by \(sort.label), the tree's \(scopes.count) branches took \(milliseconds(together)) ms " +
                            "of main-thread CPU built together and \(milliseconds(apart)) ms as a filter for each branch. " +
                            "Together must take less than a third, which going through the library again for each branch does not")
            }
        }

        // The whole tree: Library, Recent, Needs attention, Hidden, 24 automatic
        // collections and seven collections. A filter for each of these 35 branches
        // goes through the library 35 times; the outline reads each PDF once. Only
        // this tree is timed: with four branches, a filter for each reads little
        // more than the outline does.
        try requireBranchesMatchFilters("With every kind of branch", collections: store.activeCollections,
                                        topics: topics, branches: 35, timed: true)
        // A library with no collections of either kind keeps its four branches.
        try requireBranchesMatchFilters("With no collections", collections: [], topics: [], branches: 4)

        // What was compared held what it was meant to: branches of every size, PDFs
        // that share a title, and an order by title that is not the order by date.
        let newest = SheafOutline(documents: store.documents, collections: store.activeCollections, topics: topics,
                                  sort: .newest, now: now)
        let byTitle = SheafOutline(documents: store.documents, collections: store.activeCollections, topics: topics,
                                   sort: .title, now: now)
        guard let empty = store.activeCollections.first(where: { $0.name == "Empty" }),
              let atlas = store.activeCollections.first(where: { $0.name == "Atlas" }) else {
            throw Failure(description: "The tree's collections are missing")
        }
        // Recent: 24 added in its week, three of them hidden. Atlas: 407 named, nine of them hidden.
        let counts = [SheafScope.all, .recent, .hidden, .collection(empty.id), .collection(atlas.id)]
            .map { newest.members(of: $0).count }
        try require(counts == [1_990, 21, 46, 0, 398] && newest.members(of: .needsAttention).count > 100 &&
                    topics.allSatisfy { newest.members(of: .topic($0.id)).count > 50 },
                    "The tree's branches do not have the numbers of PDFs they were built with: \(counts)")
        let titled = byTitle.members(of: .all).map(\.title)
        try require(zip(titled, titled.dropFirst()).contains { $0 == $1 } &&
                    byTitle.members(of: .all).map(\.id) != newest.members(of: .all).map(\.id) &&
                    Set(byTitle.members(of: .all).map(\.id)) == Set(newest.members(of: .all).map(\.id)),
                    "The order by title was to differ from the order by date and to hold PDFs that share a title")

        // No change the store makes names a collection twice on one PDF. If a record
        // ever did, a filter would still list the PDF once under that collection, and
        // so must the outline. Written straight to the record and never saved,
        // because the store has no way to do this; this library is then discarded.
        guard let twice = newest.members(of: .collection(atlas.id)).first else {
            throw Failure(description: "The first collection has no PDFs")
        }
        twice.collectionIDs += twice.collectionIDs
        try requireBranchesMatchFilters("With a collection named twice by one PDF", collections: store.activeCollections,
                                        topics: topics, branches: 35)
        print("PASS: the library tree reads each PDF once: every branch has the same PDFs in the same order as a filter per branch")
    }
}
