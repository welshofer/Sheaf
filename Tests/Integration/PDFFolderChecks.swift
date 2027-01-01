import Foundation
import CoreGraphics
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import SheafCore

/// Exercises folder scanning and the store together against small synthetic
/// files in a temporary folder. Cover checks generate their own PDF pages.
/// Never touches a real folder or library.
@MainActor
enum PDFFolderChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(description: message) }
    }

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private static func fingerprints(_ store: PDFLibraryStore) -> [PDFFolder.Fingerprint] {
        store.documents.map {
            PDFFolder.Fingerprint(relativePath: $0.relativePath, sha256: $0.sha256,
                                  byteCount: $0.byteCount, modifiedAt: $0.fileModifiedAt)
        }
    }

    static func run(root: URL) async throws {
        try await coversFollowContents(root.appendingPathComponent("VerifiedCovers"))
        try await changedImportSource(root.appendingPathComponent("ChangedSource"))
        try await directImportLimits(root.appendingPathComponent("DirectLimits"))
        try await disconnectedLibraryNeedsAFolder(root.appendingPathComponent("FolderDisconnected"))
        try await disconnectClearsOnlyPrivateEntries(root.appendingPathComponent("DisconnectCleanup"))
        try await leftoverPlaceholdersYieldToFiles(root.appendingPathComponent("FolderMarkers"))
        try await scansFindOnlyRealPDFs(root.appendingPathComponent("FolderScan"))
        try await savedFolderStateUsesRegularFiles(root.appendingPathComponent("SavedFolderState"))
        try await coldFolderChoiceRejectsSubstitution(root.appendingPathComponent("ColdChoice"))
        try await unreadableRootKeepsItsLibrary(root.appendingPathComponent("LostFolderAccess"))
        try await folderStateStaysInItsLibrary(root.appendingPathComponent("OriginalSupport"))
        try await scanRejectsChangedSubfolders(root.appendingPathComponent("MovedSubfolders"))
        try await scanDefersMissingWhenAnEarlierListingChanges(root.appendingPathComponent("ChangedListing"))
        try await readingRejectsLinkedParents(root.appendingPathComponent("LinkedParents"))
        try await readerRequiresCurrentContents(root.appendingPathComponent("ReadyForReading"))
        try await colonInSuggestedNameBecomesPeriod(root.appendingPathComponent("FolderColon"))
        try await unicodeCopyNames(root.appendingPathComponent("FolderUnicode"))
        try await savedLibraryIsReadyBeforeItsFirstScan(root.appendingPathComponent("FolderLaunch"))
        try await folderChangesKeepPersonalFields(root.appendingPathComponent("FolderChanges"))
        try await renameInFinderShowsUpUnasked(root.appendingPathComponent("FolderWatched"))
        try await sharedItemsMessageDescribesTheLatestShare(root.appendingPathComponent("FolderSharedMessage"))
        try await sharedItemsMessageCountsWhatWasTooLarge(root.appendingPathComponent("FolderSharedTooLarge"))
        try await cancelledShareValidationWaitsForRetry(root.appendingPathComponent("CancelledValidation"))
        try await lockedShareDoesNotBlockOtherBatches(root.appendingPathComponent("LockedShare"))
        try await lockedShareDoesNotBlockOtherBatches(root.appendingPathComponent("LockedCleanup"), cleanup: true)
        try await sharedBatchesTheExtensionDidNotWriteAreSetAside(root.appendingPathComponent("FolderSharedSetAside"))
        try await folderAnswersDuringAScan(root.appendingPathComponent("FolderDuringScan"))
        try await unreadableSubfoldersNeverLoseRecords(root.appendingPathComponent("FolderUnreadable"))
        try await unrecordablePathsMakeTheScanIncomplete(root.appendingPathComponent("FolderUnrecordable"))
        try await scanCutShortMarksNothingMissing(root.appendingPathComponent("FolderCutShort"))
        try await backslashPathsSayWhatToDo(root.appendingPathComponent("FolderBackslash"))
        try await waitingListsOnlyUndownloadedFiles(root.appendingPathComponent("FolderWaiting"))
        try await pdfRenamedWhileInICloudKeepsItsRecord(root.appendingPathComponent("FolderRenamedInICloud"))
        try await downloadRequestsFollowScannedEntries(root.appendingPathComponent("DownloadTargets"))
        try await refusedDownloads(root.appendingPathComponent("Refusals"))
        try await folderStillInICloudSaysSo(root.appendingPathComponent("FolderInICloud"))
        try await newlyChosenFolderIsNotSaidToBeInICloud(root.appendingPathComponent("FolderInICloudSwitch"))
        try await newlyChosenFolderIsNotDownloadedUnasked(root.appendingPathComponent("FolderDownloadSwitch"))
        try await newlyChosenFolderDropsTheEarlierFoldersTrouble(root.appendingPathComponent("FolderTroubleSwitch"))
        try await replacementsAndRetriedShares(root.appendingPathComponent("FolderReplacements"))
        try await sharedNoteIsKeptWhenNotesExist(root.appendingPathComponent("FolderSharedNotes"))
        try await changingFoldersStopsAnImport(root.appendingPathComponent("FolderImportChoice"))
        try await cancellationNeverReachesTheScan(root.appendingPathComponent("FolderCancellation"))
        try await freshShareReconciliation(root.appendingPathComponent("FreshShares"))
        try await retriedShareBatchAddsEachFileOnce(root.appendingPathComponent("FolderRetriedShares"))
        try await scanThatCannotBeAddedIsKept(root.appendingPathComponent("FolderKeptScan"))
        try await sharedItemsWaitForTheFolderWithoutAnAlert(root.appendingPathComponent("FolderSharedWaiting"))
        try await sharedPDFInTheFolderIsSaidToBeThere(root.appendingPathComponent("FolderSharedInFolder"))
        try await notesWaitForPublishingFolder(root.appendingPathComponent("ShareDestination"))
        try await retriedShareFollowsWhatBecameOfItsCopy(root.appendingPathComponent("FolderRetriedCopy"))
        try await alertSetDuringASharedAddThatSucceedsStays(root.appendingPathComponent("FolderSharedAlertKept"))
        try await sharedItemsTheFolderRefusesSayWhy(root.appendingPathComponent("FolderSharedRefused"))
        try await sharedItemsBeforeAFolderIsChosenSayTheyWait(root.appendingPathComponent("FolderSharedBeforeFolder"))
        try await chosenFolderThatCannotBeOpenedSaysSo(root.appendingPathComponent("FolderCannotOpen"))
        try await chosenFolderIsNamedAsTheSystemShowsIt(root.appendingPathComponent("FolderShownName"))
        try await userRenamesAFileAndMovesOneToTheTrash(root.appendingPathComponent("FolderRenameTrash"))
        try await addedPDFNeverTakesAKeptRecordsName(root.appendingPathComponent("FolderKeptName"))
        try await unavailableCopyDoesNotHideALocalDuplicate(root.appendingPathComponent("FolderLocalCopy"))
        try await batchLookupFollowsEdits(root.appendingPathComponent("BatchLookup"))
        try await pdfsAddedTogetherScanTheFolderTwice(root.appendingPathComponent("FolderAddedTogether"))
        try await unicodeRenamesStayInPlace(root.appendingPathComponent("FolderUnicodeRename"))
        #if os(macOS)
        try await dragKeepsOriginalPDF(root.appendingPathComponent("Drag"))
        #endif
        try await fileQuestionsKeepTheirTargets(root.appendingPathComponent("FileQuestions"))
        try await unscannedEditsCancelFileActions(root.appendingPathComponent("UnscannedEdits"))
        try await replacementDirectoryIsNotTheChosenFolder(root.appendingPathComponent("ChangedDirectory"))
        try await queuedFileChangesStayInTheirFolder(root.appendingPathComponent("QueuedChanges"))
        try await fileUndoStaysWithItsFolder(root.appendingPathComponent("FolderUndo"))
    }

    private static func coldFolderChoiceRejectsSubstitution(_ area: URL) async throws {
        let library = area.appendingPathComponent("Library"), files = area.appendingPathComponent("Papers")
        let inbox = area.appendingPathComponent("Inbox"), away = area.appendingPathComponent("Away")
        let saved = library.appendingPathComponent("Folder.json"), manager = FileManager.default
        try write("original", to: files.appendingPathComponent("Original.pdf"))
        do {
            let store = try PDFLibraryStore(storageDirectory: library)
            try require(await store.connectFolder(files), "Could not choose A")
            try require(store.update(store.documents[0], title: "Mine", context: "Keep", tags: [], collectionIDs: []),
                        "Could not edit A")
        }
        let bookmark = try Data(contentsOf: saved), id = UUID()
        let batch = inbox.appendingPathComponent(id.uuidString)
        try write("incoming", to: batch.appendingPathComponent("0-Incoming.pdf"))
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: ["0-Incoming.pdf"]))
            .write(to: batch.appendingPathComponent("manifest.json"))
        try manager.moveItem(at: files, to: away)
        try write("other", to: files.appendingPathComponent("Other.pdf"))
        let suite = "Sheaf.ColdChoice." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for stale in [false, true] {
            var services = PDFFolderFileServices.system
            services.resolveBookmark = { _ in (files, stale) }
            let session = try SheafSession(storageDirectory: library, preferences: UserDefaults(suiteName: suite)!,
                                           intakeDirectory: inbox, fileServices: services)
            session.indexer.pause()
            let store = session.store
            await session.becameActive()
            try require(store.needsFolderAccess && store.documents.count == 1 && !store.documents[0].isMissing &&
                        store.documents[0].title == "Mine" && store.documents[0].context == "Keep",
                        "A replacement was scanned on relaunch")
            try require(!(await store.connectFolder(files, reconnecting: true)), "Reconnect accepted B")
            try require(try Data(contentsOf: saved) == bookmark && manager.fileExists(atPath: batch.path) &&
                        manager.contentsOfDirectory(atPath: files.path) == ["Other.pdf"], "B changed the choice or inbox")
            session.enteredBackground()
        }
        let other = area.appendingPathComponent("Other")
        try manager.moveItem(at: files, to: other)
        try manager.moveItem(at: away, to: files)
        let session = try SheafSession(storageDirectory: library, preferences: UserDefaults(suiteName: suite)!,
                                       intakeDirectory: inbox)
        session.indexer.pause()
        await session.becameActive()
        await session.becameActive()
        try require(try manager.contentsOfDirectory(atPath: files.path).sorted() == ["Incoming.pdf", "Original.pdf"] &&
                    !manager.fileExists(atPath: batch.path), "Recovery failed to deliver once to A")
        try require(await session.store.connectFolder(other), "An explicit switch to B failed")
        session.enteredBackground()
    }

    /// A sandbox can still stat the folder and every known path after it has lost
    /// permission to list the folder. A saved contents hash can then mask the loss.
    private static func unreadableRootKeepsItsLibrary(_ area: URL) async throws {
        guard getuid() != 0 else {
            print("SKIP: the permission-only folder check needs a non-root user")
            return
        }
        let files = area.appendingPathComponent("Papers"), library = area.appendingPathComponent("Library")
        let path = "Chapter/Guide.pdf", paper = files.appendingPathComponent(path)
        try write("unchanged", to: paper)
        let manager = FileManager.default
        let store = try PDFLibraryStore(storageDirectory: library)
        try require(await store.connectFolder(files), "The readable folder did not open")
        guard let record = store.documents.first else { throw Failure(description: "Missing guide") }
        try require(store.update(record, title: "Mine", context: "My notes", tags: ["keep"], collectionIDs: []),
                    "Could not save personal fields")
        let lease = try await store.folder.open(relativePath: path)
        try await store.folder.validateForReading(lease, sha256: record.sha256)
        let saved = library.appendingPathComponent("Folder.json")
        let original = try Data(contentsOf: saved)
        let permissions = try manager.attributesOfItem(atPath: files.path)[.posixPermissions] ?? 0o755
        try manager.setAttributes([.posixPermissions: 0o111], ofItemAtPath: files.path)
        defer { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: files.path) }
        try require(manager.fileExists(atPath: paper.path), "The test needs visible metadata")
        await store.scanFolder()
        try require(store.needsFolderAccess && store.folderError == PDFFolder.FolderError.accessLost.localizedDescription &&
                    store.folderIssues.isEmpty,
                    "A denied root was reported as one unreadable item instead of lost folder access")
        try require(!record.isMissing && store.documents.count == 1 && record.title == "Mine" &&
                    record.context == "My notes" && record.tags == ["keep"], "The failed scan changed the library")
        do {
            try await store.folder.validateForReading(lease, sha256: record.sha256)
            throw Failure(description: "A cached proof let a denied folder reach the PDF reader")
        } catch PDFFolder.FolderError.accessLost {}
        var services = PDFFolderFileServices.system
        services.resolveBookmark = { _ in (files, true) }
        services.beginAccess = { _ in false }
        services.makeBookmark = { _ in Data("must not replace a usable bookmark".utf8) }
        let reopened = PDFFolder(supportDirectory: library, services: services)
        do {
            _ = try await reopened.openForReading(relativePath: path) {}
            throw Failure(description: "A resolved URL without read access supplied a file")
        } catch PDFFolder.FolderError.accessLost {}
        do {
            try await reopened.choose(files)
            throw Failure(description: "A denied choice replaced the bookmark")
        } catch PDFFolder.FolderError.cannotOpenChosen {}
        try require(try Data(contentsOf: saved) == original, "A failed refresh changed the saved choice")
        let other = area.appendingPathComponent("Other/Papers")
        try write("unrelated", to: other.appendingPathComponent(path))
        let revision = store.folderRevision
        try require(!(await store.connectFolder(other, reconnecting: true)), "Reconnection accepted a namesake folder")
        try require(store.needsFolderAccess && store.folderRevision == revision && !record.isMissing &&
                    store.folderError == PDFFolder.FolderError.wrongFolder.localizedDescription &&
                    (try Data(contentsOf: saved)) == original, "A rejected reconnection changed the saved choice")
        try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: files.path)
        try require(await store.connectFolder(files, reconnecting: true), "Choosing the original folder again did not restore access")
        let current = try await store.folder.openForReading(relativePath: path) {}
        try await store.folder.validateForReading(current, sha256: record.sha256)
        try require(!store.needsFolderAccess && store.folderError == nil && store.document(record.id) === record &&
                    record.title == "Mine" && record.context == "My notes" && record.tags == ["keep"] &&
                    (try Data(contentsOf: current.url)) == Data("unchanged".utf8), "Reconnection lost data")

        // A bookmark from an earlier launch might no longer resolve at all.
        // Use the saved identity only to check a new, explicit picker choice.
        var denied = PDFFolderFileServices.system
        denied.resolveBookmark = { _ in throw CocoaError(.fileReadNoPermission) }
        let cold = PDFFolder(supportDirectory: library, services: denied)
        do {
            try await cold.choose(other, reconnecting: true)
            throw Failure(description: "An unresolvable bookmark accepted a similarly named folder")
        } catch PDFFolder.FolderError.wrongFolder {}
        try await cold.choose(files, reconnecting: true)
        let coldLease = try await cold.openForReading(relativePath: path) {}
        try await cold.validateForReading(coldLease, sha256: record.sha256)

        // A pre-upgrade choice has no saved identity. Resolve its bookmark
        // after the picker grants access and compare the actual directories.
        var legacy = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        legacy.removeValue(forKey: "directoryID")
        try JSONSerialization.data(withJSONObject: legacy).write(to: saved, options: .atomic)
        let upgraded = PDFFolder(supportDirectory: library)
        try require(try await upgraded.selection()?.displayName == "Papers", "An older saved choice was lost")
        do {
            try await upgraded.choose(other, reconnecting: true)
            throw Failure(description: "A legacy bookmark accepted a similarly named folder")
        } catch PDFFolder.FolderError.wrongFolder {}
        try await upgraded.choose(files, reconnecting: true)
        let restored = PDFFolder(supportDirectory: library)
        let reopenedFile = try await restored.openForReading(relativePath: path) {}
        try await restored.validateForReading(reopenedFile, sha256: record.sha256)
        print("PASS: a visible but unreadable root requests folder access, keeps the bookmark and records, and reopens in place")
    }

    private static func fileQuestionsKeepTheirTargets(_ area: URL) async throws {
        let a = area.appendingPathComponent("A"), b = area.appendingPathComponent("B")
        let trash = area.appendingPathComponent("Trash"), manager = FileManager.default
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        for folder in [a, b] {
            try write("same bytes", to: folder.appendingPathComponent("One.pdf"))
            try write("another PDF", to: folder.appendingPathComponent("Two.pdf"))
        }
        var services = PDFFolderFileServices.system
        services.trash = { url in
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(a), "Could not open A")
        guard let one = store.documents.first(where: { $0.relativePath == "One.pdf" }),
              let two = store.documents.first(where: { $0.relativePath == "Two.pdf" }) else {
            throw Failure(description: "Missing file question fixtures")
        }
        let old = store.fileActionTargets(for: [one, two])
        try require(old.count == 2 && old[0].filename == "One.pdf", "Missing confirmation names")
        try require(await store.connectFolder(b) && store.document(old[0].id) === one,
                    "The second scan did not reuse the same-path record")
        try require(!(await store.renameFile(old[0], to: "Wrong", undoManager: nil)), "An old rename followed a folder switch")
        try require(await store.moveFilesToTrash(old, undoManager: nil).isEmpty, "An old Trash followed a folder switch")

        let beforeRename = store.fileActionTargets(for: [one, two])
        try require(await store.renameFile(of: two, to: "Third"), "A second window could not rename its file")
        try require(!store.isCurrent(beforeRename[1]) && beforeRename[1].filename == "Two.pdf",
                    "A question changed its label when another window renamed a file")
        try require(await store.moveFilesToTrash(beforeRename, undoManager: nil).isEmpty,
                    "The first file moved before the stale second was checked")
        try require(try manager.contentsOfDirectory(atPath: trash.path).isEmpty &&
                    manager.contentsOfDirectory(atPath: b.path).sorted() == ["One.pdf", "Third.pdf"],
                    "A stale confirmation changed a file")

        let replaced = store.fileActionTargets(for: [two])[0]
        try write("replacement", to: b.appendingPathComponent("Third.pdf"))
        await store.scanFolder()
        try require(!(await store.renameFile(replaced, to: "Wrong", undoManager: nil)), "A rename followed a revision change")
        let current = store.fileActionTargets(for: [one, two])
        try require(store.update(one, title: "My choice", context: "Note", tags: [], collectionIDs: []) &&
                    store.isCurrent(current[0]), "A metadata edit invalidated the same file")
        // Reconcile a change to the remaining file after the first move.
        let change = try PDFFileObservation(relativePath: "Third.pdf", sha256: String(repeating: "a", count: 64), byteCount: 15)
        store.onChange = {
            store.onChange = nil
            store.reconcile(observed: [change], scanIsComplete: false)
        }
        let moved = await store.moveFilesToTrash(current, undoManager: nil)
        try require(moved == [current[0].id] && one.isMissing && one.isHidden && one.title == "My choice" &&
                    !two.isMissing && !two.isHidden && (try Data(contentsOf: b.appendingPathComponent("Third.pdf"))) == Data("replacement".utf8),
                    "A mid-batch change moved an unconfirmed file or lost the first result")
        await store.scanFolder()
        let rename = store.fileActionTargets(for: [two])[0]
        try require(await store.renameFile(rename, to: "Current", undoManager: nil), "A current rename failed")
        let last = store.fileActionTargets(for: [two])[0]
        try require(await store.startOver(), "Could not retire the old confirmation")
        try require(!(await store.renameFile(last, to: "Wrong", undoManager: nil)), "A retired confirmation found the new record")
        try require(try Data(contentsOf: b.appendingPathComponent("Current.pdf")) == Data("replacement".utf8) &&
                    manager.contentsOfDirectory(atPath: trash.path) == ["One.pdf"], "An unconfirmed file changed")
        print("PASS: Rename and Trash questions keep the original selection, path and revision across windows and batch steps")
    }

    private static func unscannedEditsCancelFileActions(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), paper = files.appendingPathComponent("Paper.pdf")
        let trash = area.appendingPathComponent("Test Trash"), manager = FileManager.default
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        try write("edition A", to: paper)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: paper.path)
        let log = HashLog()
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            log.note(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        services.trash = { url in
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "Could not scan file action fixture")
        guard let record = store.documents.first else { throw Failure(description: "Missing file action fixture") }
        let target = store.fileActionTargets(for: [record])[0]
        try Data("edition B".utf8).write(to: paper, options: .atomic)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: paper.path)
        try require(!(await store.renameFile(target, to: "Wrong", undoManager: nil)) &&
                    store.errorMessage == PDFFolder.FolderError.staleFileAction.localizedDescription,
                    "Rename acted on a replacement before the next scan")
        try require(await store.moveFilesToTrash([target], undoManager: nil).isEmpty &&
                    !record.isMissing && !record.isHidden && record.relativePath == "Paper.pdf" &&
                    (try manager.contentsOfDirectory(atPath: trash.path)).isEmpty &&
                    (try Data(contentsOf: paper)) == Data("edition B".utf8),
                    "Trash acted on a replacement before the next scan")
        await store.scanFolder()
        let fresh = store.fileActionTargets(for: [record])[0]
        try require(await store.renameFile(fresh, to: "Current", undoManager: nil) && log.count { _ in true } == 2,
                    "A newly confirmed rename failed or re-read an unchanged file")
        // Immediately after a rename the new name has no saved proof.
        let renamed = store.fileActionTargets(for: [record])[0]
        let current = files.appendingPathComponent("Current.pdf")
        try Data("edition C".utf8).write(to: current, options: .atomic)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: current.path)
        try require(await store.moveFilesToTrash([renamed], undoManager: nil).isEmpty &&
                    (try Data(contentsOf: current)) == Data("edition C".utf8) && !record.isMissing,
                    "A file without a warm proof changed before Trash")
        await store.scanFolder()
        let undo = UndoManager()
        store.errorMessage = nil
        try require(await store.renameFile(of: record, to: "Again", undoManager: undo), "Confirmed rename failed")
        undo.undo()
        try await waitForUndo { record.relativePath == "Current.pdf" || store.errorMessage != nil }
        try require(await store.renameFile(of: record, to: "Restored"), "Rename after Undo required a rescan")
        undo.removeAllActions()
        try require(await store.moveFileToTrash(record, undoManager: undo), "Trash after rename required a rescan")
        undo.undo()
        try await waitForUndo { !record.isMissing || store.errorMessage != nil }
        try require(await store.moveFileToTrash(record, undoManager: undo), "Trash after Restore required a rescan")
        let marker = files.appendingPathComponent(".Restored.pdf.icloud")
        try write("reserved", to: marker)
        store.errorMessage = nil
        undo.undo()
        try await waitForUndo { store.errorMessage != nil || !record.isMissing }
        try require(record.isMissing && (try Data(contentsOf: marker)) == Data("reserved".utf8) &&
                    (try Data(contentsOf: trash.appendingPathComponent("Restored.pdf"))) == Data("edition C".utf8),
                    "Restore used the name held by an iCloud placeholder")
        print("PASS: file actions reject unscanned revisions, even with a preserved date and size, and reuse current proofs")
    }

    private static func replacementDirectoryIsNotTheChosenFolder(_ area: URL) async throws {
        let files = area.appendingPathComponent("Chosen"), away = area.appendingPathComponent("Away")
        let replacement = area.appendingPathComponent("Replacement"), manager = FileManager.default
        let shared = area.appendingPathComponent("Incoming.pdf")
        try write("incoming", to: shared)
        try write("original", to: files.appendingPathComponent("Original.pdf"))
        try write("unrelated", to: replacement.appendingPathComponent("Other.pdf"))
        let gate = HashGate(folderName: "Chosen"), swapOnWrite = Flag()
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        // This provider resolves by path even while another directory occupies it.
        services.resolveBookmark = { _ in (files, false) }
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        services.coordinateWriting = { _, change in
            if swapOnWrite.isSet {
                try? FileManager.default.moveItem(at: files, to: away)
                try? FileManager.default.moveItem(at: replacement, to: files)
            }
            change()
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "Could not choose the original directory")
        guard let original = store.documents.first else { throw Failure(description: "No original record") }
        try require(store.update(original, title: "Mine", context: "Remember", tags: [], collectionIDs: []), "Edit failed")
        let accepted = try await store.folder.folderLease()
        let item = try await store.folder.identify(shared)
        try manager.moveItem(at: files, to: away)
        try manager.moveItem(at: replacement, to: files)
        func restore() throws {
            try manager.moveItem(at: files, to: replacement)
            try manager.moveItem(at: away, to: files)
        }
        func unchanged() throws {
            try require(store.documents.count == 1 && !original.isMissing && original.title == "Mine" &&
                        original.context == "Remember" && original.relativePath == "Original.pdf",
                        "A substitute folder changed the library")
            try require(try manager.contentsOfDirectory(atPath: files.path) == ["Other.pdf"] &&
                        Data(contentsOf: files.appendingPathComponent("Other.pdf")) == Data("unrelated".utf8),
                        "The replacement received a copy or lost its own file")
        }
        do {
            _ = try await store.folder.add(from: item, to: accepted, suggestedName: "Copy", heldNames: [])
            throw Failure(description: "The old lease wrote to a different directory")
        } catch PDFFolder.FolderError.accessLost {}
        for _ in 0..<2 {
            await store.scanFolder()
            try require(store.folderError == PDFFolder.FolderError.accessLost.localizedDescription, "No access warning")
            try unchanged()
        }
        do {
            _ = try await store.folder.open(relativePath: "Other.pdf")
            throw Failure(description: "A different directory supplied a file")
        } catch PDFFolder.FolderError.accessLost {}
        try restore()
        await store.scanFolder()
        try require(store.folderError == nil && store.documents.first === original, "The original could not return")

        // Replace the root while a file in an already enumerated directory is being read.
        try write("changed", to: files.appendingPathComponent("Original.pdf"))
        gate.hold("Original.pdf")
        let scan = Task { await store.scanFolder() }
        try await eventually("Scan did not reach the hash") { gate.isHolding }
        try manager.moveItem(at: files, to: away)
        try manager.moveItem(at: replacement, to: files)
        gate.release()
        await scan.value
        try require(store.folderError != nil, "A scan completed across two directory identities")
        try unchanged()
        try restore()
        await store.scanFolder()
        swapOnWrite.set(true)
        let add = await store.addPDF(from: shared, suggestedName: "Copy", context: "Private")
        try require(add == nil, "The copy followed a directory replaced during coordination")
        try unchanged()
        swapOnWrite.set(false)
        try require(await store.connectFolder(files) && store.documents.contains(where: { $0.relativePath == "Other.pdf" }),
                    "An explicit new choice was not honored")
        try require(try Data(contentsOf: away.appendingPathComponent("Original.pdf")) == Data("changed".utf8) &&
                    Data(contentsOf: shared) == Data("incoming".utf8), "The original files changed")
        // A completed copy stays completed even if the directory is replaced
        // before the receipt callback returns. The substitute gets no note.
        let saved = area.appendingPathComponent("Saved")
        let result = await store.addPDFReportingOutcome(from: shared, suggestedName: "Kept", context: "Private") { _, _, _ in
            try manager.moveItem(at: files, to: saved)
            try manager.createDirectory(at: files, withIntermediateDirectories: true)
        }
        guard case .copied(let path, _, _) = result, path == "Kept.pdf" else {
            throw Failure(description: "A published copy was lost across a directory change")
        }
        try require(try Data(contentsOf: saved.appendingPathComponent(path)) == Data("incoming".utf8) &&
                    manager.contentsOfDirectory(atPath: files.path).isEmpty &&
                    !store.documents.contains(where: { $0.context == "Private" }),
                    "A pending note or copy followed the directory change")
        print("PASS: a replaced root cannot supply a scan, open or copy, and restoring or choosing a folder works")
    }

    private static func readingRejectsLinkedParents(_ area: URL) async throws {
        let folderURL = area.appendingPathComponent("Chosen")
        let box = folderURL.appendingPathComponent("Box"), moved = area.appendingPathComponent("Moved")
        let path = "Box/Paper.pdf", file = folderURL.appendingPathComponent(path)
        try write("same bytes", to: file)
        @Sendable func redirect() throws {
            try FileManager.default.moveItem(at: box, to: moved)
            try FileManager.default.createSymbolicLink(at: box, withDestinationURL: moved)
        }
        func restore() throws {
            try FileManager.default.removeItem(at: box)
            try FileManager.default.moveItem(at: moved, to: box)
        }

        enum Switch { case none, local, remote, hashing }
        let mode = Mutex(Switch.none), downloads = Mutex(0)
        let system = PDFFolderFileServices.system
        var services = system
        services.isDownloaded = { _ in
            let state = mode.withLock { $0 }
            if state == .local || state == .remote { try redirect() }
            return state != .remote
        }
        services.requestDownload = { _ in downloads.withLock { $0 += 1 } }
        services.sha256 = { url in
            let digest = try system.sha256(url)
            if mode.withLock({ $0 }) == .hashing { try redirect() }
            return digest
        }

        let folder = PDFFolder(supportDirectory: area, services: services)
        try await folder.choose(folderURL)
        let digest = try system.sha256(file)
        let lease = try await folder.open(relativePath: path)
        mode.withLock { $0 = .hashing }
        try require(!(try await folder.contentMatches(lease, sha256: digest)), "A redirected read established a proof")
        try restore()
        mode.withLock { $0 = .none }
        try require(try await folder.contentMatches(lease, sha256: digest), "A restored PDF was refused")
        try redirect()
        try require(!(await folder.isUnchanged(lease)), "A linked ancestor looked unchanged")
        try require(!(try await folder.contentMatches(lease, sha256: digest)), "A redirected path reused a proof")
        try restore()
        for state in [Switch.local, .remote] {
            mode.withLock { $0 = state }
            do {
                _ = try await folder.open(relativePath: path)
                throw Failure(description: "A changed parent supplied a reading lease")
            } catch PDFFolder.FolderError.outsideFolder {}
            try restore()
        }
        mode.withLock { $0 = .none }
        let reopened = try await folder.open(relativePath: path)
        try require(await folder.isUnchanged(reopened), "Restoring the parent did not restore access")
        try require(downloads.withLock { $0 } == 0 && (try Data(contentsOf: file)) == Data("same bytes".utf8),
                    "A switched path received a download or file change")
        print("PASS: reading checks the original parent before accepting a lease, a hash, a warm proof or a download")
    }

    private static func readerRequiresCurrentContents(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), library = area.appendingPathComponent("Library")
        let file = files.appendingPathComponent("Same.pdf")
        try write("old chapter", to: file)
        let reads = Mutex(0)
        let gate = HashGate(folderName: "Papers")
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            let digest = try PDFFolderFileServices.system.sha256(url)
            reads.withLock { $0 += 1 }
            gate.pass(url)
            return digest
        }
        let store = try PDFLibraryStore(storageDirectory: library, fileServices: services, maximumPDFBytes: 64)
        try require(await store.connectFolder(files), "Could not scan the reader fixture")
        guard let document = store.documents.first else { throw Failure(description: "Missing reader fixture") }
        let digest = document.sha256
        try require(store.update(document, title: "My title", context: "Kept", tags: [], collectionIDs: []), "No saved title")
        let folder = store.folder
        let lease = try await folder.openForReading(relativePath: "Same.pdf") {}
        reads.withLock { $0 = 0 }
        try await folder.validateForReading(lease, sha256: digest)
        try require(reads.withLock { $0 } == 0, "A warm reader reopened the file to hash it")
        // A replacement during search invalidates the old lease. Opening the
        // replacement itself is also unsafe under the original record's hash.
        try Data("new chapter".utf8).write(to: file, options: .atomic)
        let replacement = try await folder.openForReading(relativePath: "Same.pdf") {}
        for candidate in [lease, replacement] {
            do {
                try await folder.validateForReading(candidate, sha256: digest)
                throw Failure(description: "A stale match could open in a different PDF")
            } catch PDFFolder.FolderError.readerChanged {}
        }
        await store.scanFolder()
        try require(document.sha256 != digest && store.document(document.id) === document &&
                    document.title == "My title" && document.context == "Kept", "A fresh scan lost the record or user fields")
        try await folder.validateForReading(replacement, sha256: document.sha256)

        // Suspend a cold verification after reading the bytes. A new folder
        // choice has to complete without waiting for this read to return.
        let cold = PDFFolder(supportDirectory: area.appendingPathComponent("Cold"), services: services)
        try await cold.choose(files)
        let first = try await cold.openForReading(relativePath: "Same.pdf") {}
        let current = document.sha256
        gate.hold("Same.pdf")
        let checking = Task { try await cold.validateForReading(first, sha256: current) }
        try await eventually("The cold verification did not start") { gate.isHolding }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            gate.release()
        }
        defer { watchdog.cancel() }
        try await cold.choose(files)
        try require(gate.isHolding, "The pending reader verification blocked a new folder choice")
        gate.release()
        do {
            try await checking.value
            throw Failure(description: "The old lease survived a new choice")
        } catch PDFFolder.FolderError.readerChanged {}
        reads.withLock { $0 = 0 }
        let fresh = try await cold.openForReading(relativePath: "Same.pdf") {}
        try await cold.validateForReading(fresh, sha256: current)
        try require(reads.withLock { $0 } == 1, "The retired verification cached its proof in the new selection")

        try Data(repeating: 32, count: 65).write(to: file, options: .atomic)
        let large = try await folder.openForReading(relativePath: "Same.pdf") {}
        do {
            try await folder.validateForReading(large, sha256: current)
            throw Failure(description: "An oversized replacement entered the reader")
        } catch PDFFolder.FolderError.tooLargeToRead {}
        try require(reads.withLock { $0 } == 1, "The reader hashed an oversized replacement")
        print("PASS: the reader verifies the current digest after a wait and keeps cold reads off the folder actor")
    }

    private static func scanRejectsChangedSubfolders(_ area: URL) async throws {
        for queued in [false, true] {
            let root = area.appendingPathComponent(queued ? "Queued" : "Reading")
            let chosen = root.appendingPathComponent("Chosen")
            let box = chosen.appendingPathComponent("Box")
            let moved = root.appendingPathComponent("Original")
            let outside = root.appendingPathComponent("Other")
            let first = queued ? chosen.appendingPathComponent("Z.pdf") : box.appendingPathComponent("A.pdf")
            let second = box.appendingPathComponent("B.pdf")
            try write("first", to: first)
            try write("second", to: second)
            try write("unrelated", to: outside.appendingPathComponent("B.pdf"))

            let gate = HashGate(folderName: queued ? "Chosen" : "Box")
            defer { gate.release() }
            let reads = Mutex<[String]>([])
            var services = PDFFolderFileServices.system
            services.sha256 = { url in
                let hash = try PDFFolderFileServices.system.sha256(url)
                reads.withLock { $0.append(url.lastPathComponent) }
                gate.pass(url)
                // Also exercise a read that reports an error when its parent changes.
                guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
                return hash
            }
            let store = try PDFLibraryStore(storageDirectory: root.appendingPathComponent("Library"), fileServices: services)
            try require(await store.connectFolder(chosen) && store.documents.count == 2, "Cannot open the scan fixture")
            guard let paper = store.documents.first(where: { $0.filename == "B.pdf" }) else {
                throw Failure(description: "B.pdf was not discovered")
            }
            let digest = paper.sha256
            try require(store.update(paper, title: "Mine", context: "Keep", tags: ["local"], collectionIDs: []),
                        "Could not annotate B.pdf")
            let revision = store.revision
            try write("modified first", to: first)
            reads.withLock { $0.removeAll() }
            gate.hold(first.lastPathComponent)
            let scan = Task { await store.scanFolder() }
            try await eventually("The scan did not start its first read") { gate.isHolding }
            let manager = FileManager.default
            try manager.moveItem(at: box, to: moved)
            if queued { try manager.moveItem(at: outside, to: box) }
            else { try manager.createSymbolicLink(at: box, withDestinationURL: outside) }
            gate.release()
            await scan.value
            try require(store.folderError == PDFFolder.FolderError.scanChanged.localizedDescription &&
                        reads.withLock { $0 } == [first.lastPathComponent], "A switched folder supplied another child")
            try require(store.revision == revision && store.document(paper.id) === paper && paper.sha256 == digest &&
                        paper.context == "Keep" && paper.tags == ["local"] && !paper.isMissing,
                        "A switched folder changed the library")
            if queued { try manager.moveItem(at: box, to: outside) }
            else { try manager.removeItem(at: box) }
            try manager.moveItem(at: moved, to: box)
            await store.scanFolder()
            try require(store.folderError == nil && store.documents.count == 2 && store.document(paper.id)?.title == "Mine",
                        "A stable scan could not recover")
            try require(try Data(contentsOf: second) == Data("second".utf8) &&
                        Data(contentsOf: outside.appendingPathComponent("B.pdf")) == Data("unrelated".utf8),
                        "Scanning changed a file")
        }
        print("PASS: a switched queued or active subfolder cannot supply children or change library records")
    }

    private static func scanDefersMissingWhenAnEarlierListingChanges(_ area: URL) async throws {
        // Directories are popped from the walk's stack in reverse name order.
        // Move the paper after Z has been read and before A is listed.
        let files = area.appendingPathComponent("Papers")
        let start = files.appendingPathComponent("A/Notes.pdf")
        let end = files.appendingPathComponent("Z/Notes.pdf")
        let middle = files.appendingPathComponent("M/Middle.pdf")
        try write("notes", to: start)
        try write("first", to: middle)
        try FileManager.default.createDirectory(at: end.deletingLastPathComponent(), withIntermediateDirectories: true)
        let moving = Flag()
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            if moving.isSet, url.lastPathComponent == "Middle.pdf" {
                moving.set(false)
                try FileManager.default.moveItem(at: start, to: end)
            }
            return try PDFFolderFileServices.system.sha256(url)
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "Could not choose the changed-listing fixture")
        guard let record = store.documents.first(where: { $0.filename == "Notes.pdf" }) else {
            throw Failure(description: "No moving record")
        }
        try require(store.update(record, title: "My notes", context: "Save this", tags: [], collectionIDs: []), "Edit failed")
        try write("second edition", to: middle)
        moving.set(true)
        await store.scanFolder()
        try require(!moving.isSet && !record.isMissing && record.relativePath == "A/Notes.pdf" &&
                    store.folderIssues.map(\.message) == [PDFFolder.FolderError.scanChanged.localizedDescription],
                    "An unstable directory listing marked a PDF missing")
        await store.scanFolder()
        try require(store.folderIssues.isEmpty && store.documents.count == 2 && !record.isMissing &&
                    record.relativePath == "Z/Notes.pdf" && record.title == "My notes" && record.context == "Save this",
                    "A stable scan failed to follow the moved PDF with its notes")
        print("PASS: a PDF moved into a previously listed folder waits for a stable scan and retains its record")
    }

    private static func queuedFileChangesStayInTheirFolder(_ area: URL) async throws {
        let a = area.appendingPathComponent("A"), b = area.appendingPathComponent("B")
        let trash = area.appendingPathComponent("Test Trash"), manager = FileManager.default
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        for folder in [a, b] {
            for name in ["One.pdf", "Two.pdf"] {
                try write(folder.lastPathComponent + name, to: folder.appendingPathComponent(name))
            }
        }
        var services = PDFFolderFileServices.system
        services.trash = { url in
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(a), "Could not choose A")
        guard let one = store.documents.first(where: { $0.relativePath == "One.pdf" }),
              let two = store.documents.first(where: { $0.relativePath == "Two.pdf" }) else {
            throw Failure(description: "The first scan did not supply both test files")
        }
        // Pause the choice after the folder actor changed its lease and before
        // the store learned of B, as can happen while a file request is queued.
        try await store.folder.choose(b)
        let renamed = await store.renameFile(of: one, to: "Fresh")
        let trashed = await store.moveFileToTrash(two)
        try require(!renamed && !trashed && one.relativePath == "One.pdf" && !two.isHidden && !two.isMissing &&
                    store.errorMessage == PDFFolder.FolderError.staleFileAction.localizedDescription,
                    "A queued change reached a new selection or its records")
        for folder in [a, b] {
            for name in ["One.pdf", "Two.pdf"] {
                try require(try Data(contentsOf: folder.appendingPathComponent(name)) == Data((folder.lastPathComponent + name).utf8),
                            "A stale request changed a file")
            }
        }
        try require(try manager.contentsOfDirectory(atPath: trash.path).isEmpty, "A stale request reached the Trash")
        try require(await store.connectFolder(b), "Could not refresh B")
        let old = area.appendingPathComponent("Previous B")
        try manager.moveItem(at: b, to: old)
        try write("other", to: b.appendingPathComponent("One.pdf"))
        try write("another", to: b.appendingPathComponent("Two.pdf"))
        let replacedRename = await store.renameFile(of: one, to: "Renamed")
        let replacedTrash = await store.moveFileToTrash(two)
        try require(!replacedRename && !replacedTrash && (try manager.contentsOfDirectory(atPath: trash.path)).isEmpty &&
                    (try Data(contentsOf: b.appendingPathComponent("One.pdf"))) == Data("other".utf8) &&
                    (try Data(contentsOf: b.appendingPathComponent("Two.pdf"))) == Data("another".utf8),
                    "An action followed a replaced root directory")
        try require(await store.connectFolder(b), "Could not choose the replacement")
        try require(await store.renameFile(of: one, to: "Renamed"), "A fresh Rename was refused")
        try require(await store.moveFileToTrash(two), "A fresh Trash was refused")
        try require(try Data(contentsOf: b.appendingPathComponent("Renamed.pdf")) == Data("other".utf8) &&
                    Data(contentsOf: trash.appendingPathComponent("Two.pdf")) == Data("another".utf8),
                    "A new explicit action missed its selected file")
        // A provider can finish replacing the item while accepting the write.
        let incoming = a.appendingPathComponent("One.pdf")
        services.coordinateWriting = { _, change in
            try? Data("new bytes".utf8).write(to: incoming, options: .atomic)
            change()
        }
        let delayed = PDFFolder(supportDirectory: area.appendingPathComponent("Delayed"), services: services)
        try await delayed.choose(a)
        let scan = try await delayed.scan(known: [])
        guard let observed = scan.observations.first(where: { $0.relativePath == "One.pdf" }),
              let digest = observed.sha256 else { throw Failure(description: "Missing file before coordination") }
        let expected = PDFFolder.Fingerprint(relativePath: observed.relativePath, sha256: digest,
                                             byteCount: observed.byteCount, modifiedAt: observed.modifiedAt)
        do {
            _ = try await delayed.rename(expected, to: "Later", folderID: scan.folderID, undo: nil)
            throw Failure(description: "The replacement was renamed during coordination")
        } catch PDFFolder.FolderError.staleFileAction {}
        try require(try Data(contentsOf: incoming) == Data("new bytes".utf8),
                    "The change touched the replacement while waiting for coordination")
        print("PASS: queued Rename and Trash refuse a superseded selection, replaced root or coordinated replacement")
    }

    private static func unicodeRenamesStayInPlace(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), name = "\u{301}Book.PDF"
        let path = "Inbox/" + name, moved = "Inbox/Read.PDF"
        try write("nested paper", to: files.appendingPathComponent(path))
        try write("top-level paper", to: files.appendingPathComponent(name))
        try write("hidden", to: files.appendingPathComponent("." + name))
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files) && store.documents.count == 2, "Unexpected visible Unicode files")
        guard let book = store.documents.first(where: { $0.relativePath == path }) else {
            throw Failure(description: "Nested Unicode filename not found")
        }
        let rootFile = try await store.folder.open(relativePath: name)
        try require(try Data(contentsOf: rootFile.url) == Data("top-level paper".utf8), "Wrong root file")
        try require(PDFFolder.placeholderOriginalName("." + name + ".icloud") == name, "Lost the first scalar of a placeholder")
        for forbidden in ["A/" + name, "A\\" + name, "A:" + name, "." + name] {
            do {
                _ = try PDFFolder.renamedPath(of: path, to: forbidden)
                throw Failure(description: "A combining mark disguised a forbidden character")
            } catch PDFFolder.FolderError.invalidName {}
        }
        let undo = UndoManager()
        try require(store.update(book, title: "Mine", context: "Keep", tags: ["note"], collectionIDs: []), "Edit failed")
        try require(await store.renameFile(of: book, to: "Read", undoManager: undo), "Unicode rename failed")
        try require(book.relativePath == moved && undo.canUndo &&
                    (try Data(contentsOf: files.appendingPathComponent(moved))) == Data("nested paper".utf8),
                    "A rename lost the actual parent or extension")
        undo.undo()
        try await waitForUndo { book.relativePath == path }
        await store.scanFolder()
        try require(try Data(contentsOf: files.appendingPathComponent(path)) == Data("nested paper".utf8) &&
                    Data(contentsOf: files.appendingPathComponent(name)) == Data("top-level paper".utf8) &&
                    book.title == "Mine" && book.context == "Keep" && book.tags == ["note"] &&
                    !book.isMissing && store.documents.count == 2, "Undo changed the parent, file bytes or record")
        print("PASS: Unicode renames and Undo keep the actual folder, extension, file and personal fields")
    }

    /// The two changes Sheaf makes to an existing file, each because the user asked for
    /// that file by name. The Trash here is a folder beside the fixture, never the real one.
    private static func userRenamesAFileAndMovesOneToTheTrash(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), library = area.appendingPathComponent("Library")
        let trashFolder = area.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
        try write("a scan", to: files.appendingPathComponent("Inbox/Scan.PDF"))
        try write("a report, longer", to: files.appendingPathComponent("Inbox/Report.pdf"))
        try write("a third paper, longer still", to: files.appendingPathComponent("Other.pdf"))
        var services = PDFFolderFileServices.system
        services.trash = { url in
            let trashed = trashFolder.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: trashed)
            return trashed
        }
        let store = try PDFLibraryStore(storageDirectory: library, fileServices: services)
        try require(await store.connectFolder(files), "The folder could not be chosen")
        guard let scan = store.documents.first(where: { $0.relativePath == "Inbox/Scan.PDF" }),
              let report = store.documents.first(where: { $0.relativePath == "Inbox/Report.pdf" }),
              let other = store.documents.first(where: { $0.relativePath == "Other.pdf" }),
              let shelf = store.addCollection("Reading") else { throw Failure(description: "Rename fixtures missing") }
        try require(store.update(report, title: "My report", context: "Quarterly", tags: ["work"], collectionIDs: [shelf.id]),
                    "Edits failed")
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: files.appendingPathComponent(path).path) }

        // A rename stays in the file's own folder and keeps its extension as written.
        try require(await store.renameFile(of: scan, to: "  Clinic visit.pdf "), "A rename failed: " + (store.errorMessage ?? ""))
        try require(scan.relativePath == "Inbox/Clinic visit.PDF" && scan.title == "Clinic visit" &&
                    exists("Inbox/Clinic visit.PDF") && !exists("Inbox/Scan.PDF"),
                    "A renamed file is not where its record says, or its title did not follow: " + scan.relativePath)
        // A title the user wrote stays, with everything else they wrote.
        try require(await store.renameFile(of: report, to: "Q3"), "A rename failed: " + (store.errorMessage ?? ""))
        try require(report.relativePath == "Inbox/Q3.pdf" && report.title == "My report" && report.context == "Quarterly" &&
                    report.tags == ["work"] && report.collectionIDs == [shelf.id], "A renamed PDF lost what the user wrote")
        await store.scanFolder()
        try require(store.documents.count == 3 && !scan.isMissing && !report.isMissing &&
                    scan.relativePath == "Inbox/Clinic visit.PDF" && report.relativePath == "Inbox/Q3.pdf",
                    "A scan after a rename changed the records")

        // Refused, with the folder as it was: a name in use, names a file cannot have, and a missing PDF's name.
        for name in ["Clinic visit", "", " .pdf", ".hidden", "a/b", "a:b", "a\\b", String(repeating: "x", count: 300)] {
            store.errorMessage = nil
            try require(!(await store.renameFile(of: report, to: name)) && store.errorMessage != nil &&
                        report.relativePath == "Inbox/Q3.pdf" && exists("Inbox/Q3.pdf"), "A rename to “\(name)” was not refused")
        }
        try require(try Data(contentsOf: files.appendingPathComponent("Inbox/Clinic visit.PDF")) == Data("a scan".utf8),
                    "A refused rename changed another file")
        store.errorMessage = nil
        try require(await store.renameFile(of: report, to: "Q3.pdf") && store.errorMessage == nil, "Keeping the same name was an error")

        // Moved to the Trash: out of the folder, never removed outright, and the record kept, hidden and missing.
        try require(await store.moveFileToTrash(report), "Moving to the Trash failed: " + (store.errorMessage ?? ""))
        try require(!exists("Inbox/Q3.pdf") &&
                    (try Data(contentsOf: trashFolder.appendingPathComponent("Q3.pdf"))) == Data("a report, longer".utf8),
                    "The file was not moved to the Trash whole")
        try require(store.documents.count == 3 && report.isMissing && report.isHidden && report.context == "Quarterly" &&
                    !store.visibleDocuments.contains { $0.id == report.id }, "A PDF moved to the Trash is still listed, or lost its record")
        await store.scanFolder()
        try require(store.documents.count == 3 && report.isMissing && report.isHidden && !other.isMissing && !scan.isMissing,
                    "A scan after a move to the Trash changed the records")
        // Its name is still its record's, so another PDF cannot take it, and it cannot be renamed or moved again.
        store.errorMessage = nil
        let tookItsName = await store.renameFile(of: other, to: "Inbox/Q3")
        let renamedMissing = await store.renameFile(of: report, to: "Q4")
        let movedMissing = await store.moveFileToTrash(report)
        try require(!tookItsName && !renamedMissing && !movedMissing && exists("Other.pdf"),
                    "A missing PDF was renamed or moved, or its name was taken")
        // Nor in other capitals, which most volumes ignore: the scan beside it, whose extension is
        // written ".PDF", cannot become "Q3.PDF" or "q3.PDF", and the folder stays as it was.
        for name in ["Q3", "q3"] {
            store.errorMessage = nil
            try require(!(await store.renameFile(of: scan, to: name)) &&
                        store.errorMessage == PDFFolder.FolderError.nameTaken.localizedDescription &&
                        scan.relativePath == "Inbox/Clinic visit.PDF" && scan.title == "Clinic visit" &&
                        report.relativePath == "Inbox/Q3.pdf" && report.isMissing && report.isHidden &&
                        (try FileManager.default.contentsOfDirectory(atPath: files.appendingPathComponent("Inbox").path)) ==
                            ["Clinic visit.PDF"],
                        "A rename to “\(name)” took a trashed PDF's name in other capitals: " + scan.relativePath)
        }

        // Put back: the same record, with what the user wrote, shown again when the user chooses.
        try FileManager.default.moveItem(at: trashFolder.appendingPathComponent("Q3.pdf"), to: files.appendingPathComponent("Inbox/Q3.pdf"))
        await store.scanFolder()
        try require(store.documents.count == 3 && !report.isMissing && report.isHidden && report.title == "My report" &&
                    report.tags == ["work"] && store.unhide(report) && store.visibleDocuments.count == 3,
                    "A PDF put back from the Trash did not reclaim its record")

        // Undo of a move to the Trash: the file returns to its place and the PDF is listed again.
        // A file that took the place meanwhile is never replaced.
        let undo = UndoManager()
        store.undoManager = undo
        try require(await store.moveFileToTrash(report) && report.isMissing && report.isHidden, "A second move to the Trash failed")
        let inTrash = trashFolder.appendingPathComponent("Q3.pdf")
        try write("someone else's file", to: files.appendingPathComponent("Inbox/Q3.pdf"))
        store.errorMessage = nil
        undo.undo()
        try await waitForUndo { store.errorMessage != nil || !report.isMissing }
        try require(store.errorMessage != nil && report.isMissing && FileManager.default.fileExists(atPath: inTrash.path) &&
                    (try Data(contentsOf: files.appendingPathComponent("Inbox/Q3.pdf"))) == Data("someone else's file".utf8),
                    "Undo replaced a file that had taken the trashed PDF's place")
        try FileManager.default.removeItem(at: files.appendingPathComponent("Inbox/Q3.pdf"))
        try FileManager.default.moveItem(at: inTrash, to: files.appendingPathComponent("Inbox/Q3.pdf"))
        await store.scanFolder()
        try require(store.unhide(report), "Could not show the returned PDF")
        undo.removeAllActions()
        store.errorMessage = nil
        try require(await store.moveFileToTrash(report) && undo.canUndo, "Trash did not register its inverse")
        undo.undo()
        try await waitForUndo { !report.isMissing || store.errorMessage != nil }
        try require(!undo.canUndo && !undo.canRedo, "Undo offered an unconfirmed second trip to the Trash")
        try require(!report.isMissing &&
                    !report.isHidden && report.title == "My report" && exists("Inbox/Q3.pdf") &&
                    !FileManager.default.fileExists(atPath: inTrash.path),
                    "Undo did not put a trashed PDF back: " + (store.errorMessage ?? ""))
        await store.scanFolder()
        try require(store.documents.count == 3 && !report.isMissing && store.visibleDocuments.count == 3,
                    "A scan after Undo changed the records")
        print("PASS: a rename the user asks for stays in its folder, replaces nothing, and keeps the record; a move to the Trash keeps the record hidden until the file is put back, by hand or by Undo")
    }

    /// A PDF the user adds never takes the name of one whose record is kept after its file left
    /// the folder, such as one moved to the Trash, in any capitals: it gets a free name and a
    /// record of its own. The kept record keeps what the user wrote, Undo can still put its file
    /// back, and the same PDF shared again is still known by its contents.
    private static func addedPDFNeverTakesAKeptRecordsName(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), incoming = area.appendingPathComponent("Incoming")
        let trashFolder = area.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
        try write("the first report", to: files.appendingPathComponent("Report.pdf"))
        var services = PDFFolderFileServices.system
        services.trash = { url in
            let trashed = trashFolder.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: trashed)
            return trashed
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "The folder could not be chosen")
        guard let report = store.documents.first(where: { $0.relativePath == "Report.pdf" }),
              let shelf = store.addCollection("Reading") else { throw Failure(description: "Name fixtures missing") }
        try require(store.update(report, title: "My report", context: "Quarterly", tags: ["work"], collectionIDs: [shelf.id]),
                    "Edits failed")
        let digest = report.sha256
        let undo = UndoManager()
        store.undoManager = undo
        try require(await store.moveFileToTrash(report) && report.isMissing && report.isHidden,
                    "Moving to the Trash failed: " + (store.errorMessage ?? ""))
        func inFolder() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() }
        func keptAsTrashed() -> Bool {
            report.relativePath == "Report.pdf" && report.isMissing && report.isHidden && report.title == "My report" &&
                report.context == "Quarterly" && report.tags == ["work"] && report.collectionIDs == [shelf.id] &&
                report.sha256 == digest
        }

        // A different PDF with the trashed one's name is written under the next free name, with a record of its own.
        try write("a different report", to: incoming.appendingPathComponent("Different.pdf"))
        guard let added = await store.addPDF(from: incoming.appendingPathComponent("Different.pdf"), suggestedName: "Report") else {
            throw Failure(description: "A PDF named like a trashed one was not added: " + (store.errorMessage ?? ""))
        }
        try require(added.id != report.id && added.relativePath == "Report 2.pdf" && added.title == "Report 2" &&
                    !added.isHidden && !added.isMissing && added.context.isEmpty && added.tags.isEmpty &&
                    added.collectionIDs.isEmpty,
                    "A PDF added under a trashed PDF's name took its record or its name: \(added.relativePath), " +
                    "the trashed PDF's record: \(added.id == report.id), hidden: \(added.isHidden), contents changed: \(added.sha256 != digest)")
        try require(keptAsTrashed(), "The trashed PDF's record changed when a PDF with its name was added")
        // Most volumes ignore capitals, so the name in other capitals is taken too.
        try write("a different report, in other capitals", to: incoming.appendingPathComponent("Capitals.pdf"))
        guard let lower = await store.addPDF(from: incoming.appendingPathComponent("Capitals.pdf"), suggestedName: "report") else {
            throw Failure(description: "A PDF named like a trashed one in other capitals was not added: " + (store.errorMessage ?? ""))
        }
        try require(lower.id != report.id && lower.id != added.id && lower.relativePath == "report 3.pdf" && !lower.isHidden,
                    "A PDF added under a trashed PDF's name in other capitals took that name: " + lower.relativePath)
        try require(keptAsTrashed() && store.documents.count == 3 && (try inFolder()) == ["Report 2.pdf", "report 3.pdf"],
                    "Adding PDFs named like a trashed one changed its record or another file: \(try inFolder())")

        // Nothing took its name, so Undo puts the file back where it was, and the record is shown again.
        store.errorMessage = nil
        undo.undo()
        try await waitForUndo { !report.isMissing || store.errorMessage != nil }
        try require(!report.isMissing && !report.isHidden && report.relativePath == "Report.pdf" && report.title == "My report" &&
                    (try Data(contentsOf: files.appendingPathComponent("Report.pdf"))) == Data("the first report".utf8),
                    "Undo could not put the trashed PDF back: " + (store.errorMessage ?? ""))
        await store.scanFolder()
        try require(store.documents.count == 3 && store.visibleDocuments.count == 3 && report.sha256 == digest &&
                    added.relativePath == "Report 2.pdf" && lower.relativePath == "report 3.pdf",
                    "A scan after Undo changed the records")

        // The same PDF shared again after it was trashed is known by its contents: its record comes back
        // with what the user wrote, under a name no other record holds.
        try require(await store.moveFileToTrash(report), "A second move to the Trash failed: " + (store.errorMessage ?? ""))
        try write("the first report", to: incoming.appendingPathComponent("Again.pdf"))
        let again = await store.addPDF(from: incoming.appendingPathComponent("Again.pdf"), suggestedName: "Report")
        try require(again === report && report.relativePath == "Report 4.pdf" && !report.isMissing &&
                    report.title == "My report" && report.context == "Quarterly" && report.sha256 == digest &&
                    store.documents.count == 3,
                    "The same PDF shared again after it was trashed did not get its record back: " + (again?.relativePath ?? "nil"))
        try require(try inFolder() == ["Report 2.pdf", "Report 4.pdf", "report 3.pdf"],
                    "Sharing a trashed PDF again replaced a file or left a temporary one: \(try inFolder())")
        print("PASS: a PDF added under the name of one moved to the Trash, in any capitals, gets a free name and a record of its own; the trashed PDF keeps its record, Undo puts it back, and the same PDF shared again gets its record back")
    }

    private static func batchLookupFollowsEdits(_ area: URL) async throws {
        let files = area.appendingPathComponent("Existing"), incoming = area.appendingPathComponent("Incoming")
        let duplicate = incoming.appendingPathComponent("Copy.pdf"), fresh = incoming.appendingPathComponent("New.pdf")
        try write("already here", to: files.appendingPathComponent("First.pdf"))
        try write("already here", to: duplicate)
        try write("new content", to: fresh)
        let gate = HashGate(folderName: "Existing")
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "Could not scan the batch fixture")
        guard let first = store.documents.first else { throw Failure(description: "No PDF to match") }
        let kept = try PDFFileObservation(relativePath: first.relativePath, sha256: first.sha256, byteCount: first.byteCount)
        gate.hold("First.pdf")
        let adding = Task { await store.addPDFs(from: [duplicate, fresh])?.relativePath }
        try await eventually("The batch never verified the existing PDF") { gate.isHolding }
        try require(store.batchLookupBuildCount == 1, "The batch had no initial lookup")
        // Another scan saw a file briefly. Its missing record now reserves
        // the name even though no such file exists on disk.
        let seen = try PDFFileObservation(relativePath: "NEW.pdf", sha256: String(repeating: "a", count: 64), byteCount: 3)
        store.reconcile(observed: [kept, seen], scanIsComplete: true)
        store.reconcile(observed: [kept], scanIsComplete: true)
        gate.release()
        let result = await adding.value
        try require(result == "New 2.pdf" && store.batchLookupBuildCount == 3 &&
                    store.documents.contains(where: { $0.relativePath == "NEW.pdf" && $0.isMissing }) &&
                    (try FileManager.default.contentsOfDirectory(atPath: files.path)).sorted() == ["First.pdf", "New 2.pdf"],
                    "The batch reused a stale name reservation or rebuilt for every input")
        print("PASS: a batch reads each catalog revision once and respects names reserved during duplicate verification")
    }

    /// PDFs added together, as Add PDFs… and a drop on the Mac add them, are copied after one
    /// scan of the folder and get their records from one more, not from two scans each. Two with
    /// the same contents are copied once, no file is replaced, and the last one is the one opened.
    private static func pdfsAddedTogetherScanTheFolderTwice(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), incoming = area.appendingPathComponent("Incoming")
        let papers = (1...20).map { String(format: "Paper %02d.pdf", $0) }
        for (index, name) in papers.enumerated() { try write("paper number \(index + 1)", to: files.appendingPathComponent(name)) }
        let gate = HashGate(folderName: files.lastPathComponent)
        // A check that fails must not leave a hash held.
        defer { gate.release() }
        let trashFolder = area.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        services.trash = { url in
            let trashed = trashFolder.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: trashed)
            return trashed
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services,
                                        maximumPDFBytes: 64)
        try require(await store.connectFolder(files) && store.documents.count == 20, "The 20 PDFs were not scanned")
        func inFolder() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() }
        func record(_ path: String) -> PDFRecord? { store.documents.first { $0.relativePath == path } }
        func chosen(_ paths: [String]) -> [URL] { paths.map { incoming.appendingPathComponent($0) } }
        var scans = 0
        store.onScan = { scans += 1 }

        // Five new PDFs, the second and the fourth with the same contents. The first has the name
        // of a PDF in the folder, and the third the name of the second.
        try write("a new paper with an old paper's name", to: incoming.appendingPathComponent("One/Paper 03.pdf"))
        try write("notes on the papers", to: incoming.appendingPathComponent("One/Notes.pdf"))
        try write("other notes under the same name", to: incoming.appendingPathComponent("Two/Notes.pdf"))
        try write("notes on the papers", to: incoming.appendingPathComponent("Two/Copy of Notes.pdf"))
        try write("the last PDF chosen", to: incoming.appendingPathComponent("One/Last.pdf"))
        let last = await store.addPDFs(from: chosen(["One/Paper 03.pdf", "One/Notes.pdf", "Two/Notes.pdf",
                                                     "Two/Copy of Notes.pdf", "One/Last.pdf"]))
        try require(scans <= 2, "Adding five PDFs together scanned the whole folder \(scans) times")
        try require(store.batchLookupBuildCount == 2, "The batch repeated its catalog lookup for unchanged records")
        let added = ["Last.pdf", "Notes 2.pdf", "Notes.pdf", "Paper 03 2.pdf"]
        try require(try inFolder() == (papers + added).sorted(),
                    "Adding five PDFs, two of them the same, did not copy four under unused names: \(try inFolder())")
        for (index, name) in papers.enumerated() {
            try require(try Data(contentsOf: files.appendingPathComponent(name)) == Data("paper number \(index + 1)".utf8),
                        "Adding PDFs together replaced " + name)
        }
        try require(store.documents.count == 24 && added.allSatisfy { record($0).map { !$0.isMissing } == true },
                    "The four PDFs copied together did not get four records: \(store.documents.map(\.relativePath).sorted())")
        try require(last != nil && last === record("Last.pdf") && store.errorMessage == nil,
                    "The last PDF added is not the one to open: " + (last?.relativePath ?? "nil") + " " + (store.errorMessage ?? ""))

        // PDFs the library already has, one from the folder and one added above, are not copied again,
        // and a call that copies nothing does not scan the folder a second time.
        let afterFirst = try inFolder()
        scans = 0
        try write("paper number 7", to: incoming.appendingPathComponent("Three/Paper 07 again.pdf"))
        let known = await store.addPDFs(from: chosen(["Three/Paper 07 again.pdf", "Two/Copy of Notes.pdf"]))
        try require(store.batchLookupBuildCount == 3, "A duplicates-only batch read the catalog more than once")
        try require(known != nil && known === record("Notes.pdf") && scans == 1 && store.documents.count == 24 &&
                    (try inFolder()) == afterFirst && store.errorMessage == nil,
                    "PDFs the library has were copied again, or the folder was scanned \(scans) times: \(try inFolder())")

        // A PDF too large to add is named in the message, and the one beside it is still added.
        try write(String(repeating: "x", count: 65), to: incoming.appendingPathComponent("Three/Big.pdf"))
        try write("added beside one too large", to: incoming.appendingPathComponent("Three/Small.pdf"))
        let small = await store.addPDFs(from: chosen(["Three/Big.pdf", "Three/Small.pdf"]))
        try require(small != nil && small === record("Small.pdf") && store.errorMessage?.contains("Big.pdf") == true &&
                    (try inFolder()) == (afterFirst + ["Small.pdf"]).sorted(),
                    "A PDF too large to add stopped the others or was not named: " + (store.errorMessage ?? "nil"))
        store.errorMessage = nil

        // A PDF named like one moved to the Trash gets an unused name and a record of its own,
        // and the trashed PDF keeps its record and its name.
        guard let trashed = record("Paper 10.pdf") else { throw Failure(description: "Paper 10.pdf has no record") }
        try require(await store.moveFileToTrash(trashed) && trashed.isMissing,
                    "Moving a PDF to the Trash failed: " + (store.errorMessage ?? ""))
        try write("a different paper with a trashed paper's name", to: incoming.appendingPathComponent("Three/Paper 10.pdf"))
        let renamed = await store.addPDFs(from: chosen(["Three/Paper 10.pdf"]))
        try require(renamed != nil && renamed !== trashed && renamed === record("Paper 10 2.pdf") &&
                    trashed.relativePath == "Paper 10.pdf" && trashed.isMissing && store.documents.count == 26 &&
                    !(try inFolder()).contains("Paper 10.pdf") && store.errorMessage == nil,
                    "A PDF added with a trashed PDF's name took that name or its record: " + (renamed?.relativePath ?? "nil"))

        // Cancelled while the scan before the copies is held: nothing is copied or reported,
        // and the scan still records the PDF it was reading.
        try write("put in the folder while the app was away", to: files.appendingPathComponent("Arrived.pdf"))
        try write("chosen and then called off", to: incoming.appendingPathComponent("Three/Early.pdf"))
        let beforeEarly = try inFolder()
        gate.hold("Arrived.pdf")
        let early = Task { await store.addPDFs(from: chosen(["Three/Early.pdf"]))?.id }
        try await eventually("The scan before the copies did not read the new PDF") { gate.isHolding }
        early.cancel()
        gate.release()
        try await eventually("The scan did not finish after its add was cancelled") { !store.isScanningFolder }
        try require(await early.value == nil && store.errorMessage == nil,
                    "An add cancelled before its copies returned a PDF or an error: " + (store.errorMessage ?? ""))
        try require(try inFolder() == beforeEarly && record("Arrived.pdf") != nil,
                    "An add cancelled before its copies copied a PDF, or its scan recorded nothing: \(try inFolder())")

        // Cancelled while a PDF the library has is checked: the new PDF after it is not copied.
        try write("paper number 5", to: incoming.appendingPathComponent("Three/Paper 05 again.pdf"))
        try write("chosen after a PDF the library has", to: incoming.appendingPathComponent("Three/Late.pdf"))
        let beforeLate = try inFolder()
        gate.hold("Paper 05.pdf")
        let late = Task { await store.addPDFs(from: chosen(["Three/Paper 05 again.pdf", "Three/Late.pdf"]))?.id }
        try await eventually("The PDF the library has was not checked") { gate.isHolding }
        try require(!store.isScanningFolder, "The PDF the library has was read by a scan, not by the check")
        late.cancel()
        gate.release()
        try require(await late.value == nil && store.errorMessage == nil,
                    "An add cancelled between its PDFs returned a PDF or an error: " + (store.errorMessage ?? ""))
        try require(try inFolder() == beforeLate && store.documents.count == 27,
                    "An add cancelled between its PDFs still copied the next one: \(try inFolder())")
        print("PASS: PDFs added together scan the folder once before the copies and once after; two with the same contents are copied once, no file is replaced and no name a record holds is taken, a PDF the library has is not copied, one too large is named, the last is the one to open, and a cancelled add copies nothing")
    }

    private static func waitForUndo(_ finished: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !finished() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(finished(), "An asynchronous file Undo never finished")
    }

    private static func fileUndoStaysWithItsFolder(_ area: URL) async throws {
        let a = area.appendingPathComponent("A"), b = area.appendingPathComponent("B")
        let trash = area.appendingPathComponent("Trash")
        let fm = FileManager.default
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        try write("original", to: a.appendingPathComponent("Report.pdf"))
        try write("other", to: a.appendingPathComponent("Other.pdf"))
        var services = PDFFolderFileServices.system
        services.trash = { source in
            let target = trash.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: target)
            return target
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(a), "Failed to connect A")
        guard let report = store.documents.first(where: { $0.filename == "Report.pdf" }),
              let other = store.documents.first(where: { $0.filename == "Other.pdf" }) else {
            throw Failure(description: "Missing Undo fixtures")
        }

        let first = UndoManager(), second = UndoManager()
        // Close each window's group explicitly. This harness has no AppKit event loop.
        first.groupsByEvent = false
        second.groupsByEvent = false
        store.undoManager = first
        first.beginUndoGrouping()
        try require(await store.moveFileToTrash(report), "Trash failed")
        first.endUndoGrouping()
        store.undoManager = second
        second.beginUndoGrouping()
        try require(await store.renameFile(of: other, to: "Renamed"), "Rename failed")
        second.endUndoGrouping()
        try require(first.canUndo && second.canUndo, "A window failed to register its file action")
        try require(await store.connectFolder(b), "Failed to switch to B")
        try require(!first.canUndo && !second.canUndo, "A file Undo survived the switch to B")
        // A top-level file could be put back into B without having to create a subfolder.
        let trashed = trash.appendingPathComponent("Report.pdf")
        try require(try fm.contentsOfDirectory(atPath: b.path).isEmpty && Data(contentsOf: trashed) == Data("original".utf8),
                    "An old Restore crossed into the new folder")

        try require(await store.connectFolder(a), "Failed to reconnect A")
        second.beginUndoGrouping()
        try require(await store.renameFile(of: other, to: "Newest"), "Second rename failed")
        second.endUndoGrouping()
        try write("unrelated", to: b.appendingPathComponent("Newest.pdf"))
        store.undoManager = first
        try require(await store.connectFolder(b), "Failed to open B with a same-path replacement")
        try require(!second.canUndo && other.relativePath == "Newest.pdf" && !other.isMissing &&
                    (try Data(contentsOf: b.appendingPathComponent("Newest.pdf"))) == Data("unrelated".utf8),
                    "A stale Rename could act on a different PDF in B")

        // Within one folder, a replacement can arrive after registration and before the next scan.
        first.groupsByEvent = true
        try require(await store.renameFile(of: other, to: "Changed"), "Rename in B failed")
        let changed = b.appendingPathComponent("Changed.pdf")
        try Data("replacement".utf8).write(to: changed, options: .atomic)
        store.errorMessage = nil
        first.undo()
        try await waitForUndo { store.errorMessage != nil || other.relativePath != "Changed.pdf" }
        try require(try Data(contentsOf: changed) == Data("replacement".utf8) && other.relativePath == "Changed.pdf",
                    "Undo renamed a replacement that was never selected")
        await store.scanFolder()
        try require(await store.renameFile(of: other, to: "Final"), "Same-folder rename failed")
        first.undo()
        try await waitForUndo { other.relativePath == "Changed.pdf" }
        try require(try Data(contentsOf: changed) == Data("replacement".utf8), "Same-folder Rename Undo failed")

        // Even a request already handed to the folder must fail closed when the selection changes.
        let scan = try await store.folder.scan(known: [])
        guard let expected = fingerprints(store).first(where: { $0.relativePath == "Changed.pdf" }),
              let ticket = try await store.folder.trash(expected, folderID: scan.folderID) else {
            throw Failure(description: "No proof of the trashed file")
        }
        try require(await store.connectFolder(a), "Failed to return to A")
        do {
            try await store.folder.putBack(ticket)
            throw Failure(description: "The folder accepted a Restore prepared for another selection")
        } catch PDFFolder.FolderError.staleUndo { }
        try require(!fm.fileExists(atPath: a.appendingPathComponent("Changed.pdf").path) &&
                    fm.fileExists(atPath: trash.appendingPathComponent("Changed.pdf").path),
                    "A stale Restore moved the file out of Trash")

        // A change of folder clears file actions, while the library's Hide action still works.
        first.removeAllActions()
        try require(store.hide(other) && first.canUndo, "Hide registered no action")
        await store.disconnectFolder()
        try require(first.canUndo, "Disconnect removed an unrelated Hide")
        first.undo()
        try require(!other.isHidden, "Hide stopped working across a folder change")
        print("PASS: file Undo expires in every window, refuses replacements and preserves Hide and same-folder Rename")
    }

    private static func disconnectClearsOnlyPrivateEntries(_ area: URL) async throws {
        let manager = FileManager.default
        let library = area.appendingPathComponent("Library"), files = area.appendingPathComponent("Chosen")
        let bookmark = library.appendingPathComponent("Folder.json"), proofs = library.appendingPathComponent("FolderProofs.json")
        let original = area.appendingPathComponent("Original")
        let pdf = files.appendingPathComponent("Paper.pdf")
        try write("paper", to: pdf)
        let store = try PDFLibraryStore(storageDirectory: library)
        try require(await store.connectFolder(files), "Could not choose the test folder")
        guard let paper = store.documents.first else { throw Failure(description: "Missing paper") }
        try require(store.update(paper, title: "Saved", context: "Notes", tags: [], collectionIDs: []), "No saved title")
        let lease = try await store.folder.folderLease()
        let savedProofs = try Data(contentsOf: proofs)
        try manager.moveItem(at: bookmark, to: original)
        let nested = bookmark.appendingPathComponent("Nested/Keep.pdf")
        try write("unrelated", to: nested)
        await store.disconnectFolder()
        try require(store.folderError != nil && store.folderName == "Chosen", "Reported a failed disconnect as successful")
        try require(try await store.folder.folderLease() === lease, "A failed disconnect discarded the active choice")
        try require(try Data(contentsOf: nested) == Data("unrelated".utf8) && Data(contentsOf: proofs) == savedProofs,
                    "A failed disconnect deleted an unexpected directory or the previous proofs")
        try manager.moveItem(at: bookmark, to: area.appendingPathComponent("Preserved"))
        try manager.moveItem(at: original, to: bookmark)
        await store.disconnectFolder()
        try require(store.needsFolderChoice && !manager.fileExists(atPath: bookmark.path) && !manager.fileExists(atPath: proofs.path),
                    "Retry did not clear the saved bookmark and proofs")
        let protected = proofs.appendingPathComponent("Nested/Keep.pdf")
        try write("cache neighbor", to: protected)
        try require(await store.connectFolder(files), "A directory at the cache name prevented a choice")
        await store.disconnectFolder()
        try require(try Data(contentsOf: protected) == Data("cache neighbor".utf8) && Data(contentsOf: pdf) == Data("paper".utf8),
                    "Choosing or disconnecting recursively removed a cache directory or changed the PDF")
        try require(store.needsFolderChoice && store.document(paper.id)?.title == "Saved" && paper.context == "Notes",
                    "A disconnect discarded personal fields")

        // Use a standalone actor so moving the support folder cannot disturb
        // an open database. Neither a link nor another real folder can take over.
        let support = area.appendingPathComponent("Support"), moved = area.appendingPathComponent("Moved")
        let folder = PDFFolder(supportDirectory: support)
        try await folder.choose(files)
        try manager.moveItem(at: support, to: moved)
        let other = area.appendingPathComponent("Other")
        let target = other.appendingPathComponent("Folder.json")
        try write("unrelated", to: target)
        for isLink in [true, false] {
            if isLink { try manager.createSymbolicLink(at: support, withDestinationURL: other) }
            else { try manager.moveItem(at: other, to: support) }
            do {
                try await folder.disconnect()
                throw Failure(description: "Disconnect used a substituted parent")
            } catch is POSIXError {}
            if isLink { try manager.removeItem(at: support) }
            else { try manager.moveItem(at: support, to: other) }
            try require(try Data(contentsOf: target) == Data("unrelated".utf8), "Removed an unrelated bookmark")
        }
        try manager.moveItem(at: moved, to: support)
        try await folder.disconnect()
        try await folder.disconnect()
        try require(try await folder.selection() == nil, "Restored support directory could not be disconnected")
        print("PASS: disconnect removes only private entries, retains failed choices and allows a clean retry")
    }

    private static func disconnectedLibraryNeedsAFolder(_ area: URL) async throws {
        let files = area.appendingPathComponent("Kept PDFs")
        try write("kept paper", to: files.appendingPathComponent("Kept.pdf"))
        try write("another kept paper", to: files.appendingPathComponent("Sub/Other.pdf"))
        let before = try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted()

        let empty = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Empty"))
        await empty.scanFolder()
        try require(!empty.needsFolderChoice, "A new empty library said it needs a folder instead of welcoming")

        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(!store.needsFolderChoice, "A library with no records said it needs a folder")
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        await store.scanFolder()
        try require(!store.needsFolderChoice, "A library with its folder chosen said it needs a folder")
        guard let kept = store.documents.first(where: { $0.relativePath == "Kept.pdf" }) else {
            throw Failure(description: "Kept.pdf missing")
        }
        try require(store.update(kept, title: "My kept paper", context: "Keep this", tags: ["kept"], collectionIDs: []),
                    "The kept paper could not be edited")
        func records() -> [String] {
            store.documents.map { "\($0.id)|\($0.relativePath)|\($0.title)|\($0.context)|\($0.tags)|\($0.isMissing)" }.sorted()
        }
        let saved = records()

        await store.disconnectFolder()
        try require(store.needsFolderChoice, "A library whose folder was disconnected did not say it needs a folder")
        await store.scanFolder()
        try require(store.needsFolderChoice, "A scan without a folder stopped saying the library needs a folder")
        try require(records() == saved,
                    "Disconnecting the folder changed the records")
        do {
            _ = try await store.folder.open(relativePath: "Kept.pdf")
            throw Failure(description: "A PDF opened with no folder chosen")
        } catch PDFFolder.FolderError.notChosen {}

        try require(await store.connectFolder(files), "The folder could not be chosen again: " + (store.folderError ?? ""))
        try require(!store.needsFolderChoice && store.folderName == "Kept PDFs", "Choosing the folder again still said it needs a folder")
        try require(records() == saved,
                    "Choosing the folder again changed the records")
        try require(try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted() == before,
                    "Disconnecting or reconnecting changed the user's folder")
        print("PASS: a library whose folder was disconnected says it needs a folder, keeps its records, and stops once a folder is chosen")
    }

    private static func changedImportSource(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), source = area.appendingPathComponent("Sample.pdf")
        let other = area.appendingPathComponent("Other.pdf")
        try write("original", to: source)
        try write("another", to: other)
        try write("untouched", to: files.appendingPathComponent("Existing.pdf"))
        let replace = Flag()
        var services = PDFFolderFileServices.system
        services.coordinateWriting = { _, publish in
            if replace.isSet {
                replace.set(false)
                try? Data("replaced".utf8).write(to: source, options: .atomic)
            }
            publish()
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "Cannot open the changed-source fixture")
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() }
        replace.set(true)
        var recorded = false
        let result = await store.addPDFReportingOutcome(from: source, suggestedName: "Sample", context: "Note",
                                                       onCopied: { _, _, _ in recorded = true })
        guard case .notCopied = result else { throw Failure(description: "Published a replacement under the old hash") }
        try require(try !recorded && names() == ["Existing.pdf"] && store.documents.count == 1 &&
                    store.errorMessage == PDFFolder.FolderError.sourceChanged.localizedDescription,
                    "A changed single import left a file, receipt or record, or gave no explanation")

        try write("original", to: source)
        replace.set(true)
        store.errorMessage = nil
        let last = await store.addPDFs(from: [source, other])
        try require(try last?.relativePath == "Other.pdf" && names() == ["Existing.pdf", "Other.pdf"] &&
                    store.errorMessage == PDFFolder.FolderError.sourceChanged.localizedDescription,
                    "A changed batch import was published or stopped the next PDF")
        store.errorMessage = nil
        let retry = await store.addPDF(from: source, suggestedName: "Sample", context: "Note")
        try require(try retry?.context == "Note" && names() == ["Existing.pdf", "Other.pdf", "Sample.pdf"] &&
                    Data(contentsOf: files.appendingPathComponent("Sample.pdf")) == Data("replaced".utf8) &&
                    Data(contentsOf: files.appendingPathComponent("Existing.pdf")) == Data("untouched".utf8),
                    "Retry did not keep the latest bytes, note and original files")
        print("PASS: single and batch adds refuse equal-length source replacements and a fresh retry saves the new revision")
    }

    private static func directImportLimits(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let small = area.appendingPathComponent("Exact.pdf"), large = area.appendingPathComponent("Over.pdf")
        let growing = area.appendingPathComponent("Growing.pdf")
        try write("12345678", to: small)
        try write("123456789", to: large)
        try write("abcdefgh", to: growing)
        let log = HashLog()
        var services = PDFFolderFileServices.system
        let hash = services.sha256
        services.sha256 = { url in
            log.note(url)
            if url.lastPathComponent == "Delayed.pdf" { throw CocoaError(.fileReadUnknown) }
            return try hash(url)
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"),
                                        fileServices: services, maximumPDFBytes: 8)
        try require(await store.connectFolder(files), "Open the import folder")
        for attempt in 1...2 {
            let refused = await store.addPDF(from: large, suggestedName: "Over")
            try require(refused == nil && store.errorMessage?.contains("Over.pdf") == true &&
                        store.errorMessage?.contains("8 bytes") == true, "No size message for attempt \(attempt)")
            let added = await store.addPDF(from: small, suggestedName: "Exact")
            try require(added?.relativePath == "Exact.pdf", "An exact-limit PDF did not open")
        }
        try require(log.count { $0.hasSuffix("/Over.pdf") } == 0, "An oversized direct import was hashed")
        let lease = try await store.folder.open(relativePath: "Exact.pdf")
        try require(try Data(contentsOf: lease.url) == Data("12345678".utf8), "Exact PDF changed")
        services.coordinateWriting = { _, publish in
            try? Data("abcdefghi".utf8).write(to: growing)
            publish()
        }
        let folder = PDFFolder(supportDirectory: area, services: services, maximumPDFBytes: 8)
        try await folder.choose(files)
        do {
            let identified = try await folder.identify(growing)
            let destination = try await folder.folderLease()
            _ = try await folder.add(from: identified, to: destination, suggestedName: "Growing", heldNames: [])
            throw Failure(description: "Published a PDF that grew during copy")
        } catch PDFFolder.FolderError.tooLarge(8) {}
        try require(try FileManager.default.contentsOfDirectory(atPath: files.path) == ["Exact.pdf"],
                    "Rejected import left a copy or a staging file")
        let delayed = area.appendingPathComponent("Source.pdf")
        try write("delayed", to: delayed)
        let pending = await store.addPDF(from: delayed, suggestedName: "Delayed")
        try require(pending == nil && store.errorMessage?.contains("Delayed.pdf") == true &&
                    store.errorMessage?.contains("next scan") == true && store.errorMessage?.contains("shared") == false &&
                    FileManager.default.fileExists(atPath: files.appendingPathComponent("Delayed.pdf").path),
                    "The direct copy incorrectly promised a shared inbox retry")
    }

    private static func coversFollowContents(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), cache = area.appendingPathComponent("Cache")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let first = files.appendingPathComponent("First.pdf"), copy = files.appendingPathComponent("Copy.pdf")
        func make(_ url: URL, wide: Bool) throws {
            var box = CGRect(x: 0, y: 0, width: wide ? 400 : 200, height: wide ? 200 : 400)
            guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
                throw Failure(description: "Could not create the synthetic cover")
            }
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(gray: wide ? 0.8 : 0.2, alpha: 1))
            context.fill(box)
            context.endPDFPage()
            context.closePDF()
        }
        try make(first, wide: false)
        try FileManager.default.copyItem(at: first, to: copy)
        let cloud = ProviderState(notDownloaded: ["Cloud.pdf"])
        try FileManager.default.copyItem(at: first, to: files.appendingPathComponent("Cloud.pdf"))
        var services = PDFFolderFileServices.system
        services.isDownloaded = { cloud.isDownloaded($0) }
        services.requestDownload = { cloud.request($0) }
        let folder = PDFFolder(supportDirectory: area, services: services)
        try await folder.choose(files)
        let hash = try await folder.digest(of: first)
        let jpeg = cache.appendingPathComponent(hash + ".jpg")
        try make(first, wide: true)
        let covers = SheafCoverStore(directory: cache)
        await covers.prepare([(hash, "Cloud.pdf"), (hash, "First.pdf")], in: folder)
        try require(cloud.requested.isEmpty, "Cover preparation requested a download")
        try require(!FileManager.default.fileExists(atPath: jpeg.path), "Preparation published a mismatched JPEG")
        let stale = await covers.cover(sha256: hash, relativePath: "First.pdf", in: folder)
        try require(stale == nil && covers.remembered(hash) == nil && !FileManager.default.fileExists(atPath: jpeg.path),
                    "The replacement supplied the original's cover")
        guard let portrait = await covers.cover(sha256: hash, relativePath: "Copy.pdf", in: folder) else {
            throw Failure(description: "The matching copy could not retry a stale cover")
        }
        try require(portrait.height > portrait.width && FileManager.default.fileExists(atPath: jpeg.path), "Incorrect cover")
        let reopened = SheafCoverStore(directory: cache)
        let saved = await reopened.cover(sha256: hash, relativePath: "Gone.pdf", in: folder)
        try require(saved?.height == portrait.height, "The verified JPEG was not reusable")

        try await cachedCoversStayInTheirFolder(area, folder: folder, digest: hash, source: "Copy.pdf",
                                                 valid: Data(contentsOf: jpeg))
        try await overlappingCoverRequests(folder, digest: hash, copy: copy, portrait: portrait)
        let replacement = try Data(contentsOf: first)
        for unreadable in [false, true] {
            let path = files.appendingPathComponent("Changing.pdf")
            try Data(contentsOf: copy).write(to: path, options: .atomic)
            let raceCache = area.appendingPathComponent("Race-\(unreadable)")
            let race = SheafCoverStore(directory: raceCache) { url in
                if url.lastPathComponent == "Changing.pdf" {
                    try? replacement.write(to: url, options: .atomic)
                    if unreadable { return nil }
                }
                return portrait
            }
            let old = await race.cover(sha256: hash, relativePath: "Changing.pdf", in: folder)
            try require(old == nil && race.remembered(hash) == nil &&
                        !FileManager.default.fileExists(atPath: raceCache.appendingPathComponent(hash + ".jpg").path),
                        "The file changed while drawing but the old request published")
            try require(await race.cover(sha256: hash, relativePath: "Copy.pdf", in: folder) != nil,
                        "An obsolete failure prevented retry")
        }
    }

    private static func overlappingCoverRequests(_ folder: PDFFolder, digest: String, copy: URL,
                                                 portrait: CGImage) async throws {
        enum Outcome { case changed, unchanged, unreadable }
        let path = copy.deletingLastPathComponent().appendingPathComponent("Drawing.pdf")
        let original = try Data(contentsOf: copy)
        for outcome in [Outcome.changed, .unchanged, .unreadable] {
            for size in [SheafCoverStore.Size.full, .row] {
                try original.write(to: path, options: .atomic)
                let draws = Mutex<[String]>([])
                let resume = AsyncStream<Void>.makeStream()
                defer { resume.continuation.finish() }
                let covers = SheafCoverStore(directory: nil) { url in
                    draws.withLock { $0.append(url.lastPathComponent) }
                    if url.lastPathComponent == path.lastPathComponent { for await _ in resume.stream {} }
                    return outcome == .unreadable ? nil : portrait
                }
                let first = await covers.beginCover(digest, at: path.lastPathComponent, in: folder, size: .full)
                try await eventually("The first cover draw did not start") { draws.withLock { !$0.isEmpty } }
                let second = await covers.beginCover(digest, at: copy.lastPathComponent, in: folder, size: size)
                if outcome == .changed { try Data("replaced".utf8).write(to: path, options: .atomic) }
                resume.continuation.finish()
                let earlier = await first.value, later = await second.value
                try require((earlier != nil) == (outcome == .unchanged), "The first copy supplied the wrong cover")
                if outcome == .unreadable {
                    try require(later == nil, "Verified unreadability was not shared")
                } else {
                    try require(later?.height == (size == .row ? 160 : 480), "The readable copy lost its cover")
                }
                let expected = outcome == .changed ? [path.lastPathComponent, copy.lastPathComponent] : [path.lastPathComponent]
                try require(draws.withLock { $0 } == expected, "Unexpected draw count for \(outcome), \(size)")
            }
        }
        print("PASS: overlapping duplicate covers share verified results and retry a different copy after a file change")
    }

    private static func cachedCoversStayInTheirFolder(_ area: URL, folder: PDFFolder, digest: String,
                                                       source: String, valid: Data) async throws {
        let manager = FileManager.default
        let cache = area.appendingPathComponent("PictureCache")
        let file = cache.appendingPathComponent(digest + ".jpg")
        let store = SheafCoverStore(directory: cache)
        func encoded(_ type: UTType, width: Int) throws -> Data {
            let data = NSMutableData()
            guard let context = CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let image = context.makeImage(),
                  let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
                throw Failure(description: "Cannot make a synthetic cache entry")
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { throw Failure(description: "Cannot encode test image") }
            return data as Data
        }
        for invalid in [try encoded(.jpeg, width: 481), try encoded(.png, width: 32),
                        valid + Data(count: 2 << 20), Data("damaged".utf8)] {
            try invalid.write(to: file)
            for size in [SheafCoverStore.Size.row, .full] {
                try require(await store.savedCover(sha256: digest, size: size) == nil, "Invalid cache entry was displayed")
            }
        }
        try require(await store.cover(sha256: digest, relativePath: source, in: folder) != nil, "Redraw failed")
        await store.releaseMemory()
        try require(await store.savedCover(sha256: digest)?.height == 480, "Damaged cache entry was not repaired")
        await store.releaseMemory()
        try manager.removeItem(at: file)
        let other = area.appendingPathComponent("Unrelated.jpg")
        for symbolic in [true, false] {
            try valid.write(to: other)
            if symbolic { try manager.createSymbolicLink(at: file, withDestinationURL: other) }
            else { try manager.linkItem(at: other, to: file) }
            try require(await store.savedCover(sha256: digest) == nil, "A linked image was read")
            let marker = Data("unrelated".utf8)
            try marker.write(to: other)
            try require(await store.cover(sha256: digest, relativePath: source, in: folder) != nil, "A link prevented drawing")
            await store.releaseMemory()
            for url in [file, other] {
                try require(try Data(contentsOf: url) == marker, "Saving a picture changed a linked entry")
            }
            try manager.removeItem(at: file)
        }
        try require(try manager.contentsOfDirectory(atPath: cache.path).isEmpty, "An unfinished picture was left behind")

        try manager.moveItem(at: cache, to: area.appendingPathComponent("OriginalPictureCache"))
        try manager.createDirectory(at: cache, withIntermediateDirectories: false)
        try valid.write(to: file)
        try require(await store.savedCover(sha256: digest) == nil, "A replacement folder supplied a cover")
        try manager.removeItem(at: file)
        await store.prepare([(digest, source)], in: folder)
        try require(await store.cover(sha256: digest, relativePath: source, in: folder) != nil, "In-memory drawing failed")
        try require(try manager.contentsOfDirectory(atPath: cache.path).isEmpty, "A replacement folder received a cover")
        print("PASS: cover caching rejects links, swapped folders and oversized images and repairs damaged JPEGs")
    }

    private static func leftoverPlaceholdersYieldToFiles(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        let cloud = files.appendingPathComponent("Cloud.pdf")
        let markers = [".Cloud.pdf.icloud", ".!First.pdf.icloud", "Other/.Cloud.pdf.icloud"]
        for name in markers { try write("marker", to: files.appendingPathComponent(name)) }
        try write("here", to: cloud)
        try write("before its marker", to: files.appendingPathComponent("!First.pdf"))
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files), "Could not connect to the marker fixture")
        try require(store.documents.map(\.relativePath).sorted() == ["!First.pdf", "Cloud.pdf"]
                    && store.waitingPaths == ["Other/Cloud.pdf"], "A marker hid a PDF or another folder's marker")
        guard let record = store.documents.first(where: { $0.relativePath == "Cloud.pdf" }) else {
            throw Failure(description: "The local PDF was not added")
        }
        let scan = try await store.folder.scan(known: fingerprints(store))
        try require(scan.isComplete && scan.issues.isEmpty && scan.hashedFiles == 0 &&
                    scan.observations.map(\.relativePath) == ["!First.pdf", "Cloud.pdf", "Other/Cloud.pdf"],
                    "A marker duplicated a path or prevented proof reuse")
        let digest = record.sha256
        try write("new edition", to: cloud)
        await store.scanFolder()
        try require(store.documents.contains { $0 === record } && record.sha256 != digest && record.byteCount == 11
                    && store.waitingPaths == ["Other/Cloud.pdf"], "A marker hid the revision of a local PDF")
        for name in markers {
            try require(try Data(contentsOf: files.appendingPathComponent(name)) == Data("marker".utf8),
                        "Scanning altered a placeholder")
        }
        try require(try Data(contentsOf: cloud) == Data("new edition".utf8), "Scanning altered the PDF")
        let reserved = files.appendingPathComponent(".Away.pdf.icloud")
        try write("awaiting download", to: reserved)
        try require(!(await store.renameFile(of: record, to: "Away")) &&
                    store.errorMessage == PDFFolder.FolderError.nameTaken.localizedDescription,
                    "Rename used a placeholder's filename")
        let source = area.appendingPathComponent("Incoming.pdf")
        try write("new original", to: source)
        let copy = await store.addPDF(from: source, suggestedName: "Away")
        try require(copy?.relativePath == "Away 2.pdf" && (try Data(contentsOf: reserved)) == Data("awaiting download".utf8),
                    "A copy used a placeholder's filename")
        let moved = area.appendingPathComponent("Moved.pdf")
        try FileManager.default.moveItem(at: files.appendingPathComponent("Away 2.pdf"), to: moved)
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent(".Away 2.pdf.icloud"),
                                                   withDestinationURL: moved)
        await store.scanFolder()
        try require(copy?.isMissing == false && store.folderIssues.map(\.relativePath) == ["Away 2.pdf"] &&
                    !store.waitingPaths.contains("Away 2.pdf"),
                    "An unverified marker established a missing file or offered a download")
        print("PASS: local files take precedence over legacy markers in either order and keep their identity")
    }

    private static func folderStateStaysInItsLibrary(_ area: URL) async throws {
        let manager = FileManager.default
        let library = area.appendingPathComponent("Library"), moved = area.appendingPathComponent("Moved")
        let alternate = area.appendingPathComponent("Alternate"), files = area.appendingPathComponent("Chosen")
        let other = area.appendingPathComponent("Other")
        try write("paper", to: files.appendingPathComponent("Paper.pdf"))
        try write("different", to: other.appendingPathComponent("Other.pdf"))
        try await PDFFolder(supportDirectory: alternate).choose(other)
        let unrelated = alternate.appendingPathComponent("FolderProofs.json")
        try write("keep this", to: unrelated)

        let gate = HashGate(folderName: "Chosen")
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        let writer = PDFFolder(supportDirectory: library, services: services)
        try await writer.choose(files)
        let reader = PDFFolder(supportDirectory: library)
        gate.hold("Paper.pdf")
        let task = Task { try await writer.scan(known: []) }
        try await eventually("Scan did not reach the pending proof") { gate.isHolding }
        try manager.moveItem(at: library, to: moved)
        try manager.moveItem(at: alternate, to: library)
        gate.release()
        let result = try await task.value
        guard let file = result.observations.first, let digest = file.sha256 else {
            throw Failure(description: "A cache write failure lost a good scan")
        }
        do {
            _ = try await reader.folderLease()
            throw Failure(description: "Resolved another library's bookmark")
        } catch PDFFolder.FolderError.invalidConfiguration {}
        try manager.moveItem(at: library, to: alternate)
        try manager.moveItem(at: moved, to: library)
        try require(try Data(contentsOf: unrelated) == Data("keep this".utf8), "A late proof write left its library")
        let known = [PDFFolder.Fingerprint(relativePath: file.relativePath, sha256: digest,
                                           byteCount: file.byteCount, modifiedAt: file.modifiedAt)]
        _ = try await writer.scan(known: known)
        let warm = try await reader.scan(known: known)
        try require(warm.hashedFiles == 0 && warm.observations == result.observations, "No cache retry after restoration")

        let bookmark = library.appendingPathComponent("Folder.json")
        let saved = try Data(contentsOf: bookmark)
        for count in [0, 800_000] {
            var broken = PDFFolderFileServices.system
            broken.makeBookmark = { _ in Data(repeating: 0, count: count) }
            do {
                try await PDFFolder(supportDirectory: library, services: broken).choose(other)
                throw Failure(description: "Persisted a bookmark the reader rejects")
            } catch PDFFolder.FolderError.invalidConfiguration {}
            try require(try Data(contentsOf: bookmark) == saved, "An unusable choice displaced the saved bookmark")
        }
        try require(try manager.contentsOfDirectory(atPath: library.path).sorted() == ["Folder.json", "FolderProofs.json"],
                    "Temporary bookmark or cache files leaked")
        print("PASS: saved bookmarks and scan proofs stay inside the original library and support retry")
    }

    private static func savedFolderStateUsesRegularFiles(_ area: URL) async throws {
        let manager = FileManager.default
        let files = area.appendingPathComponent("Chosen"), library = area.appendingPathComponent("Library")
        let other = area.appendingPathComponent("Other"), alternate = area.appendingPathComponent("Alternate")
        let choice = library.appendingPathComponent("Folder.json"), proofs = library.appendingPathComponent("FolderProofs.json")
        let otherChoice = alternate.appendingPathComponent("Folder.json"), otherProofs = alternate.appendingPathComponent("Saved")
        try write("chosen", to: files.appendingPathComponent("Paper.pdf"))
        try write("other", to: other.appendingPathComponent("Different.pdf"))
        let id: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: library)
            try require(await store.connectFolder(files), "Could not save the original choice")
            guard let paper = store.documents.first else { throw Failure(description: "No paper") }
            id = paper.id
            try require(store.update(paper, title: "Mine", context: "Keep this", tags: [], collectionIDs: []), "No saved note")
        }
        try await PDFFolder(supportDirectory: alternate).choose(other)
        let saved = try Data(contentsOf: choice), target = try Data(contentsOf: otherChoice)
        try manager.removeItem(at: choice)
        try manager.createSymbolicLink(at: choice, withDestinationURL: otherChoice)
        let reopened = try PDFLibraryStore(storageDirectory: library)
        await reopened.scanFolder()
        try require(reopened.folderError == PDFFolder.FolderError.invalidConfiguration.localizedDescription &&
                    reopened.folderName == nil && reopened.documents.map(\.id) == [id] &&
                    reopened.document(id)?.isMissing == false && reopened.document(id)?.context == "Keep this",
                    "A linked choice redirected the launch scan or displaced a saved record")
        try require(try Data(contentsOf: otherChoice) == target, "The unrelated bookmark changed")
        try manager.removeItem(at: choice)
        try require(try await reopened.folder.selection() == nil, "No entry was treated as unreadable")
        for kind in ["broken", "directory", "invalid", "oversized"] {
            switch kind {
            case "broken": try manager.createSymbolicLink(at: choice, withDestinationURL: area.appendingPathComponent("Absent"))
            case "directory": try manager.createDirectory(at: choice, withIntermediateDirectories: false)
            case "invalid": try write("{", to: choice)
            default: try (saved + Data(repeating: 32, count: 1_048_576)).write(to: choice)
            }
            do {
                _ = try await reopened.folder.selection()
                throw Failure(description: "Accepted a \(kind) choice")
            } catch PDFFolder.FolderError.invalidConfiguration {}
            try manager.removeItem(at: choice)
        }
        try saved.write(to: choice)
        try manager.moveItem(at: proofs, to: otherProofs)
        let originalProofs = try Data(contentsOf: otherProofs)
        try manager.createSymbolicLink(at: proofs, withDestinationURL: otherProofs)
        let scan = try await reopened.folder.scan(known: fingerprints(reopened))
        try require(scan.hashedFiles == 1 && scan.isComplete && scan.observations.first?.sha256 == reopened.document(id)?.sha256,
                    "A linked cache supplied a proof or prevented a fresh read")
        try require(try Data(contentsOf: otherProofs) == originalProofs, "Rebuilding the cache changed a link target")
        await reopened.scanFolder()
        try require(reopened.folderName == "Chosen" && reopened.folderError == nil && reopened.document(id)?.title == "Mine",
                    "A restored choice did not recover the original library")
        print("PASS: saved choices reject redirected or invalid entries and linked proofs trigger a fresh read")
    }

    private static func scansFindOnlyRealPDFs(_ area: URL) async throws {
        let files = area.appendingPathComponent("My PDFs"), outside = area.appendingPathComponent("Outside")
        try write("alpha contents", to: files.appendingPathComponent("A.pdf"))
        try write("beta contents, longer", to: files.appendingPathComponent("Sub/Deeper/B.PDF"))
        try write("not a pdf", to: files.appendingPathComponent("Notes.txt"))
        try write("hidden", to: files.appendingPathComponent(".Hidden.pdf"))
        try write("hidden folder", to: files.appendingPathComponent(".Trash/Old.pdf"))
        try write("", to: files.appendingPathComponent("Sub/.Cloud.pdf.icloud"))
        try write("outside contents", to: outside.appendingPathComponent("Secret.pdf"))
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("Link.pdf"),
                                                   withDestinationURL: outside.appendingPathComponent("Secret.pdf"))
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("LinkedFolder"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent(".Ghost.pdf.icloud"),
                                                   withDestinationURL: outside.appendingPathComponent("Secret.pdf"))
        try FileManager.default.createDirectory(at: files.appendingPathComponent(".Directory.pdf.icloud"),
                                                withIntermediateDirectories: false)
        let before = try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted()

        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        await store.scanFolder()
        try require(store.folderName == nil && store.documents.isEmpty && store.folderError == nil,
                    "A library with no folder did something on scan")
        try require(!(await store.connectFolder(files.appendingPathComponent("A.pdf"))) && store.folderName == nil &&
                    store.folderError == "Choose a folder, not a file.", "A file was accepted as the folder")

        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        try require(store.folderName == "My PDFs" && !store.isScanningFolder, "The chosen folder was not named")
        try require(store.documents.map(\.relativePath).sorted() == ["A.pdf", "Sub/Deeper/B.PDF"],
                    "The scan added a hidden, linked, or non-PDF item, or missed a PDF: \(store.documents.map(\.relativePath))")
        try require(store.waitingPaths == ["Sub/Cloud.pdf"], "A PDF that is not downloaded was not reported as waiting")
        try require(store.folderIssues.isEmpty, "A clean folder reported issues: \(store.folderIssues)")
        guard let a = store.documents.first(where: { $0.relativePath == "A.pdf" }) else { throw Failure(description: "A.pdf missing") }
        try require(a.byteCount == 14 && PDFLibraryPath.isDigest(a.sha256) && a.fileModifiedAt != nil && a.title == "A",
                    "A scanned PDF was not measured and identified")

        // Nothing changed, so nothing is read again and nothing is republished.
        let revision = store.revision
        let again = try await store.folder.scan(known: fingerprints(store))
        try require(again.hashedFiles == 0 && again.isComplete && again.observations.count == 3,
                    "An unchanged folder was read again")
        await store.scanFolder()
        try require(store.revision == revision, "An unchanged folder republished the library")

        // A relaunch: the proofs saved by the scan mean an unchanged file is not read again,
        // a file written since is, and a damaged proofs file costs only a full read.
        let library = area.appendingPathComponent("Library")
        let relaunched = try await PDFFolder(supportDirectory: library).scan(known: fingerprints(store))
        try require(relaunched.hashedFiles == 0 && relaunched.isComplete && relaunched.observations == again.observations,
                    "A relaunch read unchanged PDFs again, or saw the folder differently")
        try write("alpha contentz", to: files.appendingPathComponent("A.pdf"))
        let edited = try await PDFFolder(supportDirectory: library).scan(known: fingerprints(store))
        try require(edited.hashedFiles == 1 && edited.observations.first(where: { $0.relativePath == "A.pdf" })?.sha256 != a.sha256,
                    "A PDF written between launches, at the same size, was taken for the one hashed before")
        try write("alpha contents", to: files.appendingPathComponent("A.pdf"))
        try write("{ not proofs", to: library.appendingPathComponent("FolderProofs.json"))
        let damaged = try await PDFFolder(supportDirectory: library).scan(known: fingerprints(store))
        try require(damaged.hashedFiles == 2 && damaged.observations == again.observations.map { file in
            damaged.observations.first { $0.relativePath == file.relativePath } ?? file
        }, "Damaged proofs were not replaced by reading every PDF")
        // The store's own folder saw none of that; its next scan reads A.pdf, which was written twice.
        await store.scanFolder()
        try require(store.document(a.id)?.sha256 == a.sha256 && store.folderError == nil,
                    "A PDF written and restored between scans did not keep its record")
        print("PASS: hash proofs survive a relaunch, and a written PDF or damaged proofs are read again")

        // Reading in place: the real file, and nothing outside the folder.
        let lease = try await store.folder.open(relativePath: "Sub/Deeper/B.PDF")
        try require(try Data(contentsOf: lease.url) == Data("beta contents, longer".utf8), "A PDF was not opened in place")
        for path in ["Link.pdf", "LinkedFolder/Secret.pdf", "../Outside/Secret.pdf", "Missing.pdf", "Notes.txt"] {
            do {
                _ = try await store.folder.open(relativePath: path)
                throw Failure(description: "Opened a path that is not a PDF inside the folder: " + path)
            } catch is PDFFolder.FolderError {}
        }
        try require(try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted() == before,
                    "Scanning or opening changed the user's folder")
        print("PASS: a folder scan finds real PDFs only, skips links and hidden items, reads unchanged files once, and opens PDFs in place")
    }

    private static func colonInSuggestedNameBecomesPeriod(_ area: URL) async throws {
        let files = area.appendingPathComponent("My PDFs")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        let scan = area.appendingPathComponent("Incoming/scan.pdf"), lone = area.appendingPathComponent("Incoming/lone.pdf")
        try write("a scan with its own contents", to: scan)
        try write("a different file named only by a colon", to: lone)
        let named = await store.addPDF(from: scan, suggestedName: "Scan Nov 19, 2026 at 3:04 PM")
        try require(named?.relativePath == "Scan Nov 19, 2026 at 3.04 PM.pdf",
                    "A colon in a suggested name did not become a period: " + (named?.relativePath ?? "nil"))
        let bare = await store.addPDF(from: lone, suggestedName: ":")
        try require(bare?.relativePath == "Shared PDF.pdf",
                    "A name of only a colon was not replaced: " + (bare?.relativePath ?? "nil"))
        print("PASS: a colon in a suggested name becomes a period")
    }

    private static func unicodeCopyNames(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), incoming = area.appendingPathComponent("Incoming")
        let stem = String(repeating: "本", count: 83)
        let original = files.appendingPathComponent(stem + ".pdf")
        try write("original", to: original)
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files), "Could not choose the Unicode folder")
        let source = incoming.appendingPathComponent(stem + ".pdf")
        try write("another paper", to: source)
        let copy = await store.addPDFs(from: [source])
        try require(copy?.relativePath == stem + " 2.pdf" && copy?.relativePath.utf8.count == 255,
                    "A valid multibyte suggestion was shortened unnecessarily")
        let lease = try await store.folder.folderLease()
        let identified = try await store.folder.identify(source)
        let held = Set((3...9).map { stem + " \($0).pdf" })
        let next = try await store.folder.add(from: identified, to: lease, suggestedName: stem, heldNames: held)
        try require(next == String(stem.dropLast()) + " 10.pdf" && next.utf8.count <= 255,
                    "The extra digit of a collision number put the name over its byte limit")
        try require(try Data(contentsOf: original) == Data("original".utf8) &&
                        Data(contentsOf: files.appendingPathComponent(next)) == Data("another paper".utf8),
                    "A numbered copy changed the original or the incoming bytes")

        let family = "👩‍👩‍👧‍👦", prefix = String(repeating: "a", count: 110)
        let joined = try await store.folder.add(from: identified, to: lease,
                                               suggestedName: prefix + String(repeating: family, count: 6) + ".PDF",
                                               heldNames: [])
        try require(joined == prefix + String(repeating: family, count: 5) + ".pdf",
                    "An emoji sequence in a suggested name was split")
        let giant = "e" + String(repeating: "\u{301}", count: 520)
        let fallback = try await store.folder.add(from: identified, to: lease, suggestedName: giant, heldNames: [])
        try require(fallback == "Shared PDF.pdf", "A single overlong character left an unusable name")
        let tidy = try await store.folder.add(from: identified, to: lease,
                                              suggestedName: "A:\u{200D}B\u{2028}C\u{202E}D", heldNames: [])
        try require(tidy == "A.\u{200D}BCD.pdf", "A suggested name kept controls or lost a joiner")
        print("PASS: Unicode copy names reserve the actual suffix, keep whole characters and leave originals intact")
    }

    /// While the app is in front, a file renamed or added by another app is found
    /// without anyone asking for a scan, and the renamed PDF keeps what was written.
    private static func renameInFinderShowsUpUnasked(_ area: URL) async throws {
        let files = area.appendingPathComponent("Watched PDFs"), library = area.appendingPathComponent("Library")
        try write("a watched paper", to: files.appendingPathComponent("old-name.pdf"))
        let suite = "Sheaf.WatchChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: library, preferences: UserDefaults(suiteName: suite)!,
                                       intakeDirectory: nil)
        session.indexer.pause()
        await session.becameActive()
        let store = session.store
        try require(await store.connectFolder(files) && store.documents.count == 1, "The watched folder was not scanned")
        guard let paper = store.documents.first else { throw Failure(description: "No PDF") }
        try require(store.update(paper, title: "old-name", context: "Kept note", tags: ["kept"], collectionIDs: []), "An edit failed")
        // The watcher starts just after the folder is chosen.
        try await Task.sleep(for: .milliseconds(500))

        try FileManager.default.moveItem(at: files.appendingPathComponent("old-name.pdf"),
                                         to: files.appendingPathComponent("New Name.pdf"))
        try await eventually("A file renamed outside Sheaf was not noticed without a scan being asked for") {
            paper.relativePath == "New Name.pdf"
        }
        try require(paper.title == "New Name" && paper.context == "Kept note" && paper.tags == ["kept"] && !paper.isMissing,
                    "A PDF renamed outside Sheaf lost what was written about it")
        try write("another paper entirely", to: files.appendingPathComponent("Sub/Added.pdf"))
        try await eventually("A PDF added in a subfolder was not noticed without a scan being asked for") {
            store.documents.count == 2
        }
        await session.indexer.stop()
        print("PASS: a rename and a new PDF made outside Sheaf show up without a scan being asked for")
    }

    private static func savedLibraryIsReadyBeforeItsFirstScan(_ area: URL) async throws {
        let files = area.appendingPathComponent("Saved PDFs"), library = area.appendingPathComponent("Library")
        try write("first saved paper", to: files.appendingPathComponent("One.pdf"))
        try write("second saved paper, longer", to: files.appendingPathComponent("Sub/Two.pdf"))
        let saved: [UUID]
        do {
            let store = try PDFLibraryStore(storageDirectory: library)
            try require(await store.connectFolder(files) && store.documents.count == 2,
                        "The saved library fixture was not scanned: " + (store.folderError ?? ""))
            saved = store.documents.map(\.id).sorted { $0.uuidString < $1.uuidString }
        }

        // Without saved proofs a launch hashes every file, so holding the hash holds the launch scan.
        try FileManager.default.removeItem(at: library.appendingPathComponent("FolderProofs.json"))
        let release = DispatchSemaphore(value: 0)
        var held = PDFFolderFileServices.system
        held.sha256 = { url in
            release.wait()
            release.signal()
            return try PDFFolderFileServices.system.sha256(url)
        }
        var released = false
        defer { if !released { release.signal() } }
        let suite = "Sheaf.LaunchReadyChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: library, preferences: UserDefaults(suiteName: suite)!,
                                       intakeDirectory: nil, fileServices: held)
        let launch = Task { @MainActor in await session.becameActive() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !session.isReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let ids = session.store.documents.map(\.id).sorted { $0.uuidString < $1.uuidString }
        try require(session.isReady, "A saved library was not ready while its first scan was held")
        try require(session.store.isScanningFolder, "The library was ready but its first scan had not begun")
        try require(session.store.folderName == "Saved PDFs" && session.store.folderError == nil,
                    "The saved folder was not named before its first scan finished")
        try require(ids == saved && session.store.documents.allSatisfy { !$0.isMissing },
                    "The saved records were not all shown before the first scan finished")
        try await eventually("The saved library was not grouped into automatic collections while its first scan was held") {
            session.indexer.organizationRevision > 0
        }
        try require(session.store.isScanningFolder, "The first scan ended before the saved library was grouped")

        released = true
        release.signal()
        await launch.value
        await session.indexer.stop()
        try require(!session.store.isScanningFolder && session.store.folderError == nil &&
                    session.store.documents.map(\.id).sorted { $0.uuidString < $1.uuidString } == saved &&
                    session.store.documents.allSatisfy { !$0.isMissing },
                    "The held launch scan did not finish with the same records: " + (session.store.folderError ?? ""))

        // A new library with no folder is ready at once, with nothing in it.
        let empty = try SheafSession(storageDirectory: area.appendingPathComponent("Empty"),
                                     preferences: UserDefaults(suiteName: suite)!, intakeDirectory: nil)
        await empty.becameActive()
        await empty.indexer.stop()
        try require(empty.isReady && empty.store.folderName == nil && empty.store.documents.isEmpty &&
                    empty.store.folderError == nil, "A new library with no folder was not ready and empty")
        print("PASS: a saved library is ready before its first scan finishes, with its folder named and every record shown")
    }

    private static func folderChangesKeepPersonalFields(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), library = area.appendingPathComponent("Library")
        try write("first paper", to: files.appendingPathComponent("Inbox/Scan.pdf"))
        try write("second paper, a little longer", to: files.appendingPathComponent("Report.pdf"))
        let scanID: UUID, reportID: UUID
        do {
            let store = try PDFLibraryStore(storageDirectory: library)
            try require(await store.connectFolder(files), "The folder could not be chosen")
            guard let scan = store.documents.first(where: { $0.relativePath == "Inbox/Scan.pdf" }),
                  let report = store.documents.first(where: { $0.relativePath == "Report.pdf" }),
                  let shelf = store.addCollection("Reading") else { throw Failure(description: "Change fixtures missing") }
            scanID = scan.id; reportID = report.id
            try require(store.update(scan, title: "My scan", context: "From the clinic", tags: ["health"], collectionIDs: [shelf.id]) &&
                        store.update(report, title: report.title, context: "Quarterly", tags: [], collectionIDs: []), "Edits failed")
        }

        // While the app is closed: rename one file into a new subfolder, rewrite the other.
        try FileManager.default.createDirectory(at: files.appendingPathComponent("Health"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: files.appendingPathComponent("Inbox/Scan.pdf"),
                                         to: files.appendingPathComponent("Health/Clinic visit.pdf"))
        try write("second paper, rewritten with different length", to: files.appendingPathComponent("Report.pdf"))

        let store = try PDFLibraryStore(storageDirectory: library)
        try require(store.documents.count == 2 && store.folderName == nil, "A relaunch did not start from the saved library")
        await store.scanFolder()
        try require(store.folderName == "Papers" && store.folderError == nil, "The saved folder was not reopened: " + (store.folderError ?? ""))
        guard let scan = store.document(scanID), let report = store.document(reportID), store.documents.count == 2 else {
            throw Failure(description: "A renamed or rewritten PDF became a new record")
        }
        try require(scan.relativePath == "Health/Clinic visit.pdf" && scan.title == "My scan" && scan.context == "From the clinic" &&
                    scan.tags == ["health"] && scan.collectionIDs.count == 1, "A PDF renamed in the folder lost its personal fields")
        try require(report.byteCount == 45 && report.context == "Quarterly" && report.processingState == .queued,
                    "A rewritten PDF was not re-identified with its personal fields")

        // Removed from the folder: kept as missing. Put back elsewhere: the same record again.
        let parked = area.appendingPathComponent("Parked.pdf")
        try FileManager.default.moveItem(at: files.appendingPathComponent("Health/Clinic visit.pdf"), to: parked)
        await store.scanFolder()
        try require(scan.isMissing && store.documents.count == 2 && scan.context == "From the clinic", "A removed PDF was not kept as missing")
        do {
            _ = try await store.folder.open(relativePath: scan.relativePath)
            throw Failure(description: "A missing PDF was opened")
        } catch is PDFFolder.FolderError {}
        try FileManager.default.moveItem(at: parked, to: files.appendingPathComponent("Back again.pdf"))
        await store.scanFolder()
        try require(!scan.isMissing && scan.relativePath == "Back again.pdf" && scan.title == "My scan" && store.documents.count == 2,
                    "A returning PDF did not reclaim its record")

        // A shared PDF is copied into the folder under a free name, once.
        let shared = area.appendingPathComponent("Incoming/Report.pdf")
        try write("a shared paper with its own contents", to: shared)
        guard let added = await store.addPDF(from: shared, suggestedName: "Report.pdf", context: "Sent by Sam") else {
            throw Failure(description: "A shared PDF was not added: " + (store.errorMessage ?? ""))
        }
        try require(added.relativePath == "Report 2.pdf" && added.context == "Sent by Sam" && store.documents.count == 3,
                    "A shared PDF replaced a file or was not named beside the existing one: " + added.relativePath)
        try require(try Data(contentsOf: files.appendingPathComponent("Report.pdf")) == Data("second paper, rewritten with different length".utf8) &&
                    FileManager.default.fileExists(atPath: shared.path), "Adding a PDF changed an existing file or consumed the shared one")
        let again = await store.addPDF(from: shared, suggestedName: "Anything")
        try require(again === added && store.documents.count == 3 &&
                    (try FileManager.default.contentsOfDirectory(atPath: files.path)).filter { $0.hasSuffix(".pdf") }.count == 3,
                    "Sharing the same PDF twice copied it twice or left a temporary file")

        // Forgetting the folder keeps the library and leaves the folder alone.
        await store.disconnectFolder()
        try require(store.folderName == nil && store.documents.count == 3 && !scan.isMissing, "Disconnecting changed the library")
        await store.scanFolder()
        try require(store.folderName == nil && store.documents.count == 3 && store.folderError == nil, "A scan ran without a folder")
        try require(FileManager.default.fileExists(atPath: files.appendingPathComponent("Back again.pdf").path) &&
                    FileManager.default.fileExists(atPath: files.appendingPathComponent("Report.pdf").path),
                    "Disconnecting touched the user's files")
        print("PASS: renames, rewrites, removals, and returns in the folder keep each PDF's record and personal fields across launches")
    }

    /// Drains a share that holds a PDF and a file Sheaf does not keep, through a
    /// real session with a temporary inbox and folder.
    private static func sharedItemsMessageDescribesTheLatestShare(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let suite = "Sheaf.SharedMessageChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))

        let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
        try Data("a shared paper".utf8).write(to: batch.appendingPathComponent("0-Paper.pdf"))
        try Data("plain notes, not a PDF".utf8).write(to: batch.appendingPathComponent("1-Notes.txt"))
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: ["0-Paper.pdf", "1-Notes.txt"]))
            .write(to: batch.appendingPathComponent("manifest.json"))

        await session.addSharedItems()
        let expected = "Added 1 PDF. 1 shared item was not added: Sheaf keeps PDFs and images only."
        try require(try FileManager.default.contentsOfDirectory(atPath: files.path) == ["Paper.pdf"] &&
                    (try FileManager.default.contentsOfDirectory(atPath: inbox.path)).isEmpty,
                    "The share was not added and acknowledged: \(try FileManager.default.contentsOfDirectory(atPath: files.path))")
        try require(session.sharedItemsMessage == expected,
                    "The message did not name what was added and what was not: \(session.sharedItemsMessage ?? "nil")")

        // A drain that finds nothing new does not change what the last share said.
        await session.addSharedItems()
        try require(session.sharedItemsMessage == expected,
                    "A drain with an empty inbox changed the message: \(session.sharedItemsMessage ?? "nil")")

        // The next activation, with nothing shared since, clears it.
        await session.becameActive()
        await session.indexer.stop()
        try require(session.sharedItemsMessage == nil,
                    "An activation with an empty inbox kept the last share's message: \(session.sharedItemsMessage ?? "nil")")
        let mixedID = UUID(), mixed = inbox.appendingPathComponent(mixedID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: mixed, withIntermediateDirectories: false)
        let names = ["0-Map.pdf", "1-Panorama.png", "2-Photo.jpg"]
        try Data("another paper".utf8).write(to: mixed.appendingPathComponent(names[0]))
        try ScanPDFWriterChecks.declaredPNG(width: 33_000, height: 100, dataBytes: 65_536)
            .write(to: mixed.appendingPathComponent(names[1]))
        try Data("not an image".utf8).write(to: mixed.appendingPathComponent(names[2]))
        try JSONEncoder().encode(IntakeEnvelope(id: mixedID, context: "", filenames: names))
            .write(to: mixed.appendingPathComponent("manifest.json"))
        await session.addSharedItems()
        try require(session.sharedItemsMessage == "Added 1 PDF. 1 shared image was too large to turn into a PDF. 1 shared image could not be read.",
                    "Image failures were not distinguished from unsupported items")
        try require(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty &&
                    FileManager.default.contentsOfDirectory(atPath: files.path).sorted() == ["Map.pdf", "Paper.pdf"],
                    "The mixed batch changed acknowledgment or lost its PDF")
        print("PASS: the shared-items message distinguishes oversized and unreadable images and clears on activation")
    }

    /// Drains shares that left attachments out for their size, through a real
    /// session with a temporary inbox and folder. An image over 100 MB is left
    /// out the same way as a PDF over 1 GB, so the sentence names neither.
    private static func sharedItemsMessageCountsWhatWasTooLarge(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        let sources = area.appendingPathComponent("Sources")
        for folder in [files, inbox, sources] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let suite = "Sheaf.SharedTooLargeChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        try require(await session.store.connectFolder(files), "The folder could not be chosen: " + (session.store.folderError ?? ""))

        func drain(_ share: String, says expected: String?) async throws {
            await session.addSharedItems()
            let left = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
            try require(left.isEmpty, "\(share): the share was not added and acknowledged: \(left)")
            try require(session.sharedItemsMessage == expected,
                        "\(share): the message was \"\(session.sharedItemsMessage ?? "nil")\", not \"\(expected ?? "nil")\"")
        }

        // Three PDFs and an image over its own limit, staged as the share extension
        // stages them, with what was left out written in the manifest as it writes it.
        var providers: [NSItemProvider] = []
        for name in ["Atlas", "Ledger", "Minutes"] {
            let url = sources.appendingPathComponent(name + ".pdf")
            try write("a shared paper called \(name)", to: url)
            providers.append(NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier))
        }
        // Sparse: the size is checked before anything is copied, so nothing that large is written.
        let poster = sources.appendingPathComponent("Poster.tiff")
        try require(FileManager.default.createFile(atPath: poster.path, contents: nil), "The sparse image could not be made")
        let handle = try FileHandle(forWritingTo: poster)
        try handle.truncate(atOffset: UInt64(DocumentLimits.maximumBytes(for: .image)) + 1)
        try handle.close()
        providers.append(NSItemProvider(item: poster as NSURL, typeIdentifier: UTType.fileURL.identifier))
        let id = UUID(), staging = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        let staged = try await SharedAttachmentStager.stageBatch(providers, folder: staging, policy: .sheaf, payloadTimeout: .seconds(5))
        try require(staged.filenames.count == 3 && staged.skipped == 0 && staged.oversized == 1,
                    "Three PDFs and an image over 100 MB were not staged as three kept and one too large: \(staged)")
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: staged.filenames,
                                                skippedAttachments: staged.skipped > 0 ? staged.skipped : nil,
                                                oversizedAttachments: staged.oversized > 0 ? staged.oversized : nil))
            .write(to: staging.appendingPathComponent("manifest.json"))
        try await drain("Three PDFs and an image over 100 MB", says: "Added 3 PDFs. 1 shared item was too large to add.")
        try require(try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() == ["Atlas.pdf", "Ledger.pdf", "Minutes.pdf"],
                    "The three PDFs are not the folder's files: \(try FileManager.default.contentsOfDirectory(atPath: files.path).sorted())")

        // The other manifests are written by hand: the app reads only the counts.
        func publish(_ names: [String], skipped: Int? = nil, oversized: Int?) throws {
            let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
            for name in names { try write("shared as \(name)", to: batch.appendingPathComponent(name)) }
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: names,
                                                    skippedAttachments: skipped, oversizedAttachments: oversized))
                .write(to: batch.appendingPathComponent("manifest.json"))
        }
        try publish(["0-Deed.pdf"], oversized: 1)
        try await drain("One PDF, one left out for its size", says: "Added 1 PDF. 1 shared item was too large to add.")
        try publish(["0-Census.pdf", "1-Charter.pdf"], oversized: 2)
        try await drain("Two PDFs, two left out for their size", says: "Added 2 PDFs. 2 shared items were too large to add.")

        // Beside what Sheaf does not keep, with a PDF added and with nothing added.
        try publish(["0-Survey.pdf", "1-Notes.txt"], skipped: 1, oversized: 1)
        try await drain("One PDF, two not kept, one left out for its size",
                        says: "Added 1 PDF. 2 shared items were not added: Sheaf keeps PDFs and images only. 1 shared item was too large to add.")
        try publish(["0-Jottings.txt"], oversized: 2)
        try await drain("Nothing added, one not kept, two left out for their size",
                        says: "1 shared item was not added: Sheaf keeps PDFs and images only. 2 shared items were too large to add.")

        // A count no share can have is held to what one share can hold, and one below zero counts nothing.
        try publish(["0-Almanac.pdf"], oversized: IntakeEnvelope.maximumAttachments + 1)
        try await drain("A count above what one share can hold",
                        says: "Added 1 PDF. \(IntakeEnvelope.maximumAttachments) shared items were too large to add.")
        try publish(["0-Gazette.pdf"], oversized: -5)
        try await drain("A count below zero", says: nil)
        try publish(["0-Register.pdf"], oversized: -3)
        try publish(["0-Digest.pdf"], oversized: 2)
        try await drain("A count below zero beside a share that left two out",
                        says: "Added 2 PDFs. 2 shared items were too large to add.")
        await session.indexer.stop()
        print("PASS: the shared-items message says how many shared items were too large to add, for an image as for a PDF, beside what was added and what Sheaf does not keep, with out-of-range counts held in range")
    }

    private static func lockedShareDoesNotBlockOtherBatches(_ area: URL, cleanup: Bool = false) async throws {
        guard getuid() != 0 else {
            print("SKIP: the locked share check needs a non-root user")
            return
        }
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: files, withIntermediateDirectories: true)
        let suite = "Sheaf.LockedShare." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox)
        session.indexer.pause()
        try require(await session.store.connectFolder(files), "Cannot open the locked share fixture")
        let queue = IntakeQueue(root: inbox)
        for name in ["Map", "Chart"] {
            let id = UUID(), folder = inbox.appendingPathComponent(id.uuidString)
            let filename = "0-\(name).pdf"
            try write(name, to: folder.appendingPathComponent(filename))
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: name, filenames: [filename]))
                .write(to: folder.appendingPathComponent("manifest.json"))
        }
        let order = try await queue.folders()
        try require(order.count == 2, "Missing a share fixture")
        if cleanup {
            try await blockedShareCleanup(session, queue: queue, locked: order[0], inbox: inbox, files: files)
            await session.indexer.stop()
            return
        }
        let locked = order[0], manifest = locked.appendingPathComponent("manifest.json")
        let bytes = try Data(contentsOf: manifest)
        let permissions = try manager.attributesOfItem(atPath: manifest.path)[.posixPermissions] ?? 0o600
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path)
        defer { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: manifest.path) }
        try require(try await queue.folders().first == locked, "The locked share must be first")
        for _ in 0..<2 {
            await session.addSharedItems()
            try require(try manager.contentsOfDirectory(atPath: inbox.path) == [locked.lastPathComponent] &&
                        session.store.documents.count == 1 && session.sharedItemsMessage?.contains("Shared items are still waiting") == true,
                        "The locked share blocked a healthy share, moved, or lost its waiting message")
        }
        try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: manifest.path)
        try require(try Data(contentsOf: manifest) == bytes, "The unreadable manifest changed")
        await session.addSharedItems()
        await session.addSharedItems()
        try require(try manager.contentsOfDirectory(atPath: inbox.path).isEmpty &&
                    manager.contentsOfDirectory(atPath: files.path).sorted() == ["Chart.pdf", "Map.pdf"] &&
                    session.store.documents.count == 2 && session.sharedItemsMessage == nil,
                    "A retry replayed a file or left an unfinished share")
        for record in session.store.documents {
            let name = record.context
            try require(try record.relativePath == name + ".pdf" &&
                        Data(contentsOf: files.appendingPathComponent(record.relativePath)) == Data(name.utf8),
                        "An independent share lost its note or bytes")
        }
        await session.indexer.stop()
        print("PASS: a locked share leaves other batches free to finish and retries once access returns")
    }

    private static func blockedShareCleanup(_ session: SheafSession, queue: IntakeQueue, locked: URL,
                                            inbox: URL, files: URL) async throws {
        let manager = FileManager.default
        let batch = try await queue.validate(locked)
        let name = batch.envelope.context
        let permissions = try manager.attributesOfItem(atPath: locked.path)[.posixPermissions] ?? 0o700
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: locked.path) }
        try require(try await queue.folders().first == locked, "Blocked cleanup must precede the other share")
        await session.addSharedItems()
        let progress = try await queue.addedFiles(for: locked)
        try require(progress.count == 1 && progress.first?.noteSaved == true &&
                    session.sharedItemsMessage?.contains("Shared items are still waiting") == true,
                    "Blocked cleanup lost a receipt or its retry warning")
        try require(session.store.documents.count == 2 && Set(session.store.documents.map(\.context)) == ["Map", "Chart"],
                    "A completed share blocked another share or lost a note")
        guard let paper = session.store.documents.first(where: { $0.context == name }) else {
            throw Failure(description: "Missing completed share")
        }
        try require(session.store.update(paper, title: "", context: "Edited", tags: [], collectionIDs: []),
                    "Could not edit the saved note")
        await session.addSharedItems()
        try require(try await queue.addedFiles(for: locked) == progress && paper.context == "Edited",
                    "Retry replayed a note or changed the receipt")
        try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: locked.path)
        await session.addSharedItems()
        try require(try manager.contentsOfDirectory(atPath: inbox.path).isEmpty && session.sharedItemsMessage == nil &&
                    manager.contentsOfDirectory(atPath: files.path).sorted() == ["Chart.pdf", "Map.pdf"] &&
                    paper.context == "Edited" && session.store.documents.count == 2, "Cleanup replayed a completed share")
        for stem in ["Map", "Chart"] {
            try require(try Data(contentsOf: files.appendingPathComponent(stem + ".pdf")) == Data(stem.utf8),
                        "Share retry changed a PDF")
        }
        let mode = try manager.attributesOfItem(atPath: inbox.path)[.posixPermissions] ?? 0o700
        try manager.setAttributes([.posixPermissions: 0o100], ofItemAtPath: inbox.path)
        defer { try? manager.setAttributes([.posixPermissions: mode], ofItemAtPath: inbox.path) }
        await session.addSharedItems()
        try require(session.sharedItemsMessage?.contains("Shared items are still waiting") == true,
                    "Could not simulate inbox listing failure")
        try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: inbox.path)
        await session.addSharedItems()
        try require(session.sharedItemsMessage == nil, "An empty inbox retained a retry warning after recovery")
        print("PASS: blocked cleanup preserves progress, lets other shares finish and clears the warning on recovery")
    }

    private static func cancelledShareValidationWaitsForRetry(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let id = UUID(), folder = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        let envelope = IntakeEnvelope(id: id, context: "Shared note", filenames: ["0-One.pdf", "1-Two.pdf"])
        for name in envelope.filenames { try write(name, to: folder.appendingPathComponent(name)) }
        let manifest = try JSONEncoder().encode(envelope)
        try manifest.write(to: folder.appendingPathComponent("manifest.json"))
        let queue = IntakeQueue(root: inbox)
        // Cancellation between the session's preflight check and the actor's
        // per-attachment checks used to mark this valid batch as damaged.
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await queue.batchForImport(folder)
        }
        do {
            _ = try await cancelled.value
            throw Failure(description: "A cancelled validation did not propagate cancellation")
        } catch is CancellationError {}
        try require(try FileManager.default.contentsOfDirectory(atPath: inbox.path) == [id.uuidString] &&
                    Data(contentsOf: folder.appendingPathComponent("manifest.json")) == manifest,
                    "Cancellation quarantined or changed a valid batch")
        let suite = "Sheaf.CancelledShare." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox)
        session.indexer.pause()
        try require(await session.store.connectFolder(files), "Cannot open the retry fixture")
        await session.addSharedItems()
        await session.addSharedItems()
        try require(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty &&
                    FileManager.default.contentsOfDirectory(atPath: files.path).sorted() == ["One.pdf", "Two.pdf"] &&
                    session.store.documents.map(\.context) == ["Shared note", "Shared note"],
                    "A cancelled batch did not resume exactly once")
        for name in envelope.filenames {
            let file = files.appendingPathComponent(String(name.dropFirst(2)))
            try require(try Data(contentsOf: file) == Data(name.utf8), "A retried attachment changed")
        }
        await session.indexer.stop()
        print("PASS: cancelling inbox validation preserves both originals for one complete retry with their shared note")
    }

    /// Drains three batches the share extension would never have published, one
    /// at a time, through a real session with a temporary inbox and folder: one
    /// whose only attachment is a symbolic link to a PDF outside the inbox, one
    /// whose manifest is another batch's, and one whose PDFs are each within the
    /// PDF limit and together over the batch limit. Each is set aside whole in
    /// the inbox's review folder, and nothing of it reaches the folder or the
    /// library.
    private static func sharedBatchesTheExtensionDidNotWriteAreSetAside(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        let outside = area.appendingPathComponent("Outside")
        for folder in [files, inbox, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let suite = "Sheaf.SharedSetAsideChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))

        // A PDF that was never shared. No drain may change it or bring it in.
        let elsewhere = outside.appendingPathComponent("Elsewhere.pdf")
        try write("a PDF that was never shared", to: elsewhere)
        let unshared = try Data(contentsOf: elsewhere)
        guard let unsharedSince = try FileManager.default.attributesOfItem(atPath: elsewhere.path)[.modificationDate] as? Date else {
            throw Failure(description: "The PDF outside the inbox has no modification date")
        }
        func contents(of folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
        func outsideIsUnchanged() throws -> Bool {
            let attributes = try FileManager.default.attributesOfItem(atPath: elsewhere.path)
            return try contents(of: outside) == ["Elsewhere.pdf"] && attributes[.type] as? FileAttributeType == .typeRegular &&
                attributes[.modificationDate] as? Date == unsharedSince && Data(contentsOf: elsewhere) == unshared
        }

        /// Makes a batch folder in the inbox with a manifest that lists `names`.
        /// The manifest carries the folder's own id unless another is given. The
        /// caller puts the files in.
        func batch(listing names: [String], manifestID: UUID? = nil) throws -> URL {
            let id = UUID(), folder = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try JSONEncoder().encode(IntakeEnvelope(id: manifestID ?? id, context: "", filenames: names))
                .write(to: folder.appendingPathComponent("manifest.json"))
            return folder
        }
        let review = inbox.appendingPathComponent(".Review", isDirectory: true)
        func setAside() throws -> [String] { FileManager.default.fileExists(atPath: review.path) ? try contents(of: review) : [] }
        /// Drains the inbox, which holds `batch` alone, and requires that the batch
        /// was set aside whole for `reason` and that nothing of it was added.
        /// Returns the folder the batch was set aside in.
        @discardableResult
        func drain(_ share: String, _ batch: URL, of names: [String], setAsideBecause reason: String) async throws -> URL {
            let earlier = try setAside()
            await session.addSharedItems()
            let left = try contents(of: inbox), aside = try setAside(), new = aside.filter { !earlier.contains($0) }
            try require(left == [".Review"] && aside.count == earlier.count + 1 && new.count == 1,
                        "\(share): the batch was not set aside: \(left), \(aside.count)")
            // What the inbox writes beside a batch it sets aside: which batch, and why.
            let kept = review.appendingPathComponent(new[0], isDirectory: true)
            struct Reason: Decodable { let originalName: String; let reason: String }
            let receipt = try JSONDecoder().decode(Reason.self, from: Data(contentsOf: kept.appendingPathComponent("reason.json")))
            try require(receipt.originalName == batch.lastPathComponent && receipt.reason == reason,
                        "\(share): the batch was set aside as another batch or for another reason: \(receipt)")
            try require(try contents(of: kept.appendingPathComponent("batch")) == (names + ["manifest.json"]).sorted(),
                        "\(share): the batch was not set aside whole: \(try contents(of: kept.appendingPathComponent("batch")))")
            try require(try contents(of: files).isEmpty && store.documents.isEmpty,
                        "\(share): something of the batch reached the folder or the library: \(try contents(of: files)) \(store.documents.map(\.relativePath))")
            try require(session.sharedItemsMessage == nil,
                        "\(share): something was said of a batch that was set aside: \(session.sharedItemsMessage ?? "nil")")
            try require(try outsideIsUnchanged(), "\(share): the PDF outside the inbox was changed")
            return kept.appendingPathComponent("batch", isDirectory: true)
        }

        // (a) The only attachment is a symbolic link to the PDF outside the inbox.
        // The link is never followed: it is set aside as the link it is.
        let linked = try batch(listing: ["0-Elsewhere.pdf"])
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("0-Elsewhere.pdf"), withDestinationURL: elsewhere)
        let keptLink = try await drain("An attachment that is a symbolic link", linked, of: ["0-Elsewhere.pdf"],
                                       setAsideBecause: IntakeValidation.ValidationError.unsafeFile.localizedDescription)
            .appendingPathComponent("0-Elsewhere.pdf")
        try require(try FileManager.default.attributesOfItem(atPath: keptLink.path)[.type] as? FileAttributeType == .typeSymbolicLink,
                    "An attachment that is a symbolic link: what was set aside is not the link")

        // (b) The manifest carries another batch's id. The PDF beside it is real.
        let mismatched = try batch(listing: ["0-Paper.pdf"], manifestID: UUID())
        try write("a paper under another batch's manifest", to: mismatched.appendingPathComponent("0-Paper.pdf"))
        try await drain("A manifest of another batch", mismatched, of: ["0-Paper.pdf"],
                        setAsideBecause: IntakeValidation.ValidationError.wrongIdentity.localizedDescription)

        // (c) Three PDFs, each under the 1 GB PDF limit, that together pass the
        // batch limit by one byte. Sparse: only their sizes are read, so nothing
        // that large is written.
        let heavy = ["0-Atlas.pdf", "1-Ledger.pdf", "2-Minutes.pdf"]
        let oversized = try batch(listing: heavy)
        for name in heavy {
            let url = oversized.appendingPathComponent(name)
            try require(FileManager.default.createFile(atPath: url.path, contents: nil), "The sparse PDF \(name) could not be made")
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(IntakeEnvelope.maximumBatchBytes / 3 + 1))
            try handle.close()
        }
        try await drain("Three PDFs that together pass the batch limit", oversized, of: heavy,
                        setAsideBecause: IntakeEnvelope.IntakeError.batchTooLarge.localizedDescription)
        await session.indexer.stop()
        print("PASS: a shared batch the share extension did not write is set aside whole, with nothing of it added to the folder or the library: an attachment that is a symbolic link, a manifest of another batch, and PDFs that together pass the batch limit")
    }

    /// Remembers each file whose contents were read, as "Folder/Name.pdf", in order.
    private final class HashLog: Sendable {
        private let names = Mutex<[String]>([])

        func note(_ url: URL) {
            let name = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
            names.withLock { $0.append(name) }
        }

        func count(_ matches: (String) -> Bool) -> Int { names.withLock { $0.filter(matches).count } }
    }

    /// Holds a scan while it reads one PDF, the way a large folder holds the scan
    /// at launch, and uses the folder in the meantime.
    private static func folderAnswersDuringAScan(_ area: URL) async throws {
        let files = area.appendingPathComponent("Papers"), other = area.appendingPathComponent("Other")
        let library = area.appendingPathComponent("Library")
        try write("in the folder from the start", to: files.appendingPathComponent("Existing.pdf"))
        try write("one file that is in both folders", to: files.appendingPathComponent("Both.pdf"))
        try write("only in the other folder", to: other.appendingPathComponent("Only here.pdf"))
        // One file under two folders, at the same path in each: the same identity,
        // size, and dates, which is everything a proof of contents is checked against.
        try FileManager.default.linkItem(at: files.appendingPathComponent("Both.pdf"), to: other.appendingPathComponent("Both.pdf"))
        let shared = area.appendingPathComponent("Incoming/Shared.pdf")
        try write("a shared paper neither folder has", to: shared)

        let gate = HashGate(folderName: files.lastPathComponent)
        // A check that fails must not leave a scan held.
        defer { gate.release() }
        let log = HashLog()
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            log.note(url)
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        func ids(_ store: PDFLibraryStore) -> [String] { store.documents.map(\.id.uuidString).sorted() }

        do {
            let store = try PDFLibraryStore(storageDirectory: library, fileServices: services)
            try require(await store.connectFolder(files) && store.documents.count == 2,
                        "The fixtures were not scanned: " + (store.folderError ?? ""))
            guard let existing = store.documents.first(where: { $0.relativePath == "Existing.pdf" }) else {
                throw Failure(description: "Existing.pdf missing")
            }
            let before = ids(store)

            // (a) A PDF is opened, and checked the way background reading checks
            // it, while the scan is held reading a file that has just appeared.
            try write("put in the folder while the app was away", to: files.appendingPathComponent("New.pdf"))
            gate.hold("New.pdf")
            let scanning = Task { await store.scanFolder() }
            try await eventually("A scan did not read the new PDF") { gate.isHolding }
            let clock = ContinuousClock()
            let started = clock.now
            // If the folder cannot answer during a scan, this ends the hold after a
            // second, so the check fails instead of waiting forever.
            let watchdog = Task {
                try await Task.sleep(for: .seconds(1))
                try Task.checkCancellation()
                gate.release()
            }
            let lease = try await store.folder.open(relativePath: existing.relativePath)
            let unchanged = await store.folder.isUnchanged(lease)
            let matches = try await store.folder.contentMatches(lease, sha256: existing.sha256)
            let waited = clock.now - started
            let stillHeld = gate.isHolding
            watchdog.cancel()
            try require(stillHeld && waited < .seconds(1),
                        "Opening a PDF waited for the folder scan: \(waited), scan still held: \(stillHeld)")
            try require(unchanged && matches && (try Data(contentsOf: lease.url)) == Data("in the folder from the start".utf8),
                        "A PDF opened during a scan was not the file in the folder")
            try require(store.isScanningFolder && ids(store) == before, "The scan did not stay held while a PDF was opened")
            gate.release()
            await scanning.value
            try require(!store.isScanningFolder && store.folderError == nil && store.documents.count == 3 &&
                        Set(before).isSubset(of: ids(store)) && store.documents.allSatisfy { !$0.isMissing } &&
                        store.documents.contains { $0.relativePath == "New.pdf" },
                        "A scan that was used during its hold did not finish with the same records and the new PDF: " +
                        "\(store.documents.map(\.relativePath).sorted()) " + (store.folderError ?? ""))

            // (b) The folder is chosen again while a save's own scan is reading the
            // copied PDF. That scan is replaced, and the save still gets its record.
            gate.hold("Shared.pdf")
            let saving = Task { await store.addPDF(from: shared, suggestedName: "Shared")?.relativePath }
            try await eventually("The scan after a save's copy did not read the copied PDF") { gate.isHolding }
            try require(await store.connectFolder(files) && gate.isHolding && store.isScanningFolder,
                        "Choosing the folder again waited for the scan it replaced: " + (store.folderError ?? ""))
            gate.release()
            try require(await saving.value == "Shared.pdf", "A save lost its record when its scan was replaced: " + (store.errorMessage ?? ""))
            try require(!store.isScanningFolder && store.folderError == nil && store.errorMessage == nil &&
                        store.documents.count == 4 && store.documents.allSatisfy { !$0.isMissing } &&
                        (try FileManager.default.contentsOfDirectory(atPath: files.path)).sorted() ==
                            ["Both.pdf", "Existing.pdf", "New.pdf", "Shared.pdf"],
                        "A save whose scan was replaced did not end with one copy and one record: " +
                        "\(store.documents.map(\.relativePath).sorted()) " + (store.folderError ?? ""))
        }

        // (c) A later launch without saved proofs reads every saved PDF again.
        // Another folder is chosen while the first of those reads is held.
        try? FileManager.default.removeItem(at: library.appendingPathComponent("FolderProofs.json"))
        let store = try PDFLibraryStore(storageDirectory: library, fileServices: services)
        guard store.documents.count == 4, let both = store.documents.first(where: { $0.relativePath == "Both.pdf" }) else {
            throw Failure(description: "A relaunch did not start from the saved library")
        }
        func oldFolderReads() -> Int { log.count { $0.hasPrefix("Papers/") } }
        gate.hold("Both.pdf")
        let scanning = Task { await store.scanFolder() }
        try await eventually("A launch scan did not read a saved PDF again") { gate.isHolding }
        let readsBeforeTheChoice = oldFolderReads()
        try require(await store.connectFolder(other) && gate.isHolding && store.isScanningFolder,
                    "Choosing another folder waited for the scan of the old one: " + (store.folderError ?? ""))
        gate.release()
        await scanning.value
        let present = store.documents.filter { !$0.isMissing }.map(\.relativePath).sorted()
        try require(!store.isScanningFolder && store.folderName == "Other" && store.folderError == nil,
                    "Choosing another folder during a scan ended with an error: " + (store.folderError ?? ""))
        try require(present == ["Both.pdf", "Only here.pdf"] && store.documents.count == 5 && !both.isMissing,
                    "The folder chosen during a scan was not the one scanned, or a record was removed: \(present)")
        try require(oldFolderReads() == readsBeforeTheChoice, "A replaced scan went on reading the old folder")
        try require(log.count { $0 == "Other/Both.pdf" } == 1,
                    "A proof from the old folder answered for a file in the newly chosen folder")
        print("PASS: a PDF opens while a folder scan is still hashing, and a folder chosen during a scan is scanned with no proof kept from the old one")
    }

    private static func replacementsAndRetriedShares(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), library = area.appendingPathComponent("Library")
        let source = files.appendingPathComponent("Paper.pdf")
        try write("first version", to: source)
        let store = try PDFLibraryStore(storageDirectory: library)
        try require(await store.connectFolder(files), "Replacement fixture was not scanned")
        guard let record = store.documents.first, let modified = record.fileModifiedAt else {
            throw Failure(description: "Replacement fixture missing")
        }
        let originalDigest = record.sha256
        let lease = try await store.folder.open(relativePath: record.relativePath)
        try write("other version", to: source)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        try require(!(await store.folder.isUnchanged(lease)), "An equal-size replacement with its date preserved looked unchanged")
        await store.scanFolder()
        try require(record.sha256 != originalDigest, "A scan reused the old hash after an equal-size replacement")

        // A new folder with the same path, size, and timestamp must be identified independently.
        let other = area.appendingPathComponent("Other")
        try write("third version", to: other.appendingPathComponent("Paper.pdf"))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: other.appendingPathComponent("Paper.pdf").path)
        let secondDigest = record.sha256
        try require(await store.connectFolder(other), "The replacement folder could not be chosen")
        try require(record.sha256 != secondDigest, "Changing folders reused a proof from the old folder")

        // A crash after publication but before its note was saved leaves the
        // PDF discoverable. Retrying must commit the note without copying again.
        let incoming = area.appendingPathComponent("Incoming.pdf")
        try write("third version", to: incoming)
        let retried = await store.addPDF(from: incoming, suggestedName: "Retry", context: "Keep this shared note")
        try require(retried === record && record.context == "Keep this shared note" && store.documents.count == 1,
                    "Retrying a published share lost its note or created a duplicate")
        try FileManager.default.removeItem(at: other.appendingPathComponent("Paper.pdf"))
        let restored = await store.addPDF(from: incoming, suggestedName: "Restored")
        try require(restored === record && record.relativePath == "Restored.pdf" &&
                    FileManager.default.fileExists(atPath: other.appendingPathComponent("Restored.pdf").path),
                    "Sharing a removed duplicate acknowledged it without saving its original")
        print("PASS: replacements invalidate hash proofs and retried shares save originals and notes before acknowledgment")
    }

    private static func sharedNoteIsKeptWhenNotesExist(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files), "Shared-note folder could not be chosen")
        let incoming = area.appendingPathComponent("Incoming.pdf")
        try write("a shared paper", to: incoming)
        guard let record = await store.addPDF(from: incoming, suggestedName: "Noted", context: "Sent by Sam") else {
            throw Failure(description: "The first share was not saved")
        }
        try require(record.context == "Sent by Sam", "The first shared note was not saved")
        try require(store.update(record, title: "Atlas", context: record.context, tags: [], collectionIDs: []),
                    "Could not set the shared PDF's title")
        try require(await store.renameFile(of: record, to: "Atlas"), "Could not match the shared PDF's filename")
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: "Signed copy")
        try require(record.context == "Sent by Sam\n\nSigned copy" && store.documents.count == 1,
                    "A second shared note was dropped or duplicated the PDF")
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: "Signed copy")
        try require(record.context == "Sent by Sam\n\nSigned copy", "A retried shared note changed the notes")
        // "Looks" holds the letters of the next note; only a whole paragraph counts as already there.
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: "Looks fine")
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: "ok")
        try require(record.context == "Sent by Sam\n\nSigned copy\n\nLooks fine\n\nok" && store.documents.count == 1,
                    "A note inside a word was treated as already there")
        // A note of several paragraphs is one note: a retry must not add it again.
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: "First line\n\nSecond line")
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: "First line\n\nSecond line")
        try require(record.context == "Sent by Sam\n\nSigned copy\n\nLooks fine\n\nok\n\nFirst line\n\nSecond line" &&
                    store.documents.count == 1, "A retried note of two paragraphs was added twice")
        // The first possible start overlaps the match. A retry with a composed
        // accent must keep the exact original bytes, including the decomposed accent.
        let repeated = "A\n\nA\n\nA\n\nCafe\u{301}"
        let original = record.context + "\n\n" + repeated
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: repeated)
        _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: "A\n\nA\n\nCafé")
        try require(record.context.utf8.elementsEqual(original.utf8), "An overlapping retry changed the original notes")
        let different = "A\n\nA\n\nSigned copy"
        for _ in 0..<2 {
            _ = await store.addPDF(from: incoming, suggestedName: "Noted", context: different)
        }
        try require(record.context.utf8.elementsEqual((original + "\n\n" + different).utf8) && store.documents.count == 1,
                    "Paragraphs in a different order were lost or duplicated")
        try require(await store.renameFile(of: record, to: "Maps") && record.titleIsCustom && record.title == "Atlas",
                    "A shared note made the custom title follow the file name")
        print("PASS: a shared note is kept when the PDF already has notes and preserves a custom title")
    }

    private static func unreadableSubfoldersNeverLoseRecords(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), locked = files.appendingPathComponent("Locked")
        try write("open paper", to: files.appendingPathComponent("Open.pdf"))
        try write("locked paper", to: locked.appendingPathComponent("Private.pdf"))
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files) && store.documents.count == 2, "Fixtures were not scanned")
        guard getuid() != 0 else {
            print("SKIP: unreadable-subfolder check needs a non-root user")
            return
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        try FileManager.default.removeItem(at: files.appendingPathComponent("Open.pdf"))
        await store.scanFolder()
        try require(store.folderIssues.map(\.relativePath) == ["Locked"], "An unreadable subfolder was not reported")
        try require(store.documents.count == 2 && store.documents.allSatisfy { !$0.isMissing },
                    "A scan that could not read a subfolder marked PDFs missing")
        print("PASS: a scan that cannot read part of the folder reports it and marks nothing missing")
    }

    /// A subfolder name with a backslash is legal on APFS but cannot be a library
    /// path. A recorded PDF moved there is still in the folder, so the scan is
    /// incomplete and the record keeps its place, notes and tags. A PDF there that
    /// is not downloaded, shown as ".Name.pdf.icloud", leaves the scan incomplete too.
    private static func unrecordablePathsMakeTheScanIncomplete(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        try write("kept paper", to: files.appendingPathComponent("Kept.pdf"))
        try write("moving paper", to: files.appendingPathComponent("A.pdf"))
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files) && store.documents.count == 2, "Fixtures were not scanned")
        guard let moving = store.documents.first(where: { $0.relativePath == "A.pdf" }) else {
            throw Failure(description: "A.pdf missing")
        }
        try require(store.update(moving, title: "Moving paper", context: "Read this later", tags: ["moved"], collectionIDs: []),
                    "The moving paper could not be edited")

        let odd = files.appendingPathComponent("a\\b")
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: files.appendingPathComponent("A.pdf"), to: odd.appendingPathComponent("A.pdf"))
        await store.scanFolder()
        try require(store.folderIssues.map(\.relativePath) == ["a\\b/A.pdf"],
                    "The PDF whose path cannot be recorded was not reported once: \(store.folderIssues)")
        guard let kept = store.documents.first(where: { $0.id == moving.id }) else {
            throw Failure(description: "The moved PDF's record was removed")
        }
        try require(!kept.isMissing, "A PDF still in the folder was marked missing")
        try require(kept.title == "Moving paper" && kept.context == "Read this later" && kept.tags == ["moved"],
                    "The moved PDF lost its notes or tags")
        try require(store.documents.count == 2 && store.documents.allSatisfy { !$0.isMissing },
                    "A scan that left out a PDF marked PDFs missing")
        let scan = try await store.folder.scan(known: fingerprints(store))
        try require(!scan.isComplete, "A scan that left out a PDF it found called itself complete")

        // A PDF that is not downloaded sits beside it: exactly one more issue, for its own path.
        try write("", to: odd.appendingPathComponent(".Later.pdf.icloud"))
        await store.scanFolder()
        try require(store.folderIssues.map(\.relativePath).sorted() == ["a\\b/A.pdf", "a\\b/Later.pdf"],
                    "The PDF that is not downloaded and cannot be recorded was not reported once: \(store.folderIssues)")

        // On its own it still leaves the scan incomplete: A.pdf goes back where it
        // was, and Kept.pdf, which really is gone, is not marked missing.
        try FileManager.default.moveItem(at: odd.appendingPathComponent("A.pdf"), to: files.appendingPathComponent("A.pdf"))
        try FileManager.default.removeItem(at: files.appendingPathComponent("Kept.pdf"))
        await store.scanFolder()
        try require(store.folderIssues.map(\.relativePath) == ["a\\b/Later.pdf"],
                    "Only the PDF that is not downloaded should be reported now: \(store.folderIssues)")
        try require(store.documents.count == 2 && store.documents.allSatisfy { !$0.isMissing },
                    "A scan that left out a PDF that is not downloaded marked PDFs missing")
        let waiting = try await store.folder.scan(known: fingerprints(store))
        try require(!waiting.isComplete && waiting.issues.map(\.relativePath) == ["a\\b/Later.pdf"],
                    "A scan that left out a PDF that is not downloaded called itself complete")
        print("PASS: a PDF whose path cannot be recorded makes the scan incomplete, is reported, and marks nothing missing, downloaded or not")
    }

    /// A scan stops short at two limits: folders nested deeper than it follows,
    /// and more items than it inspects at once. Either way the PDFs it did not
    /// reach are still in the folder, so the scan is incomplete, and nothing is
    /// marked missing or taken for a file that moved. No check can build a folder
    /// as large as the item limit, so a second `PDFFolder` reads the store's saved
    /// folder choice with a limit of five items.
    private static func scanCutShortMarksNothingMissing(_ area: URL) async throws {
        // The depth limit: a recorded PDF is moved further down than a scan follows.
        let deep = area.appendingPathComponent("Deep")
        try write("top paper", to: deep.appendingPathComponent("Top.pdf"))
        try write("shallow paper", to: deep.appendingPathComponent("Shallow.pdf"))
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("DeepLibrary"))
        try require(await store.connectFolder(deep) && store.documents.count == 2,
                    "Fixtures were not scanned: " + (store.folderError ?? ""))
        guard let top = store.documents.first(where: { $0.relativePath == "Top.pdf" }) else {
            throw Failure(description: "Top.pdf missing")
        }
        try require(store.update(top, title: "Top paper", context: "Read this first", tags: ["top"], collectionIDs: []),
                    "The top paper could not be edited")

        // A scan lists the folders down to the 64th and refuses the 65th. The PDF goes into the 66th.
        let levels = Array(repeating: "d", count: PDFFolder.maximumDepth + 2)
        let bottom = levels.reduce(deep) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: bottom, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: deep.appendingPathComponent("Top.pdf"), to: bottom.appendingPathComponent("Top.pdf"))
        await store.scanFolder()
        let refused = levels.dropLast().joined(separator: "/")
        try require(store.folderError == nil &&
                    store.folderIssues == [PDFFolder.Issue(relativePath: refused, message: "This folder is nested too deeply to scan.")],
                    "The folder nested too deeply to scan was not reported once: \(store.folderIssues) " + (store.folderError ?? ""))
        guard let kept = store.document(top.id) else { throw Failure(description: "The moved PDF's record was removed") }
        try require(!kept.isMissing, "A PDF still in the folder, below the depth a scan follows, was marked missing")
        try require(kept.title == "Top paper" && kept.context == "Read this first" && kept.tags == ["top"] &&
                    kept.relativePath == "Top.pdf", "The PDF moved below the depth a scan follows lost its title or note")
        try require(store.documents.count == 2 && store.documents.allSatisfy { !$0.isMissing },
                    "A scan cut short by its depth limit marked PDFs missing or added a record")
        let cutByDepth = try await store.folder.scan(known: fingerprints(store))
        try require(!cutByDepth.isComplete, "A scan that refused a folder nested too deeply called itself complete")
        try require(cutByDepth.issues == store.folderIssues && cutByDepth.observations.map(\.relativePath) == ["Shallow.pdf"],
                    "A scan that refused a folder nested too deeply did not report it, or went on below it: \(cutByDepth.issues)")

        // The item limit: a dozen recorded PDFs, and a copy of the last of them under
        // a name the scan comes to first. A scan that stops after five items has not
        // seen where eight of the dozen are, and cannot tell that copy from a PDF that moved.
        let wide = area.appendingPathComponent("Wide"), library = area.appendingPathComponent("WideLibrary")
        let names = (1...12).map { String(format: "Paper %02d.pdf", $0) }
        for name in names { try write("the contents of " + name, to: wide.appendingPathComponent(name)) }
        let wideStore = try PDFLibraryStore(storageDirectory: library)
        try require(await wideStore.connectFolder(wide) && wideStore.documents.map(\.relativePath).sorted() == names,
                    "The dozen PDFs were not scanned: " + (wideStore.folderError ?? ""))
        try FileManager.default.copyItem(at: wide.appendingPathComponent("Paper 12.pdf"), to: wide.appendingPathComponent("A copy.pdf"))
        func records() -> [String] {
            wideStore.documents.map { "\($0.id)|\($0.relativePath)|\($0.sha256)|\($0.isMissing)" }.sorted()
        }
        let before = records()
        // With the limit the app uses, the same folder is scanned to its end.
        let whole = try await wideStore.folder.scan(known: fingerprints(wideStore))
        try require(whole.isComplete && whole.issues.isEmpty && whole.observations.count == 13,
                    "The folder of a dozen PDFs and a copy was not scanned whole: \(whole.issues)")

        let limited = PDFFolder(supportDirectory: library, maximumScanItems: 5)
        let cutByItems = try await limited.scan(known: fingerprints(wideStore))
        try require(!cutByItems.isComplete, "A scan that stopped at its item limit called itself complete")
        try require(cutByItems.issues == [PDFFolder.Issue(relativePath: "",
                                                          message: "This folder has more items than Sheaf can scan at once.")],
                    "A scan that stopped at its item limit did not say so once: \(cutByItems.issues)")
        try require(cutByItems.observations.map(\.relativePath) == ["A copy.pdf"] + Array(names.prefix(4)),
                    "A scan limited to five items did not stop after five: \(cutByItems.observations.map(\.relativePath))")
        guard let plan = wideStore.reconcile(observed: cutByItems.observations, scanIsComplete: cutByItems.isComplete) else {
            throw Failure(description: "The scan cut short by its item limit could not be recorded: " + (wideStore.errorMessage ?? ""))
        }
        try require(plan.missing.isEmpty && plan.moved.isEmpty && plan.added.isEmpty,
                    "A scan cut short by its item limit was read as PDFs missing, moved or added: \(plan)")
        try require(records() == before && wideStore.documents.allSatisfy { !$0.isMissing },
                    "A scan cut short by its item limit marked PDFs missing or moved a record: \(records())")
        print("PASS: a scan cut short by its depth or item limit marks nothing missing")
    }

    /// Settings shows each scan issue's message under its path. For a PDF kept out
    /// by a backslash in its name, or in the name of a folder it is in, the message
    /// names the backslash, says what to do, and says what waits until then. A PDF
    /// kept out for another reason keeps the words of its own error.
    private static func backslashPathsSayWhatToDo(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), odd = files.appendingPathComponent("a\\b")
        try write("kept paper", to: files.appendingPathComponent("Kept.pdf"))
        try write("odd paper", to: odd.appendingPathComponent("A.pdf"))
        try write("", to: odd.appendingPathComponent(".Later.pdf.icloud"))
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        await store.scanFolder()
        try require(store.documents.map(\.relativePath) == ["Kept.pdf"], "Fixtures were not scanned")

        func requireReasonAndRemedy(_ paths: [String]) throws {
            try require(store.folderIssues.map(\.relativePath).sorted() == paths,
                        "The PDFs with a backslash in their path were not each reported once: \(store.folderIssues)")
            for issue in store.folderIssues {
                try require(issue.message.contains("backslash") && issue.message.contains("Rename"),
                            "“\(issue.relativePath)” was reported without the reason or what to do: \(issue.message)")
                try require(!issue.message.contains("is not a PDF path"),
                            "“\(issue.relativePath)” was reported as not being a PDF path: \(issue.message)")
                try require(issue.message.contains("moved or removed"),
                            "“\(issue.relativePath)” was reported without what waits until it is renamed: \(issue.message)")
            }
        }
        try requireReasonAndRemedy(["a\\b/A.pdf", "a\\b/Later.pdf"])
        let scan = try await store.folder.scan(known: fingerprints(store))
        try require(!scan.isComplete && scan.issues == store.folderIssues,
                    "A scan that left out PDFs with a backslash in their path called itself complete")

        // The backslash can be in the PDF's own name as well as in a folder's.
        try write("quarterly paper", to: files.appendingPathComponent("Notes\\Q3.pdf"))
        await store.scanFolder()
        try requireReasonAndRemedy(["Notes\\Q3.pdf", "a\\b/A.pdf", "a\\b/Later.pdf"])
        try require(store.documents.map(\.relativePath) == ["Kept.pdf"] && store.documents.allSatisfy { !$0.isMissing },
                    "Reporting a backslash changed which PDFs the library has")

        // A PDF whose contents could not be identified says so, in that error's words.
        let plainFiles = area.appendingPathComponent("Plain")
        try write("plain paper", to: plainFiles.appendingPathComponent("Plain.pdf"))
        var services = PDFFolderFileServices.system
        services.sha256 = { _ in "not a digest" }
        let plain = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("PlainLibrary"), fileServices: services)
        try require(await plain.connectFolder(plainFiles), "The folder could not be chosen: " + (plain.folderError ?? ""))
        let ownWords = PDFLibraryError.invalidContent("Plain.pdf").localizedDescription
        try require(plain.folderIssues == [PDFFolder.Issue(relativePath: "Plain.pdf", message: ownWords)] &&
                    !ownWords.contains("backslash"),
                    "A PDF kept out for another reason lost its own message: \(plain.folderIssues)")
        print("PASS: a PDF whose path holds a backslash is reported with the reason and what to do")
    }

    private static func downloadRequestsFollowScannedEntries(_ area: URL) async throws {
        let manager = FileManager.default
        for scenario in ["root", "entry", "reader"] {
            let base = area.appendingPathComponent(scenario)
            let files = base.appendingPathComponent("Chosen"), other = base.appendingPathComponent("Other")
            let moved = base.appendingPathComponent("Moved")
            for folder in [files, other] {
                for name in ["A.pdf", "B.pdf", ".C.pdf.icloud"] {
                    try write(folder.lastPathComponent, to: folder.appendingPathComponent(name))
                }
            }
            let requests = Mutex<[String]>([])
            let swapLeaf = Mutex(false)
            var services = PDFFolderFileServices.system
            services.isDownloaded = { url in
                if swapLeaf.withLock({ $0 }) {
                    try FileManager.default.moveItem(at: url, to: moved)
                    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: moved)
                }
                return false
            }
            services.requestDownload = { url in
                let name = url.lastPathComponent
                requests.withLock { $0.append(name) }
                if scenario == "root", name == "A.pdf" {
                    try FileManager.default.moveItem(at: files, to: moved)
                    try FileManager.default.moveItem(at: other, to: files)
                }
            }
            let store = try PDFLibraryStore(storageDirectory: base.appendingPathComponent("Library"), fileServices: services)
            try require(await store.connectFolder(files) && store.waitingPaths == ["A.pdf", "B.pdf", "C.pdf"],
                        "Missing waiting file or legacy placeholder")
            if scenario == "reader" {
                swapLeaf.withLock { $0 = true }
                do {
                    _ = try await store.folder.open(relativePath: "B.pdf")
                    throw Failure(description: "Opened a substituted reader link")
                } catch PDFFolder.FolderError.notAPDF {}
                try require(requests.withLock { $0.isEmpty }, "The reader requested a substituted link")
                continue
            }
            if scenario == "entry" {
                let b = files.appendingPathComponent("B.pdf")
                try manager.moveItem(at: b, to: moved)
                try manager.moveItem(at: other.appendingPathComponent("B.pdf"), to: b)
            }
            await store.downloadWaitingPDFs()
            if scenario == "root" {
                try require(requests.withLock { $0 } == ["A.pdf"] && store.downloadingPaths == ["A.pdf"] &&
                            store.refusedPaths == ["B.pdf", "C.pdf"], "Requested from a replacement folder")
                continue
            }
            try require(requests.withLock { $0 } == ["A.pdf", "C.pdf"] && store.refusedPaths == ["B.pdf"],
                        "Requested a replacement file or lost a valid placeholder")
            let a = files.appendingPathComponent("A.pdf")
            try manager.moveItem(at: a, to: base.appendingPathComponent("OldA"))
            try manager.moveItem(at: other.appendingPathComponent("A.pdf"), to: a)
            await store.scanFolder()
            try require(store.downloadingPaths == ["C.pdf"] && store.refusedPaths.isEmpty,
                        "A replacement inherited the old file's request status")
            await store.downloadWaitingPDFs()
            try require(requests.withLock { $0 } == ["A.pdf", "C.pdf", "A.pdf", "B.pdf"],
                        "A fresh request skipped a replacement or repeated an unchanged request")
        }
        print("PASS: provider requests and progress follow scanned files, including legacy placeholders")
    }

    private static func refusedDownloads(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), other = area.appendingPathComponent("Other")
        try write("accepted", to: files.appendingPathComponent("One.pdf"))
        try write("refused", to: files.appendingPathComponent("Two.pdf"))
        try write("another", to: other.appendingPathComponent("Two.pdf"))
        let provider = ProviderState(notDownloaded: ["One.pdf", "Two.pdf"])
        let refusal = ProviderState(notDownloaded: ["Two.pdf"])
        var services = PDFFolderFileServices.system
        services.isDownloaded = { provider.isDownloaded($0) }
        services.requestDownload = { url in
            provider.request(url)
            if !refusal.isDownloaded(url) { throw CocoaError(.fileReadNoPermission) }
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "Choose the first folder")
        let old = try await store.folder.scan(known: [])
        await store.downloadWaitingPDFs()
        try require(store.downloadingPaths == ["One.pdf"] && store.refusedPaths == ["Two.pdf"] &&
                    store.canRequestDownloads && store.downloadStatus.contains("Downloading 1"), "Bad partial progress")
        await store.scanFolder()
        try require(provider.requested.count == 2 && store.requestedDownloads, "A scan requested a download or lost slow progress")
        provider.arrive("One.pdf")
        await store.scanFolder()
        try require(store.documents.map(\.relativePath) == ["One.pdf"] && !store.requestedDownloads &&
                    store.refusedPaths == ["Two.pdf"] && store.canRequestDownloads, "Arrival hid the refusal")
        await store.downloadWaitingPDFs()
        try require(!store.requestedDownloads && store.canRequestDownloads && provider.requested.count == 3,
                    "Total refusal started a download watch")
        do {
            _ = try await store.folder.openForReading(relativePath: "Two.pdf", pollInterval: .milliseconds(1)) {
                provider.arrive("Two.pdf")
            }
            throw Failure(description: "Opened a refused cloud PDF")
        } catch PDFFolder.FolderError.downloadRefused {}
        refusal.arrive("Two.pdf")
        await store.downloadWaitingPDFs()
        try require(store.downloadingPaths == ["Two.pdf"] && store.refusedPaths.isEmpty &&
                    provider.requested.filter { $0 == "One.pdf" }.count == 1, "Retry requested the wrong files")
        provider.arrive("Two.pdf")
        await store.scanFolder()
        try require(store.documents.count == 2 && !store.requestedDownloads && !store.canRequestDownloads, "Retry did not finish")
        try require(await store.connectFolder(other), "Choose the second folder")
        let requested = provider.requested
        do {
            _ = try await store.folder.requestDownloads(relativePaths: ["Two.pdf"], from: old.downloads)
            throw Failure(description: "Stale download used a new folder")
        } catch PDFFolder.FolderError.superseded {}
        try require(requested == provider.requested && store.refusedPaths.isEmpty, "Folder switch leaked a request")

        let slow = ProviderState(notDownloaded: ["Two.pdf"])
        services.isDownloaded = { slow.isDownloaded($0) }
        services.requestDownload = { url in
            guard slow.requested.isEmpty else { throw CocoaError(.fileReadNoPermission) }
            slow.request(url)
        }
        let reader = PDFFolder(supportDirectory: area, services: services)
        try await reader.choose(other)
        let delivery = Task {
            for _ in 0..<100 where slow.requested.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(60))
            slow.arrive("Two.pdf")
        }
        let lease = try await reader.openForReading(relativePath: "Two.pdf", pollInterval: .milliseconds(2)) {}
        try await delivery.value
        try require(lease.relativePath == "Two.pdf" && slow.requested == ["Two.pdf"], "Slow reader download was resubmitted")

        let denied = ProviderState(notDownloaded: ["Two.pdf"])
        services.isDownloaded = { denied.isDownloaded($0) }
        services.requestDownload = { denied.request($0) }
        let interrupted = PDFFolder(supportDirectory: area, services: services)
        try await interrupted.choose(other)
        let waiting = Task {
            try await interrupted.openForReading(relativePath: "Two.pdf", pollInterval: .milliseconds(100)) {}
        }
        try await eventually("No initial download request") { !denied.requested.isEmpty }
        let away = area.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: other, to: away)
        do {
            _ = try await interrupted.scan(known: [])
            throw Failure(description: "Scan retained a revoked lease")
        } catch PDFFolder.FolderError.accessLost {}
        do {
            _ = try await waiting.value
            throw Failure(description: "A revoked lease kept downloading")
        } catch PDFFolder.FolderError.accessLost {}
        try require(denied.requested == ["Two.pdf"], "A failed lease requested another download")
        try FileManager.default.moveItem(at: away, to: other)
        try await interrupted.choose(other, reconnecting: true)
        denied.arrive("Two.pdf")
        _ = try await interrupted.openForReading(relativePath: "Two.pdf") {}
        denied.evict("Two.pdf")
        let cancelled = Task { try await interrupted.openForReading(relativePath: "Two.pdf") {} }
        try await eventually("No new request") { denied.requested.count == 2 }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure(description: "Navigation cancellation returned a file")
        } catch is CancellationError {}
    }

    /// Which files the provider still holds, and which downloads were asked for.
    private final class ProviderState: Sendable {
        private struct State { var notDownloaded: Set<String>; var requested: [String] = [] }
        private let state: Mutex<State>

        init(notDownloaded: Set<String>) { state = Mutex(State(notDownloaded: notDownloaded)) }

        func isDownloaded(_ url: URL) -> Bool { state.withLock { !$0.notDownloaded.contains(url.lastPathComponent) } }
        func request(_ url: URL) { state.withLock { $0.requested.append(url.lastPathComponent) } }
        func arrive(_ name: String) { state.withLock { _ = $0.notDownloaded.remove(name) } }
        func evict(_ name: String) { state.withLock { _ = $0.notDownloaded.insert(name) } }
        var requested: [String] { state.withLock { $0.requested } }
    }

    #if os(macOS)
    private static func dragKeepsOriginalPDF(_ area: URL) async throws {
        let files = area.appendingPathComponent("A"), other = area.appendingPathComponent("B")
        let name = "Paper.pdf", paper = files.appendingPathComponent(name)
        try write("original", to: paper)
        try write("unrelated", to: other.appendingPathComponent(name))
        let state = ProviderState(notDownloaded: [])
        var services = PDFFolderFileServices.system
        services.isDownloaded = { state.isDownloaded($0) }
        services.requestDownload = { state.request($0) }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "Drag fixture unavailable")
        func load(_ provider: NSItemProvider) async -> Data? {
            await withCheckedContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.pdf.identifier) { url, error in
                    continuation.resume(returning: url.flatMap { try? Data(contentsOf: $0) })
                }
            }
        }
        let record = store.documents[0]
        let original = store.dragProvider(for: record)
        try require(original.suggestedName == name, "Lost drag filename")
        try require(await load(original) == Data("original".utf8), "Drag did not deliver the selected bytes")
        let evicted = store.dragProvider(for: record)
        state.evict(name)
        try require(await load(evicted) == nil && state.requested.isEmpty, "Drag requested a download")
        state.arrive(name)
        let replaced = store.dragProvider(for: record), switched = store.dragProvider(for: record)
        let date = record.fileModifiedAt!
        try write("altered!", to: paper)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: paper.path)
        try require(await load(replaced) == nil, "Drag disclosed replacement bytes")
        try require(await store.connectFolder(other), "Could not switch folders")
        try require(await load(switched) == nil, "Drag crossed folders")
        try require(try Data(contentsOf: paper) == Data("altered!".utf8), "Drag changed the source")
        print("PASS: delayed PDF drags verify bytes, folder and availability without downloading")
    }
    #endif

    private static func unavailableCopyDoesNotHideALocalDuplicate(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), incoming = area.appendingPathComponent("Incoming.pdf")
        let paths = ["One.pdf", "Two.pdf"]
        for name in paths { try write("same bytes", to: files.appendingPathComponent(name)) }
        try write("same bytes", to: incoming)
        let provider = ProviderState(notDownloaded: [])
        var services = PDFFolderFileServices.system
        services.isDownloaded = { provider.isDownloaded($0) }
        services.requestDownload = { provider.request($0) }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files) && store.documents.count == 2, "Missing duplicate fixtures")
        let first = store.documents[0], second = store.documents[1]
        provider.evict(first.relativePath)
        let single = await store.addPDF(from: incoming, suggestedName: "Another", context: "Read later")
        try require(single === second && first.context.isEmpty && second.context == "Read later",
                    "A share missed a readable duplicate or put its note on the wrong record")
        let batch = await store.addPDFs(from: [incoming, incoming])
        try require(batch === second && store.documents.count == 2 && provider.requested.isEmpty,
                    "A duplicate was copied again or triggered a download")
        try require(try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() == paths,
                    "An import changed the folder despite a local duplicate")
        provider.evict(second.relativePath)
        let added = await store.addPDFs(from: [incoming, incoming])
        try require(added?.relativePath == "Incoming.pdf" && store.documents.count == 3 && provider.requested.isEmpty,
                    "When all copies were evicted the fresh local PDF was not added exactly once")
        for name in paths {
            try require(try Data(contentsOf: files.appendingPathComponent(name)) == Data("same bytes".utf8),
                        "An original copy was replaced")
        }
        print("PASS: an import reuses the first readable duplicate without requesting downloads")
    }

    /// A PDF that is on the device but cannot be hashed is not offered for
    /// download, so a download of the one that really is not here can finish.
    private static func waitingListsOnlyUndownloadedFiles(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        try write("a paper that is here", to: files.appendingPathComponent("Here.pdf"))
        try write("a paper iCloud has not downloaded yet", to: files.appendingPathComponent("Cloud.pdf"))
        // Over the size limit without using the disk: a sparse file the scan never reads.
        let big = files.appendingPathComponent("Too large.pdf")
        try require(FileManager.default.createFile(atPath: big.path, contents: nil), "The large fixture was not created")
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(DocumentLimits.maximumPDFBytes) + 1)
        try handle.close()
        let before = try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted()

        let provider = ProviderState(notDownloaded: ["Cloud.pdf"])
        var services = PDFFolderFileServices.system
        services.isDownloaded = { provider.isDownloaded($0) }
        services.requestDownload = { provider.request($0) }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        try require(store.waitingPaths == ["Cloud.pdf"],
                    "A PDF on this device was listed as not downloaded: \(store.waitingPaths)")
        try require(store.folderIssues.map(\.relativePath) == ["Too large.pdf"],
                    "The scan did not name the PDF it could not read: \(store.folderIssues)")
        try require(store.documents.map(\.relativePath) == ["Here.pdf"], "The readable PDF was not added")

        await store.downloadWaitingPDFs()
        try require(store.requestedDownloads && provider.requested == ["Cloud.pdf"],
                    "Download did not ask for exactly the PDF that is not here: \(provider.requested)")
        provider.arrive("Cloud.pdf")
        await store.scanFolder()
        try require(store.waitingPaths.isEmpty && !store.requestedDownloads,
                    "A finished download still said it was downloading: \(store.waitingPaths)")
        try require(store.documents.map(\.relativePath).sorted() == ["Cloud.pdf", "Here.pdf"] &&
                    store.folderIssues.map(\.relativePath) == ["Too large.pdf"],
                    "The downloaded PDF was not added, or the unreadable one stopped being reported")
        try require(try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted() == before,
                    "Scanning or downloading changed the user's folder")
        print("PASS: only PDFs that are not downloaded are listed as waiting, so a download finishes")
    }

    /// A PDF whose bytes only iCloud holds can be renamed in Finder or Files, or by
    /// Rename File… on another device. Until its bytes are on this device a scan cannot
    /// tell it is the same PDF, so its record is not called missing and Remove PDFs… does
    /// not count it; once they arrive, the record follows the file to its new name. A PDF
    /// that is really gone, with no unread file of its size in the folder, is still missing.
    private static func pdfRenamedWhileInICloudKeepsItsRecord(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        let contents = "the third-quarter report"
        try write(contents, to: files.appendingPathComponent("Report.pdf"))
        try write("a memo that is deleted for good", to: files.appendingPathComponent("Memo.pdf"))
        let provider = ProviderState(notDownloaded: [])
        var services = PDFFolderFileServices.system
        services.isDownloaded = { provider.isDownloaded($0) }
        services.requestDownload = { provider.request($0) }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files) && store.documents.count == 2,
                    "Fixtures were not scanned: " + (store.folderError ?? ""))
        guard let report = store.documents.first(where: { $0.relativePath == "Report.pdf" }),
              let memo = store.documents.first(where: { $0.relativePath == "Memo.pdf" }),
              let shelf = store.addCollection("Quarterly") else { throw Failure(description: "Rename fixtures missing") }
        try require(store.update(report, title: "Third quarter", context: "Check the totals", tags: ["finance"],
                                 collectionIDs: [shelf.id]), "The report could not be edited")
        func keptWhatWasWritten() -> Bool {
            report.title == "Third quarter" && report.context == "Check the totals" && report.tags == ["finance"] &&
                report.collectionIDs == [shelf.id]
        }

        // iCloud takes the report's bytes off this device. Then the report is renamed
        // where Sheaf cannot see it happen, and the memo is deleted.
        provider.evict("Report.pdf")
        await store.scanFolder()
        try require(!report.isMissing && report.relativePath == "Report.pdf" && store.missingDocuments.isEmpty,
                    "A PDF whose bytes are in iCloud was marked missing")
        try FileManager.default.moveItem(at: files.appendingPathComponent("Report.pdf"),
                                         to: files.appendingPathComponent("Q3.pdf"))
        provider.evict("Q3.pdf")
        try FileManager.default.removeItem(at: files.appendingPathComponent("Memo.pdf"))
        await store.scanFolder()
        try require(store.folderError == nil && store.folderIssues.isEmpty && memo.isMissing,
                    "The scan did not see the whole folder, or the deleted memo was not marked missing")
        try require(!report.isMissing && store.missingDocuments.map(\.id) == [memo.id],
                    "A PDF renamed while its bytes were in iCloud was marked missing and counted by Remove PDFs…: " +
                    store.missingDocuments.map(\.relativePath).joined(separator: ", "))
        try require(keptWhatWasWritten() && store.documents.count == 2,
                    "A PDF renamed while its bytes were in iCloud lost its title, notes, tags or collection")
        try require(report.relativePath == "Report.pdf",
                    "A record followed a file whose contents were not read yet: " + report.relativePath)
        try require(store.waitingPaths == ["Q3.pdf"] && provider.requested.isEmpty,
                    "The renamed PDF was not listed as not downloaded, or a download was asked for: \(store.waitingPaths)")

        // Its bytes arrive, and the record follows the file to its new name.
        provider.arrive("Q3.pdf")
        await store.scanFolder()
        try require(!report.isMissing && report.relativePath == "Q3.pdf" && store.documents.count == 2 &&
                    store.waitingPaths.isEmpty && store.missingDocuments.map(\.id) == [memo.id],
                    "A PDF renamed while its bytes were in iCloud did not keep its record once they arrived: " +
                    report.relativePath)
        try require(keptWhatWasWritten(), "A PDF renamed while its bytes were in iCloud lost what was written about it")
        try require(try FileManager.default.contentsOfDirectory(atPath: files.path) == ["Q3.pdf"] &&
                    Data(contentsOf: files.appendingPathComponent("Q3.pdf")) == Data(contents.utf8) &&
                    provider.requested.isEmpty, "Scanning changed the user's folder or asked for a download")
        print("PASS: a PDF renamed while its bytes are in iCloud is not called missing or counted by Remove PDFs…, keeps what was written about it, and follows its file once the bytes arrive; a PDF really gone is still missing")
    }

    /// A PDF that is not downloaded gets no record until it arrives, so a folder
    /// whose PDFs are all still in iCloud, as on a newly set up device, leaves the
    /// library empty. An empty Library then says where those PDFs are, not that
    /// there are none.
    private static func folderStillInICloudSaysSo(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        try write("a paper iCloud has not downloaded yet", to: files.appendingPathComponent("Atlas.pdf"))
        try write("another paper iCloud still holds", to: files.appendingPathComponent("Ledger.pdf"))
        try write("a third paper, in a subfolder", to: files.appendingPathComponent("Sub/Memo.pdf"))
        let before = try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted()

        var services = PDFFolderFileServices.system
        services.isDownloaded = { _ in false }
        services.requestDownload = { _ in }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        try require(store.documents.isEmpty && store.visibleDocuments.isEmpty,
                    "A PDF that is not downloaded got a record: \(store.documents.map(\.relativePath))")
        try require(store.waitingPaths.count == 3, "Three PDFs in iCloud were not all listed as waiting: \(store.waitingPaths)")
        try require(store.folderName == "Files" && store.folderError == nil && store.folderIssues.isEmpty && !store.isScanningFolder,
                    "A folder whose PDFs are all in iCloud was not chosen cleanly: \(store.folderError ?? "") \(store.folderIssues)")

        func said(_ count: Int) -> String {
            let text = SheafOutline.libraryEmptyText(notDownloaded: count)
            return text.title + " / " + text.line
        }
        try require(said(store.waitingPaths.count) == "3 PDFs are in iCloud and not on this device yet / They appear here once they are downloaded.",
                    "An empty Library with three PDFs in iCloud did not say where they are: " + said(store.waitingPaths.count))
        try require(said(1) == "1 PDF is in iCloud and not on this device yet / It appears here once it is downloaded.",
                    "An empty Library with one PDF in iCloud did not say where it is: " + said(1))
        try require(said(0) == "No PDFs yet / PDFs added to your folder appear here.",
                    "An empty Library with nothing in iCloud stopped saying there are no PDFs yet: " + said(0))

        // Download is asked for and nothing has arrived by the scan that follows.
        // The count the text is made from is the same, so the text is too.
        await store.downloadWaitingPDFs()
        await store.scanFolder()
        try require(store.requestedDownloads && store.documents.isEmpty && store.waitingPaths.count == 3,
                    "A scan after Download changed what is waiting before anything arrived: \(store.waitingPaths)")
        try require(try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted() == before,
                    "Scanning or asking for downloads changed the user's folder")
        print("PASS: a folder whose PDFs are all in iCloud says so instead of No PDFs yet (three waiting, one waiting, and none; the same after Download is asked for and nothing has arrived)")
    }

    /// The store counts the PDFs that are not downloaded when a scan ends, so it
    /// has no count of a newly chosen folder until that folder's first scan ends.
    /// An empty Library must not say the earlier folder's count about the new
    /// folder: it shows "Looking for PDFs…" until that scan ends, and the reader
    /// pane keeps "Choose a PDF". The store drops the earlier folder's list as the
    /// folder is chosen, and the view would say none of it even if the store kept
    /// it. A repeat scan of the same folder is different: the count is about that
    /// folder, so the text stays.
    private static func newlyChosenFolderIsNotSaidToBeInICloud(_ area: URL) async throws {
        let cloud = area.appendingPathComponent("In iCloud"), device = area.appendingPathComponent("On this device")
        try write("a paper iCloud has not downloaded yet", to: cloud.appendingPathComponent("Atlas.pdf"))
        try write("another paper iCloud still holds", to: cloud.appendingPathComponent("Ledger.pdf"))
        try write("a third paper, in a subfolder", to: cloud.appendingPathComponent("Sub/Memo.pdf"))
        try write("a paper that is on this device", to: device.appendingPathComponent("Here.pdf"))
        try write("a paper of the other folder that iCloud still holds", to: device.appendingPathComponent("Later.pdf"))
        func folderContents() throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: area.path).filter { !$0.hasPrefix("Library") }.sorted()
        }
        let before = try folderContents()

        // One gate holds a scan of the first folder where it asks whether a PDF is
        // downloaded, the other holds the second folder's scan where it reads a PDF.
        let cloudGate = HashGate(folderName: cloud.lastPathComponent), deviceGate = HashGate(folderName: device.lastPathComponent)
        // A check that fails must not leave a scan held.
        defer { cloudGate.release(); deviceGate.release() }
        let inICloud: Set = ["Atlas.pdf", "Ledger.pdf", "Memo.pdf", "Later.pdf"]
        var services = PDFFolderFileServices.system
        services.isDownloaded = { url in
            cloudGate.pass(url)
            return !inICloud.contains(url.lastPathComponent)
        }
        services.requestDownload = { _ in }
        services.sha256 = { url in
            deviceGate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)

        // What the Library view keeps: the store's folder revision when it last saw
        // no scan running. It notes that as it appears and as each scan ends.
        var scannedRevision: Int? = store.folderRevision
        func viewSawTheScanEnd() { scannedRevision = store.folderRevision }
        // The count the empty Library and the reader pane say, as the Library view
        // works it out. With none to say, the Library shows "Looking for PDFs…"
        // while a scan runs and the reader pane says "Choose a PDF".
        func waiting() -> Int {
            SheafOutline.notDownloadedToSay(store.waitingPaths.count, isScanning: store.isScanningFolder,
                                            folderRevision: store.folderRevision, scannedRevision: scannedRevision)
        }
        func said(_ count: Int) -> String {
            let text = SheafOutline.libraryEmptyText(notDownloaded: count)
            return text.title + " / " + text.line
        }
        let three = "3 PDFs are in iCloud and not on this device yet / They appear here once they are downloaded."

        // Each count below is read before the view has noted that the scan ended:
        // with no scan running, what the store counted is said at once.
        try require(await store.connectFolder(cloud), "The folder could not be chosen: " + (store.folderError ?? ""))
        try require(store.documents.isEmpty && store.waitingPaths.count == 3 && !store.isScanningFolder,
                    "Three PDFs in iCloud were not all listed as waiting: \(store.waitingPaths)")
        try require(said(waiting()) == three, "An empty Library with three PDFs in iCloud did not say where they are: " + said(waiting()))
        viewSawTheScanEnd()

        // Download is asked for, and the scan that follows is held part way. The
        // count is about the folder being scanned, so the text stays where it is.
        await store.downloadWaitingPDFs()
        cloudGate.hold("Atlas.pdf")
        let repeating = Task { await store.scanFolder() }
        try await eventually("The scan that follows Download did not reach the folder") { cloudGate.isHolding }
        try require(store.isScanningFolder && said(waiting()) == three,
                    "A repeat scan of the same folder took away what the empty Library says is in iCloud: " + said(waiting()))
        cloudGate.release()
        await repeating.value
        try require(!store.isScanningFolder && store.documents.isEmpty && said(waiting()) == three,
                    "A repeat scan of the same folder changed what the empty Library says is in iCloud: " + said(waiting()))
        viewSawTheScanEnd()

        // A different folder is chosen, and its first scan is held while it reads
        // the PDF that is on this device. The Library is still empty, and the three
        // PDFs counted in the earlier folder say nothing about this one.
        deviceGate.hold("Here.pdf")
        let choosing = Task { await store.connectFolder(device) }
        try await eventually("The newly chosen folder's first scan did not read its PDF") { deviceGate.isHolding }
        try require(store.folderName == "On this device" && store.isScanningFolder && store.visibleDocuments.isEmpty,
                    "The newly chosen folder's first scan was not held: \(store.folderName ?? "no folder") " + (store.folderError ?? ""))
        try require(waiting() == 0,
                    "While a newly chosen folder was first scanned, the empty Library and the reader pane said the earlier folder's PDFs " +
                    "are in iCloud instead of Looking for PDFs…: " + said(waiting()) + " (the store still lists \(store.waitingPaths))")
        // The store has dropped the earlier folder's list by now. The view does not
        // lean on that: had the three still been listed, it would have said none.
        try require(SheafOutline.notDownloadedToSay(3, isScanning: store.isScanningFolder, folderRevision: store.folderRevision,
                                                    scannedRevision: scannedRevision) == 0,
                    "While a newly chosen folder was first scanned, the view would have said a count the store still listed for the earlier folder")

        // The scan ends. What it counted is about the folder chosen now, and is said at once.
        deviceGate.release()
        try require(await choosing.value, "The other folder could not be chosen: " + (store.folderError ?? ""))
        try require(!store.isScanningFolder && store.documents.map(\.relativePath) == ["Here.pdf"] && store.waitingPaths == ["Later.pdf"],
                    "The newly chosen folder was not scanned: \(store.documents.map(\.relativePath)) \(store.waitingPaths)")
        try require(waiting() == 1, "The newly chosen folder's own PDF in iCloud was not counted once its scan ended: \(waiting())")

        // A window opened while a scan runs has seen no scan end, so it cannot tell
        // whose count the store holds. It shows the spinner until that scan ends.
        let revision = store.folderRevision
        try require(SheafOutline.notDownloadedToSay(3, isScanning: true, folderRevision: revision, scannedRevision: nil) == 0 &&
                    SheafOutline.notDownloadedToSay(3, isScanning: false, folderRevision: revision, scannedRevision: nil) == 3,
                    "A view that has seen no scan end said a count during a scan, or said none after it")
        try require(try folderContents() == before, "Scanning, asking for downloads, or choosing another folder changed the user's folders")
        print("PASS: while a newly chosen folder is first scanned, an empty Library shows Looking for PDFs and not the earlier folder's PDFs in iCloud (the count stays through a repeat scan of the same folder, and the new folder's own count is said once its scan ends)")
    }

    /// Download is the user's word about the folder that is chosen when they say
    /// it. Once a different folder is chosen the store holds neither that request
    /// nor the earlier folder's list, so nothing says "Downloading" about the new
    /// folder and the next activation asks iCloud for none of its PDFs. They are
    /// asked for when Download is chosen again. A choice that is refused leaves
    /// the earlier folder chosen, and its request with it.
    private static func newlyChosenFolderIsNotDownloadedUnasked(_ area: URL) async throws {
        let first = area.appendingPathComponent("First"), second = area.appendingPathComponent("Second")
        try write("a paper iCloud has not downloaded yet", to: first.appendingPathComponent("Atlas.pdf"))
        try write("a paper that is on this device", to: second.appendingPathComponent("Here.pdf"))
        try write("a paper of the other folder that iCloud still holds", to: second.appendingPathComponent("Later.pdf"))
        func folderContents() throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: area.path).filter { !$0.hasPrefix("Library") }.sorted()
        }
        let before = try folderContents()

        let provider = ProviderState(notDownloaded: ["Atlas.pdf", "Later.pdf"])
        // Holds the second folder's first scan where it reads the PDF that is on this device.
        let gate = HashGate(folderName: second.lastPathComponent)
        // A check that fails must not leave a scan held.
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.isDownloaded = { provider.isDownloaded($0) }
        services.requestDownload = { provider.request($0) }
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        func state() -> String {
            "waiting \(store.waitingPaths), downloading \(store.requestedDownloads), asked for \(provider.requested)"
        }
        // Activation scans and resumes polling only. Also challenge the old
        // resubmission path to catch a request surviving a folder switch.
        func becomeActive() async {
            await store.scanFolder()
            if store.requestedDownloads { await store.downloadWaitingPDFs() }
        }

        // Download is chosen in the first folder, and nothing is asked for before that.
        try require(await store.connectFolder(first), "The folder could not be chosen: " + (store.folderError ?? ""))
        try require(store.waitingPaths == ["Atlas.pdf"] && !store.requestedDownloads && provider.requested.isEmpty,
                    "The first folder's PDF in iCloud was not listed as waiting and unasked: " + state())
        await store.downloadWaitingPDFs()
        try require(store.waitingPaths == ["Atlas.pdf"] && store.requestedDownloads && provider.requested == ["Atlas.pdf"],
                    "Download did not ask for the first folder's PDF: " + state())

        // A choice that is refused leaves the first folder chosen, so its download is still awaited.
        try require(!(await store.connectFolder(area.appendingPathComponent("Gone"))), "A folder that is not there was chosen")
        try require(store.folderName == "First" && store.waitingPaths == ["Atlas.pdf"] && store.requestedDownloads,
                    "A refused choice dropped the download asked for in the folder that is still chosen: " + state())

        // A different folder is chosen, and its first scan is held while it reads
        // the PDF that is on this device. Nothing was asked for in this folder.
        gate.hold("Here.pdf")
        let choosing = Task { await store.connectFolder(second) }
        try await eventually("The newly chosen folder's first scan did not read its PDF") { gate.isHolding }
        try require(store.folderName == "Second" && store.isScanningFolder,
                    "The newly chosen folder's first scan was not held: \(store.folderName ?? "no folder") " + (store.folderError ?? ""))
        try require(store.waitingPaths.isEmpty && !store.requestedDownloads,
                    "While a newly chosen folder was first scanned, the store still held the earlier folder's download: " + state())
        // An activation during that scan asks for nothing: not the earlier folder's
        // PDF either, whose path would now be looked up in this folder.
        await becomeActive()
        try require(store.isScanningFolder && store.waitingPaths.isEmpty && !store.requestedDownloads && provider.requested == ["Atlas.pdf"],
                    "An activation while a newly chosen folder was first scanned asked iCloud for a PDF: " + state())

        // The scan ends. The new folder's PDF in iCloud is waiting and unasked.
        gate.release()
        try require(await choosing.value, "The other folder could not be chosen: " + (store.folderError ?? ""))
        try require(!store.isScanningFolder && store.documents.map(\.relativePath) == ["Here.pdf"],
                    "The newly chosen folder was not scanned: \(store.documents.map(\.relativePath))")
        try require(store.waitingPaths == ["Later.pdf"] && !store.requestedDownloads && provider.requested == ["Atlas.pdf"],
                    "A newly chosen folder's PDF in iCloud was said to be downloading, or was asked for: " + state())

        // The next activation asks for nothing, because nobody asked in this folder.
        await becomeActive()
        try require(store.waitingPaths == ["Later.pdf"] && !store.requestedDownloads && provider.requested == ["Atlas.pdf"],
                    "An activation asked iCloud for a newly chosen folder's PDF that nobody asked for: " + state())

        // Download is chosen here too, and then the PDF is asked for.
        await store.downloadWaitingPDFs()
        try require(store.waitingPaths == ["Later.pdf"] && store.requestedDownloads && provider.requested == ["Atlas.pdf", "Later.pdf"],
                    "Download in the newly chosen folder did not ask for its PDF: " + state())
        try require(try folderContents() == before, "Asking for downloads or choosing another folder changed the user's folders")
        print("PASS: a newly chosen folder's PDFs are not downloaded unless asked (the earlier folder's Download and its list are dropped as the folder is chosen, the next activation asks for nothing, Download there asks for that folder's PDF, and a refused choice keeps the download of the folder still chosen)")
    }

    /// A folder's error and its list of items that could not be read are about
    /// the folder that was chosen when they were set, or about a choice that was
    /// refused. Once a different folder is chosen the store holds neither, so the
    /// sidebar and Settings do not show the earlier folder's warning or its
    /// unreadable items while the new folder is first scanned. That scan then
    /// says what is true of the new folder. A folder chosen while a scan is
    /// running is not called a failure because of an error left from before it.
    private static func newlyChosenFolderDropsTheEarlierFoldersTrouble(_ area: URL) async throws {
        let first = area.appendingPathComponent("First"), second = area.appendingPathComponent("Second")
        try write("a kept paper", to: first.appendingPathComponent("Kept.pdf"))
        try write("a paper under a folder Sheaf cannot record", to: first.appendingPathComponent("a\\b").appendingPathComponent("A.pdf"))
        try write("a paper of the other folder", to: second.appendingPathComponent("Here.pdf"))
        func contents(of folder: URL) throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
        }
        let firstBefore = try contents(of: first), secondBefore = try contents(of: second)

        // Holds a scan of the second folder where it reads that folder's PDF.
        let gate = HashGate(folderName: second.lastPathComponent)
        // A check that fails must not leave a scan held.
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        func state(_ store: PDFLibraryStore) -> String {
            "folder \(store.folderName ?? "nil"), unreadable \(store.folderIssues.map(\.relativePath)), error \(store.folderError ?? "nil")"
        }
        /// Chooses the second folder with its first scan held where it reads
        /// Here.pdf, and requires that the store shows nothing of what came
        /// before, both while that scan is held and once it has ended.
        func chooseSecond(in store: PDFLibraryStore, after what: String) async throws {
            gate.hold("Here.pdf")
            let choosing = Task { await store.connectFolder(second) }
            try await eventually("The newly chosen folder's first scan did not read its PDF, after " + what) { gate.isHolding }
            try require(store.folderName == "Second" && store.isScanningFolder,
                        "The newly chosen folder's first scan was not held, after " + what + ": " + state(store))
            try require(store.folderIssues.isEmpty && store.folderError == nil,
                        "While a newly chosen folder was first scanned, the store still showed " + what + ": " + state(store))
            gate.release()
            try require(await choosing.value, "The other folder could not be chosen, after " + what + ": " + state(store))
            try require(!store.isScanningFolder && store.folderName == "Second" && store.folderIssues.isEmpty && store.folderError == nil,
                        "Once a newly chosen folder's first scan had ended, the store showed " + what + ": " + state(store))
            try require(store.documents.filter { !$0.isMissing }.map(\.relativePath) == ["Here.pdf"],
                        "The newly chosen folder was not scanned, after " + what + ": \(store.documents.map(\.relativePath))")
        }

        // (a) The first folder has a PDF Sheaf cannot record, and lists it. The
        // list is that folder's: it is gone as the second folder is chosen.
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(first), "The folder could not be chosen: " + (store.folderError ?? ""))
        try require(store.folderIssues.map(\.relativePath) == ["a\\b/A.pdf"] && store.folderError == nil,
                    "The first folder's PDF under a\\b was not listed as one that could not be read: " + state(store))
        try await chooseSecond(in: store, after: "the earlier folder's unreadable items")
        try require(store.documents.map(\.relativePath).sorted() == ["Here.pdf", "Kept.pdf"],
                    "Choosing another folder removed a record: \(store.documents.map(\.relativePath))")

        // (b) In a second library the first folder is chosen and then moved away,
        // as in Finder, so its next scan cannot open it and says so.
        let other = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("OtherLibrary"), fileServices: services)
        try require(await other.connectFolder(first), "The folder could not be chosen a second time: " + (other.folderError ?? ""))
        let moved = area.appendingPathComponent("Moved").appendingPathComponent("First")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: first, to: moved)
        await other.scanFolder()
        let cannotOpen = PDFFolder.FolderError.accessLost.localizedDescription
        try require(other.folderName == "First" && other.folderError == cannotOpen,
                    "A folder that was moved away did not say it can no longer be opened: " + state(other))

        // (c) A file is offered as the folder and refused, which says why. The
        // folder that worked is chosen next, and neither sentence is about it.
        let notAFile = PDFFolder.FolderError.notAFolder.localizedDescription
        try require(!(await other.connectFolder(moved.appendingPathComponent("Kept.pdf"))), "A file was accepted as the folder")
        try require(other.folderName == "First" && other.folderError == notAFile && notAFile != cannotOpen,
                    "A choice that was refused did not say why: " + state(other))
        try await chooseSecond(in: other, after: "the earlier folder's error and its unreadable items")

        // (d) A folder is chosen while a scan is running, with an error left from
        // a choice refused during that scan. The folder was chosen, so the choice
        // answers true, and the view goes on to read it and to add shared PDFs
        // that were waiting. The scan that follows lists that folder's own items.
        let third = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("ThirdLibrary"), fileServices: services)
        gate.hold("Here.pdf")
        let scanning = Task { await third.connectFolder(second) }
        try await eventually("A scan of the second folder did not read its PDF") { gate.isHolding }
        try require(!(await third.connectFolder(moved.appendingPathComponent("Kept.pdf"))), "A file was accepted as the folder during a scan")
        try require(third.folderName == "Second" && third.folderError == notAFile && gate.isHolding && third.isScanningFolder,
                    "A choice refused during a scan did not say why, or ended the scan: " + state(third))
        let chosen = await third.connectFolder(moved)
        try require(chosen && gate.isHolding && third.isScanningFolder,
                    "A folder chosen during a scan was called a failure because of an error left from before it: " + state(third))
        try require(third.folderName == "First" && third.folderIssues.isEmpty && third.folderError == nil,
                    "A folder chosen during a scan still showed the error left from before it: " + state(third))
        gate.release()
        _ = await scanning.value
        try require(!third.isScanningFolder && third.folderName == "First" && third.folderError == nil &&
                    third.folderIssues.map(\.relativePath) == ["a\\b/A.pdf"],
                    "The folder chosen during a scan was not scanned, or did not list its own unreadable item: " + state(third))
        try require(third.documents.map(\.relativePath) == ["Kept.pdf"] && third.documents.allSatisfy { !$0.isMissing },
                    "The folder chosen during a scan did not give its one record: \(third.documents.map(\.relativePath))")

        let firstAfter = try contents(of: moved), secondAfter = try contents(of: second)
        try require(firstAfter == firstBefore && secondAfter == secondBefore,
                    "Choosing another folder changed what is in the user's folders")
        print("PASS: a newly chosen folder does not show the earlier folder's error or unreadable items (the list of a folder with a PDF Sheaf cannot record, the error of a folder that was moved away and the error of a refused choice are all dropped as the folder is chosen, the new folder's first scan lists its own, and a folder chosen during a scan is not called a failure for an error left from before it)")
    }

    /// Stops the hashing of one named PDF directly inside the chosen folder until
    /// it is released, so a check can act while a scan is in progress. A file
    /// anywhere else, such as a shared PDF on its way in, is never held.
    private final class HashGate: Sendable {
        private struct State { var awaited: String?; var isHolding = false }
        private let folderName: String
        private let state = Mutex(State())
        private let opened = DispatchSemaphore(value: 0)

        init(folderName: String) { self.folderName = folderName }

        /// The next hash of this file in the folder waits for `release`.
        func hold(_ name: String) { state.withLock { $0.awaited = name } }

        var isHolding: Bool { state.withLock { $0.isHolding } }

        /// Lets a held hash continue. Does nothing when none is held.
        func release() {
            let wasHolding = state.withLock { state -> Bool in
                defer { state.awaited = nil; state.isHolding = false }
                return state.isHolding
            }
            if wasHolding { opened.signal() }
        }

        /// Called on the thread that is about to hash `url`.
        func pass(_ url: URL) {
            let held = state.withLock { state -> Bool in
                guard url.lastPathComponent == state.awaited,
                      url.deletingLastPathComponent().lastPathComponent == folderName else { return false }
                state.awaited = nil
                state.isHolding = true
                return true
            }
            if held { opened.wait() }
        }
    }

    /// Waits for something another task does, and fails instead of waiting forever.
    private static func eventually(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            try require(ContinuousClock.now < deadline, message)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func changingFoldersStopsAnImport(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), other = area.appendingPathComponent("Other")
        let source = area.appendingPathComponent("Incoming.pdf")
        try write("private", to: source)
        try write("unchanged", to: other.appendingPathComponent("Keep.pdf"))
        try write("original", to: files.appendingPathComponent("Original.pdf"))
        let gate = HashGate(folderName: files.lastPathComponent)
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        for batch in [false, true] {
            try require(await store.connectFolder(files), "Could not choose the first import folder")
            let destination = try await store.folder.folderLease()
            let name = batch ? "Batch.pdf" : "Single.pdf"
            try write(name, to: files.appendingPathComponent(name))
            gate.hold(name)
            let task = Task {
                if batch { return await store.addPDFs(from: [source])?.id }
                return await store.addPDF(from: source, suggestedName: "Incoming")?.id
            }
            try await eventually("The import did not reach the pre-copy scan") { gate.isHolding }
            try require(await store.connectFolder(other), "Could not switch folders during an import")
            gate.release()
            try require(await task.value == nil && store.errorMessage == PDFFolder.FolderError.destinationChanged.localizedDescription,
                        "The interrupted import returned a record or did not report the folder change")
            // Also cover a choice changed after the caller's last generation check.
            let identified = try await store.folder.identify(source)
            do {
                _ = try await store.folder.add(from: identified, to: destination, suggestedName: "Incoming", heldNames: [])
                throw Failure(description: "The writer accepted a stale destination")
            } catch PDFFolder.FolderError.destinationChanged {}
            try require(try FileManager.default.contentsOfDirectory(atPath: other.path) == ["Keep.pdf"]
                        && !FileManager.default.fileExists(atPath: files.appendingPathComponent("Incoming.pdf").path),
                        "An interrupted import wrote to a folder")
        }

        // The same name and bytes in the next folder cannot finish a previous copy's note.
        try require(await store.connectFolder(files), "Could not restore the first folder")
        try write("private", to: other.appendingPathComponent("Incoming.pdf"))
        let outcome = await store.addPDFReportingOutcome(from: source, suggestedName: "Incoming", context: "Private note") { _, _, _ in
            try require(await store.connectFolder(other), "Could not change folders after the copy")
        }
        guard case .copied(let path, _, _) = outcome, path == "Incoming.pdf" else {
            throw Failure(description: "Lost the earlier copy or claimed the other folder's record")
        }
        try require(try Data(contentsOf: files.appendingPathComponent(path)) == Data("private".utf8)
                    && store.documents.first(where: { $0.relativePath == path })?.context == "",
                    "A completed copy was lost or its note crossed into another folder")
        print("PASS: a folder choice during an add stops outstanding copies and keeps a previous copy's outcome")
    }

    /// Each case holds a scan on one PDF inside the folder, cancels the task that
    /// is waiting for that scan, and then lets the scan go on.
    private static func cancellationNeverReachesTheScan(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files")
        try write("in the folder from the start", to: files.appendingPathComponent("Present.pdf"))
        let shared = area.appendingPathComponent("Incoming/Shared.pdf")
        try write("a shared paper the folder does not have", to: shared)

        let gate = HashGate(folderName: files.lastPathComponent)
        // A check that fails must not leave a scan held.
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"), fileServices: services)
        try require(await store.connectFolder(files) && store.documents.count == 1, "Cancellation fixtures were not scanned")
        func paths() -> [String] { store.documents.map(\.relativePath).sorted() }
        func folderContents() throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted() }

        // (a) Cancelled while the scan before the copy is held: nothing is copied
        // or reported, and the scan still records the PDF it was reading.
        try write("put in the folder while the app was away", to: files.appendingPathComponent("Arrived.pdf"))
        let before = try folderContents()
        gate.hold("Arrived.pdf")
        let early = Task { await store.addPDF(from: shared, suggestedName: "Early")?.id }
        try await eventually("The scan before a save did not read the new PDF") { gate.isHolding }
        try require(store.isScanningFolder && paths() == ["Present.pdf"], "The scan before a save was not held")
        early.cancel()
        gate.release()
        try await eventually("The scan did not finish after its save was cancelled") { !store.isScanningFolder }
        try require(await early.value == nil, "A save cancelled before its copy returned a record")
        try require(store.errorMessage == nil, "A save cancelled before its copy reported an error: " + (store.errorMessage ?? ""))
        try require(try folderContents() == before, "A save cancelled before its copy still copied the PDF: \(try folderContents())")
        try require(paths() == ["Arrived.pdf", "Present.pdf"], "Cancelling a save cancelled the scan it was waiting for: \(paths())")

        // (b) Cancelled after the copy, while the scan that follows is held: the
        // store's own scan still gives the copied PDF its one record.
        gate.hold("Late.pdf")
        let late = Task { await store.addPDF(from: shared, suggestedName: "Late")?.id }
        try await eventually("The scan after a save's copy did not read the copied PDF") { gate.isHolding }
        try require(store.isScanningFolder && paths() == ["Arrived.pdf", "Present.pdf"] &&
                    (try folderContents()) == ["Arrived.pdf", "Late.pdf", "Present.pdf"],
                    "The save was not held between its copy and its record")
        late.cancel()
        gate.release()
        try await eventually("The scan did not finish after its save was cancelled") { !store.isScanningFolder }
        try require(await late.value == nil, "A save cancelled after its copy returned a record")
        try require(store.errorMessage == nil, "A save cancelled after its copy reported an error: " + (store.errorMessage ?? ""))
        let copies = store.documents.filter { $0.relativePath == "Late.pdf" }
        try require(copies.count == 1 && store.documents.count == 3,
                    "A PDF copied by a cancelled save did not get exactly one record from the store's own scan: \(paths())")
        let again = await store.addPDF(from: shared, suggestedName: "Late")
        try require(again === copies[0] && store.errorMessage == nil && store.documents.count == 3 &&
                    (try folderContents()) == ["Arrived.pdf", "Late.pdf", "Present.pdf"],
                    "Adding the PDF of a cancelled save again copied it twice or lost its record: \(try folderContents())")

        // (c) The task that started a scan is cancelled while another caller is
        // counting on one more pass. Both passes still run.
        try write("found by the first pass", to: files.appendingPathComponent("First.pdf"))
        gate.hold("First.pdf")
        let starter = Task { await store.scanFolder() }
        try await eventually("A scan did not read a new PDF") { gate.isHolding }
        // The folder was listed before the hold, so only another pass can find this file.
        try write("written during the first pass", to: files.appendingPathComponent("Second.pdf"))
        await store.scanFolder()
        try require(store.isScanningFolder && store.documents.count == 3, "A second caller did not leave the running scan to finish")
        starter.cancel()
        gate.release()
        try await eventually("The scan did not finish after the task that started it was cancelled") { !store.isScanningFolder }
        await starter.value
        try require(store.folderError == nil && store.errorMessage == nil,
                    "Cancelling the task that started a scan reported an error: " + (store.folderError ?? store.errorMessage ?? ""))
        try require(paths() == ["Arrived.pdf", "First.pdf", "Late.pdf", "Present.pdf", "Second.pdf"] &&
                    store.documents.allSatisfy { !$0.isMissing },
                    "Cancelling the task that started a scan ended it or dropped the rescan another caller asked for: \(paths())")
        print("PASS: cancelling a save or a caller never cancels the folder scan")
    }

    /// Makes reading the contents of chosen files fail, the way a locked or
    /// half-arrived file does, until the check lets them be read again.
    private final class UnreadableFiles: Sendable {
        private let names = Mutex<Set<String>>([])

        /// Each name is the file with the folder directly holding it, as in "Files/Paper.pdf".
        func set(_ names: Set<String>) { self.names.withLock { $0 = names } }

        func contains(_ url: URL) -> Bool {
            let name = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
            return names.withLock { $0.contains(name) }
        }
    }

    private static func freshShareReconciliation(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        let existing = files.appendingPathComponent("Original.pdf")
        try write("first version", to: existing)
        let change = Flag(), insert = Flag(), cancel = Flag()
        var services = PDFFolderFileServices.system
        services.coordinateWriting = { _, work in
            work()
            if change.isSet {
                change.set(false)
                try? Data("new 2".utf8).write(to: existing)
            }
            if insert.isSet {
                insert.set(false)
                try? Data("more 2".utf8).write(to: files.appendingPathComponent("Outside.pdf"))
            }
            if cancel.isSet {
                cancel.set(false)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let suite = "Sheaf.SharedReconciliation." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox, fileServices: services)
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "Could not connect share fixture")
        var scans = 0
        store.onScan = { scans += 1 }
        func share(_ prefix: String, count: Int) throws -> URL {
            let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString)
            let names = (1...count).map { "\($0)-\(prefix) \($0).pdf" }
            for (i, name) in names.enumerated() { try write("\(prefix) \(i + 1)", to: batch.appendingPathComponent(name)) }
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: "Keep once", filenames: names))
                .write(to: batch.appendingPathComponent("manifest.json"))
            return batch
        }
        let quiet = try share("Paper", count: 20)
        await session.addSharedItems()
        try require(scans == 2 && store.documents.filter { $0.context == "Keep once" }.count == 20 &&
                    !FileManager.default.fileExists(atPath: quiet.path), "20 fresh PDFs needed \(scans) scans or lost notes")

        change.set(true)
        _ = try share("new", count: 2)
        await session.addSharedItems()
        try require(!FileManager.default.fileExists(atPath: files.appendingPathComponent("new 2.pdf").path) &&
                    store.documents.first(where: { $0.relativePath == "Original.pdf" })?.context == "Keep once",
                    "An intervening edit produced a second copy")

        insert.set(true)
        _ = try share("more", count: 2)
        await session.addSharedItems()
        try require(!FileManager.default.fileExists(atPath: files.appendingPathComponent("more 2.pdf").path) &&
                    store.documents.first(where: { $0.relativePath == "Outside.pdf" })?.context == "Keep once",
                    "A PDF added by another writer was duplicated")

        cancel.set(true)
        let interrupted = try share("Pause", count: 3)
        await Task { await session.addSharedItems() }.value
        let progress = try await IntakeQueue(root: inbox).addedFiles(for: interrupted)
        try require(progress.count == 1 && progress[0].destination != nil,
                    "Cancellation lost the publication receipt or published another attachment")
        await session.addSharedItems()
        await session.addSharedItems()
        let resumed = store.documents.filter { $0.relativePath.hasPrefix("Pause ") }
        try require(resumed.count == 3 && resumed.allSatisfy { $0.context == "Keep once" } &&
                    !FileManager.default.fileExists(atPath: interrupted.path), "Resumption replayed a copy or note")

        let id = UUID(), mixedCase = inbox.appendingPathComponent(id.uuidString)
        let names = ["0-Report.pdf", "1-report.pdf"]
        for name in names { try write(name, to: mixedCase.appendingPathComponent(name)) }
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: names))
            .write(to: mixedCase.appendingPathComponent("manifest.json"))
        await session.addSharedItems()
        let reports = store.documents.map { PDFFolder.caseFolded($0.relativePath) }.filter { $0.hasPrefix("report") }
        try require(reports.sorted() == ["report 2.pdf", "report.pdf"], "A batch reused a folded file name")

        let marked = ["\u{301}Plate", "\u{200D}Sketch", "\u{200C}Chart", "\u{FE0F}Map"]
        let batchID = UUID(), batch = inbox.appendingPathComponent(batchID.uuidString)
        var attachments = [String]()
        for (index, stem) in marked.enumerated() {
            let name = IntakeEnvelope.attachmentFilename(index: index, stem: stem, pathExtension: "pdf")
            try require(PDFLibraryStore.sharedStem(name).utf8.elementsEqual(stem.utf8),
                        "The share position leaked into a name beginning with a mark")
            try write(stem, to: batch.appendingPathComponent(name))
            attachments.append(name)
        }
        try JSONEncoder().encode(IntakeEnvelope(id: batchID, context: "Figures", filenames: attachments))
            .write(to: batch.appendingPathComponent("manifest.json"))
        await session.addSharedItems()
        for stem in marked {
            let path = stem + ".pdf"
            let saved = store.documents.first { $0.relativePath == path }
            try require(try saved?.context == "Figures" && Data(contentsOf: files.appendingPathComponent(path)) == Data(stem.utf8),
                        "The attachment was not saved with its original name and contents")
        }
        try require(PDFLibraryStore.sharedStem("12-2026-Map.PDF") == "2026-Map" &&
                    PDFLibraryStore.sharedStem("A-Map.pdf") == "A-Map", "A share lost part of the original stem")

        // A rename from .txt to .pdf could otherwise go unnoticed during a copy.
        try write("outside", to: files.appendingPathComponent("Other.txt"))
        await store.scanFolder()
        let lease = try await store.folder.folderLease()
        let window = await store.folder.beginShare(in: lease)
        try require(window == nil, "A mixed folder reused a scan without covering every entry")
    }

    /// Drains a share inbox through a real session more than once, the way
    /// every activation does while one file of a batch cannot be added yet.
    private static func retriedShareBatchAddsEachFileOnce(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        // Two 4 by 4 pixel PNGs, each of one colour. Each becomes a one-page PDF.
        guard let blue = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR42mPQiDoBRwzEcQAOkhShn4L3fAAAAABJRU5ErkJggg=="),
              let green = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR42mPQWBAFRwzEcQDUYxIh6OvRBQAAAABJRU5ErkJggg==") else {
            throw Failure(description: "The synthetic images could not be made")
        }

        let unreadable = UnreadableFiles()
        let gate = HashGate(folderName: "Files")
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            if unreadable.contains(url) { throw CocoaError(.fileReadNoPermission) }
            return try PDFFolderFileServices.system.sha256(url)
        }
        let suite = "Sheaf.RetriedShareChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox, fileServices: services)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))

        /// Publishes a batch the way the share extension leaves one: its files and a manifest, under its id.
        func share(_ contents: [(name: String, data: Data)], note: String = "") throws -> String {
            let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
            for file in contents { try file.data.write(to: batch.appendingPathComponent(file.name)) }
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: note, filenames: contents.map(\.name)))
                .write(to: batch.appendingPathComponent("manifest.json"))
            return id.uuidString
        }
        func inFolder() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() }
        func inInbox() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: inbox.path).sorted() }
        func contents(_ name: String) throws -> Data { try Data(contentsOf: files.appendingPathComponent(name)) }
        func present() -> [String] { store.documents.filter { !$0.isMissing }.map(\.relativePath).sorted() }

        // (a) An image and a PDF are shared together. The PDF cannot be read on
        // the first drain only, so its batch is drained twice.
        let report = Data("a shared report".utf8)
        let first = try share([("0-Photo.png", blue), ("1-Report.pdf", report)])
        unreadable.set([first + "/1-Report.pdf"])
        await session.addSharedItems()
        try require(try inFolder() == ["Photo.pdf"] && present() == ["Photo.pdf"],
                    "The first drain did not add the image and nothing else: \(try inFolder())")
        let photo = try contents("Photo.pdf")
        try require(photo.starts(with: Data("%PDF".utf8)), "The shared image did not become a PDF")
        try require(try inInbox() == ["." + first + ".added.json", first],
                    "A batch whose PDF could not be added did not stay in the inbox with its list of added files: \(try inInbox())")
        let listed = try JSONDecoder().decode([IntakeQueue.AddedFile].self,
                                              from: Data(contentsOf: inbox.appendingPathComponent("." + first + ".added.json")))
        try require(listed == [.init(name: "0-Photo.png", path: "Photo.pdf", sha256: store.documents.first?.sha256 ?? "",
                                     noteSaved: true)],
                    "The list of added files did not name the image, where it was copied, and its contents: \(listed)")
        unreadable.set([])
        await session.addSharedItems()
        try require(try inFolder() == ["Photo.pdf", "Report.pdf"],
                    "A retried batch did not leave exactly one PDF made from the image and one shared PDF: \(try inFolder())")
        try require(try contents("Photo.pdf") == photo && contents("Report.pdf") == report && present() == ["Photo.pdf", "Report.pdf"],
                    "A retried batch changed a PDF it had added or did not record both: \(present())")
        try require(try inInbox().isEmpty, "A batch that was added in full left something in the inbox: \(try inInbox())")

        // (b) A PDF is copied into the folder, but the copy cannot be read yet, so
        // it has no record. Its batch waits, and no retry copies it again.
        let second = try share([("0-Waiting.pdf", Data("a paper whose record has to wait".utf8))], note: "Sent by Sam")
        unreadable.set(["Files/Waiting.pdf"])
        await session.addSharedItems()
        await session.addSharedItems()
        try require(try inFolder() == ["Photo.pdf", "Report.pdf", "Waiting.pdf"] && present() == ["Photo.pdf", "Report.pdf"],
                    "A PDF whose record was still to come was copied again or recorded unread: \(try inFolder())")
        try require(try inInbox() == ["." + second + ".added.json", second],
                    "A batch whose PDF had no record yet did not stay in the inbox with its list of added files: \(try inInbox())")
        unreadable.set([])
        await session.addSharedItems()
        try require(try inFolder() == ["Photo.pdf", "Report.pdf", "Waiting.pdf"] && present() == ["Photo.pdf", "Report.pdf", "Waiting.pdf"] &&
                    store.documents.first { $0.relativePath == "Waiting.pdf" }?.context == "Sent by Sam",
                    "A PDF that could be read at last did not get its one record and its shared note: \(try inFolder()) \(present())")
        try require(try inInbox().isEmpty, "A batch whose PDF got its record left something in the inbox: \(try inInbox())")

        // (c) The user deletes a copy before the rest of its batch can be added.
        // Sheaf does not put it back.
        let letter = Data("a shared letter".utf8)
        let third = try share([("0-Picture.png", green), ("1-Letter.pdf", letter)])
        unreadable.set([third + "/1-Letter.pdf"])
        await session.addSharedItems()
        try require(try inFolder() == ["Photo.pdf", "Picture.pdf", "Report.pdf", "Waiting.pdf"] &&
                    inInbox() == ["." + third + ".added.json", third],
                    "The third batch did not add its image and wait: \(try inFolder()) \(try inInbox())")
        try FileManager.default.removeItem(at: files.appendingPathComponent("Picture.pdf"))
        // An activation scans the folder before it drains the inbox.
        await store.scanFolder()
        unreadable.set([])
        await session.addSharedItems()
        try require(try inFolder() == ["Letter.pdf", "Photo.pdf", "Report.pdf", "Waiting.pdf"] && contents("Letter.pdf") == letter,
                    "A copy the user deleted was put back, or the rest of its batch was not added: \(try inFolder())")
        try require(present() == ["Letter.pdf", "Photo.pdf", "Report.pdf", "Waiting.pdf"] && store.documents.count == 5,
                    "A deleted copy's record was removed, or a PDF was recorded twice: \(present())")
        try require(try inInbox().isEmpty, "A batch with a deleted copy left something in the inbox: \(try inInbox())")

        // (d) A waiting batch that no longer matches its manifest is set aside,
        // and its list of added files goes with it.
        let fourth = try share([("0-Memo.pdf", Data("a shared memo".utf8)), ("1-Minutes.pdf", Data("shared minutes".utf8))])
        unreadable.set([fourth + "/1-Minutes.pdf"])
        await session.addSharedItems()
        try require(try inInbox() == ["." + fourth + ".added.json", fourth],
                    "The fourth batch did not wait with its list of added files: \(try inInbox())")
        try Data("not in the manifest".utf8).write(to: inbox.appendingPathComponent(fourth).appendingPathComponent("Stray.pdf"))
        unreadable.set([])
        await session.addSharedItems()
        try require(try inInbox() == [".Review"] && inFolder() == ["Letter.pdf", "Memo.pdf", "Photo.pdf", "Report.pdf", "Waiting.pdf"],
                    "A batch that was set aside left its list of added files, or more of it was added: \(try inInbox()) \(try inFolder())")

        let review = inbox.appendingPathComponent(".Review")
        let heldShares = try await session.heldShares()
        guard let heldShare = heldShares.first, heldShares.count == 1, heldShare.recordedCopies == 1 else {
            throw Failure(description: "Settings lost the partial share")
        }
        let heldProgress = review.appendingPathComponent(heldShare.id.uuidString).appendingPathComponent("progress.json")
        let copied = try JSONDecoder().decode([IntakeQueue.AddedFile].self, from: Data(contentsOf: heldProgress))
        try require(copied.map(\.path) == ["Memo.pdf"], "Quarantine discarded original progress")
        let active = inbox.appendingPathComponent("." + UUID().uuidString)
        try write("still writing", to: active.appendingPathComponent("0-Staging.pdf"))
        try require(try await session.heldShares().count == 1, "Review adopted live extension staging")
        try FileManager.default.removeItem(at: active)

        // (e) A copy is written down before the scan that follows it, so an app
        // that ends during that scan does not convert or copy the file again.
        let held = try share([("0-Held.pdf", Data("a paper whose scan is held".utf8))])
        gate.hold("Held.pdf")
        let draining = Task { @MainActor in await session.addSharedItems() }
        try await eventually("The scan after a shared PDF's copy did not read the copy") { gate.isHolding }
        let duringScan = (try? JSONDecoder().decode([IntakeQueue.AddedFile].self,
            from: Data(contentsOf: inbox.appendingPathComponent("." + held + ".added.json")))) ?? []
        gate.release()
        await draining.value
        try require(duringScan.map(\.name) == ["0-Held.pdf"] && duringScan.first?.path == "Held.pdf",
                    "A shared PDF was in the folder but not yet written down while its scan ran: \(duringScan)")
        try require(try inInbox() == [".Review"] && inFolder().contains("Held.pdf"),
                    "The share whose scan was held did not finish: \(try inInbox())")

        // A new copy with identical bytes is a different place for personal notes.
        let original = Data("two indistinguishable copies".utf8)
        let partly = try share([("0-Original.pdf", original), ("1-Later.pdf", Data("held back".utf8))],
                               note: "For the original")
        unreadable.set([partly + "/1-Later.pdf"])
        await session.addSharedItems()
        let reopened = IntakeQueue(root: inbox)
        let receipt = try await reopened.addedFiles(for: inbox.appendingPathComponent(partly, isDirectory: true))
        try require(receipt.count == 1 && receipt.first?.noteSaved == true, "A saved note was still pending on disk")
        try original.write(to: files.appendingPathComponent("Newer.pdf"))
        await store.scanFolder()
        func notes(_ path: String) -> String? { store.documents.first { $0.relativePath == path }?.context }
        try require(notes("Original.pdf") == "For the original" && notes("Newer.pdf") == "",
                    "The duplicate did not start with separate notes")
        unreadable.set([])
        await session.addSharedItems()
        try require(try inInbox() == [".Review"] && notes("Original.pdf") == "For the original" &&
                    notes("Newer.pdf") == "" && notes("Later.pdf") == "For the original",
                    "A completed attachment was annotated again on retry")

        // Old receipts have only the name, path and digest. The original path wins.
        let legacy = try share([("0-Original.pdf", original)], note: "Legacy note")
        let oldList = [["name": "0-Original.pdf", "path": "Original.pdf", "sha256": receipt[0].sha256]]
        try JSONEncoder().encode(oldList).write(to: inbox.appendingPathComponent("." + legacy + ".added.json"))
        let before = try inFolder()
        await session.addSharedItems()
        try require(try inFolder() == before && inInbox() == [".Review"] && notes("Newer.pdf") == "" &&
                    notes("Original.pdf") == "For the original\n\nLegacy note",
                    "An old receipt picked the newest digest match or copied the file again")

        // The first scan cannot read this new copy. Before retry it moves and a duplicate appears.
        let pending = Data("waiting for a note".utf8)
        let waiting = try share([("0-Pending.pdf", pending)], note: "Unfinished note")
        unreadable.set(["Files/Pending.pdf"])
        await session.addSharedItems()
        let moved = files.appendingPathComponent("Moved.pdf")
        try FileManager.default.moveItem(at: files.appendingPathComponent("Pending.pdf"), to: moved)
        let alternative = files.appendingPathComponent("Alternative.pdf")
        try pending.write(to: alternative)
        unreadable.set([])
        await store.scanFolder()
        let ambiguous = try inFolder()
        await session.addSharedItems()
        try require(try inFolder() == ambiguous && inInbox().contains(waiting) &&
                    notes("Moved.pdf") == "" && notes("Alternative.pdf") == "",
                    "An ambiguous move assigned a note or finished the share")
        try FileManager.default.removeItem(at: alternative)
        let replacement = Data("another PDF now uses the old path".utf8)
        try replacement.write(to: files.appendingPathComponent("Pending.pdf"))
        await session.addSharedItems()
        try require(try inInbox() == [".Review"] && notes("Moved.pdf") == "Unfinished note" &&
                    contents("Moved.pdf") == pending && notes("Pending.pdf") == "" &&
                    contents("Pending.pdf") == replacement && inFolder().count == ambiguous.count,
                    "A verified unique move did not finish the pending note exactly once")

        // Without a file identity, the lone surviving duplicate cannot prove a move.
        let uncertain = try share([("0-Original.pdf", original)], note: "Keep pending")
        try JSONEncoder().encode(oldList).write(to: inbox.appendingPathComponent("." + uncertain + ".added.json"))
        try FileManager.default.removeItem(at: files.appendingPathComponent("Original.pdf"))
        await session.addSharedItems()
        try require(try inInbox().contains(uncertain) && notes("Newer.pdf") == "" &&
                    !inFolder().contains("Original.pdf"), "A legacy receipt mistook an unrelated copy for a move")
        try original.write(to: files.appendingPathComponent("Original.pdf"))
        await session.addSharedItems()
        try require(try inInbox() == [".Review"] && notes("Newer.pdf") == "" &&
                    notes("Original.pdf") == "For the original\n\nLegacy note\n\nKeep pending",
                    "The original path did not resolve a pending legacy receipt")
        // A receipt that cannot be trusted is different from a fresh batch.
        // In particular, retrying the entire share would restore a removed PDF.
        let damaged = try share([("0-Done.pdf", Data("done".utf8)), ("1-Next.pdf", Data("next".utf8))], note: "Retry")
        unreadable.set([damaged + "/1-Next.pdf"])
        await session.addSharedItems()
        let progress = inbox.appendingPathComponent("." + damaged + ".added.json")
        let intact = try Data(contentsOf: progress)
        let saved = try JSONDecoder().decode([IntakeQueue.AddedFile].self, from: intact)
        try require(saved.count == 1 && saved[0].noteSaved == true, "Missing progress for a partial share")
        try FileManager.default.removeItem(at: files.appendingPathComponent("Done.pdf"))
        await store.scanFolder()
        unreadable.set([])
        let healthy = try share([("0-Healthy.pdf", Data("independent".utf8))], note: "Other share")
        let expected = (try inFolder() + ["Healthy.pdf"]).sorted()
        let bad = IntakeQueue.AddedFile(name: "0-Done.pdf", path: "Done.pdf", sha256: "short")
        let stray = IntakeQueue.AddedFile(name: "9-Other.pdf", path: "Other.pdf", sha256: saved[0].sha256)
        let problems = try [Data("[{".utf8), Data("[]".utf8), JSONEncoder().encode([bad]),
                            JSONEncoder().encode([stray]), JSONEncoder().encode(saved + saved)]
        for problem in problems {
            try problem.write(to: progress, options: .atomic)
            await session.addSharedItems()
            try require(try inFolder() == expected && !inInbox().contains(healthy) && inInbox().contains(damaged) &&
                        Data(contentsOf: progress) == problem && notes("Healthy.pdf") == "Other share" &&
                        session.sharedItemsMessage?.contains("couldn’t verify") == true,
                        "An uncertain receipt replayed a PDF, was overwritten or blocked another share")
        }
        try intact.write(to: progress, options: .atomic)
        await session.addSharedItems()
        try require(try inFolder() == (expected + ["Next.pdf"]).sorted() && notes("Next.pdf") == "Retry" &&
                    inInbox() == [".Review"] && session.sharedItemsMessage == nil,
                    "Recovering a receipt did not finish only its outstanding file")
        print("PASS: damaged progress retains a share without replaying a removed file or blocking healthy shares")
        print("PASS: retried notes stay on their own PDF, including old receipts, duplicate contents and moved files")
        await session.indexer.stop()
        print("PASS: a retried share batch adds each file once")
    }

    /// A scan finishes while the folder cannot take it. The session keeps it in
    /// the share inbox and adds it once the folder is back.
    private static func scanThatCannotBeAddedIsKept(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        // Stands in for the scanner's temporary PDF; nothing here parses it.
        let scan = area.appendingPathComponent("Scanner/Scan.pdf")
        let scanned = Data("a scanned paper the folder could not take".utf8)
        try FileManager.default.createDirectory(at: scan.deletingLastPathComponent(), withIntermediateDirectories: true)
        try scanned.write(to: scan)

        let suite = "Sheaf.KeptScanChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        await store.disconnectFolder()
        try require(store.folderName == nil, "The folder was not disconnected")

        func inFolder() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() }
        func inInbox() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: inbox.path).sorted() }
        func present() -> [String] { store.documents.filter { !$0.isMissing }.map(\.relativePath).sorted() }

        // (a) With no folder, the scan is kept as one published batch holding its bytes.
        let outcome = await session.addScan(from: scan, suggestedName: "Scan 20 Nov 2026")
        guard case .kept = outcome else { throw Failure(description: "A scan the folder could not take was not kept: \(outcome)") }
        try require(outcome.isSafe, "A kept scan was not reported safe to discard")
        let batches = try inInbox()
        try require(batches.count == 1 && UUID(uuidString: batches[0]) != nil,
                    "A kept scan did not leave exactly one published batch in the inbox: \(batches)")
        let batch = inbox.appendingPathComponent(batches[0], isDirectory: true)
        try require(try FileManager.default.contentsOfDirectory(atPath: batch.path).sorted() == ["0-Scan 20 Nov 2026.pdf", "manifest.json"],
                    "The kept scan's batch does not hold one file named for the scan and its manifest: \(try FileManager.default.contentsOfDirectory(atPath: batch.path))")
        try require(try Data(contentsOf: batch.appendingPathComponent("0-Scan 20 Nov 2026.pdf")) == scanned,
                    "The kept scan's batch does not hold the scan's bytes")
        let validated = try await IntakeQueue(root: inbox).validate(batch)
        try require(validated.envelope.filenames == ["0-Scan 20 Nov 2026.pdf"] && validated.envelope.context.isEmpty,
                    "The kept scan's manifest does not list the scan alone: \(validated.envelope.filenames)")
        try require(session.sharedItemsMessage == "The scan is kept in Sheaf and will be added to your folder when it is available.",
                    "A kept scan did not say it is kept: \(session.sharedItemsMessage ?? "nil")")
        try require(store.errorMessage == nil, "A kept scan still showed the folder's failure: " + (store.errorMessage ?? ""))
        try require(try inFolder().isEmpty && store.documents.isEmpty, "A scan with no folder reached the folder or the library")
        try require(try Data(contentsOf: scan) == scanned, "Keeping a scan changed the scanner's own file")

        // (b) Once the folder is back, the kept scan is added to it once and leaves the inbox.
        try require(await store.connectFolder(files), "The folder could not be chosen again: " + (store.folderError ?? ""))
        await session.addSharedItems()
        try require(try inFolder() == ["Scan 20 Nov 2026.pdf"] && present() == ["Scan 20 Nov 2026.pdf"],
                    "The kept scan was not added to the folder once: \(try inFolder()) \(present())")
        try require(try Data(contentsOf: files.appendingPathComponent("Scan 20 Nov 2026.pdf")) == scanned,
                    "The kept scan's PDF in the folder does not hold the scan's bytes")
        try require(try inInbox().isEmpty, "An added scan left something in the inbox: \(try inInbox())")
        try require(session.sharedItemsMessage == nil, "The kept-scan message stayed after the scan was added")
        await session.addSharedItems()
        try require(try inFolder() == ["Scan 20 Nov 2026.pdf"] && store.documents.count == 1,
                    "Adding shared items again added the scan a second time: \(try inFolder())")

        // (c) With the folder usable, a scan goes straight to the folder and the inbox stays empty.
        let direct = area.appendingPathComponent("Scanner/Direct.pdf")
        try Data("a scan the folder can take".utf8).write(to: direct)
        let added = await session.addScan(from: direct, suggestedName: "Direct scan")
        guard case .added(let record) = added, record.relativePath == "Direct scan.pdf" else {
            throw Failure(description: "A scan the folder could take was not added to it: \(added)")
        }
        try require(try inInbox().isEmpty && inFolder() == ["Direct scan.pdf", "Scan 20 Nov 2026.pdf"],
                    "A scan added to the folder was also kept in the inbox: \(try inInbox())")

        // (d) A scan whose save was cancelled is not kept.
        await store.disconnectFolder()
        let late = area.appendingPathComponent("Scanner/Cancelled.pdf")
        try Data("a scan whose save was cancelled".utf8).write(to: late)
        let cancelled = Task { @MainActor in await session.addScan(from: late, suggestedName: "Cancelled scan").isSafe }
        cancelled.cancel()
        try require(await cancelled.value == false, "A cancelled scan was reported safe to discard")
        try require(try inInbox().isEmpty, "A cancelled scan left something in the inbox: \(try inInbox())")
        try require(try inFolder() == ["Direct scan.pdf", "Scan 20 Nov 2026.pdf"], "A cancelled scan reached the folder")
        try require(store.errorMessage == nil, "A kept or cancelled scan left an alert waiting: " + (store.errorMessage ?? ""))

        // (e) With no inbox to keep it in, a scan the folder cannot take is not
        // reported safe, and the folder's failure is still there to be shown.
        let bare = try SheafSession(storageDirectory: area.appendingPathComponent("NoInboxLibrary"),
                                    preferences: UserDefaults(suiteName: suite)!, intakeDirectory: nil)
        bare.indexer.pause()
        let unkept = await bare.addScan(from: late, suggestedName: "Unkept scan")
        try require(!unkept.isSafe && bare.store.errorMessage != nil,
                    "A scan with nowhere to go was reported safe, or its failure was hidden")
        await bare.indexer.stop()
        await session.indexer.stop()
        print("PASS: a scan that cannot be added is kept and added later")
    }

    /// A switch the file services read from any thread.
    private final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock { $0 } }
        func set(_ on: Bool) { value.withLock { $0 = on } }
    }

    /// Shares a PDF while the chosen folder can no longer be opened, then returns
    /// to the app twice while it stays that way, through a real session with a
    /// temporary inbox and folder. The sidebar already names the folder's
    /// trouble, so no alert repeats it; the shared PDF is said to be waiting.
    private static func sharedItemsWaitForTheFolderWithoutAnAlert(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), away = area.appendingPathComponent("Away")
        let inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let lost = Flag()
        var services = PDFFolderFileServices.system
        services.resolveBookmark = { data in
            if lost.isSet { throw CocoaError(.fileNoSuchFile) }
            return try PDFFolderFileServices.system.resolveBookmark(data)
        }
        let suite = "Sheaf.SharedWaitingChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox, fileServices: services)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        lost.set(true)
        try FileManager.default.moveItem(at: files, to: away)

        let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        let paper = Data("a paper shared while the folder was away".utf8)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
        try paper.write(to: batch.appendingPathComponent("0-Paper.pdf"))
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: ["0-Paper.pdf"]))
            .write(to: batch.appendingPathComponent("manifest.json"))
        func inInbox() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: inbox.path).sorted() }

        for activation in 1...2 {
            await session.becameActive()
            try require(store.errorMessage == nil,
                        "Activation \(activation) asked for an alert while a share waited: " + (store.errorMessage ?? ""))
            try require(store.folderError != nil, "Activation \(activation) did not say the folder cannot be opened")
            try require(session.sharedItemsMessage == "1 shared item is waiting to be added to your folder.",
                        "Activation \(activation) did not say the shared PDF is waiting: \(session.sharedItemsMessage ?? "nil")")
            try require(try inInbox() == [id.uuidString],
                        "Activation \(activation) did not keep the batch in the inbox: \(try inInbox())")
        }

        // Once the folder is back, the PDF is added once and nothing is said to be waiting.
        try FileManager.default.moveItem(at: away, to: files)
        lost.set(false)
        await session.becameActive()
        await session.indexer.stop()
        let inFolder = try FileManager.default.contentsOfDirectory(atPath: files.path).sorted()
        try require(inFolder == ["Paper.pdf"] && (try Data(contentsOf: files.appendingPathComponent("Paper.pdf"))) == paper,
                    "The shared PDF was not added to the folder once it was back: \(inFolder)")
        try require(try inInbox().isEmpty, "An added share left something in the inbox: \(try inInbox())")
        try require(store.errorMessage == nil, "Adding the share once the folder was back asked for an alert: " + (store.errorMessage ?? ""))
        try require(session.sharedItemsMessage == nil,
                    "The waiting line stayed after the share was added: \(session.sharedItemsMessage ?? "nil")")
        print("PASS: shared items that cannot be added yet wait without an alert, say they are waiting, and are added once the folder is back")
    }

    /// A shared PDF is copied into the folder, but the copy cannot be read yet,
    /// so it has no record. It is in the folder, and the line says so on the
    /// drain that copied it and at each later activation, never that it is
    /// waiting to be added there. Once another folder is chosen and nothing is
    /// left in the inbox, the line goes away.
    private static func sharedPDFInTheFolderIsSaidToBeThere(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), other = area.appendingPathComponent("Other")
        let inbox = area.appendingPathComponent("Inbox")
        for folder in [files, other, inbox] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let unreadable = UnreadableFiles()
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            if unreadable.contains(url) { throw CocoaError(.fileReadNoPermission) }
            return try PDFFolderFileServices.system.sha256(url)
        }
        let suite = "Sheaf.SharedInFolderChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox, fileServices: services)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))

        /// Publishes a one-PDF batch the way the share extension leaves one, and returns its id.
        func share(_ name: String, _ text: String) throws -> String {
            let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
            try Data(text.utf8).write(to: batch.appendingPathComponent(name))
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: [name]))
                .write(to: batch.appendingPathComponent("manifest.json"))
            return id.uuidString
        }
        func contents(of folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
        func line() -> String { session.sharedItemsMessage ?? "nil" }

        // (a) The copy is made and cannot be read back. The store's own sentence
        // for that says what the line says, so it is neither an alert nor said twice.
        let first = try share("0-Waiting.pdf", "a paper whose record has to wait")
        unreadable.set(["Files/Waiting.pdf"])
        await session.addSharedItems()
        try require(try contents(of: files) == ["Waiting.pdf"] && store.documents.isEmpty && contents(of: inbox).contains(first),
                    "The shared PDF was not copied once and left without a record: \(try contents(of: files)) \(store.documents.map(\.relativePath))")
        let one = "1 shared PDF is in your folder, but its library entry is still waiting."
        try require(session.sharedItemsMessage == one, "A PDF that was copied into the folder was not said to be in it: \(line())")
        try require(store.errorMessage == nil, "A PDF that was copied into the folder asked for an alert: " + (store.errorMessage ?? ""))
        // A later activation finds the copy still unread, and says the same.
        await session.becameActive()
        try require(session.sharedItemsMessage == one, "An activation did not say the PDF is in the folder: \(line())")
        try require(store.errorMessage == nil, "An activation asked for an alert for a PDF in the folder: " + (store.errorMessage ?? ""))

        // (b) A second PDF goes the same way, and a third cannot be read where it
        // waits in the inbox. Only the third is waiting to be added, and only its reason is given.
        _ = try share("0-Second.pdf", "a second paper whose record has to wait")
        let third = try share("0-Third.pdf", "a paper that cannot be read in the inbox yet")
        unreadable.set(["Files/Waiting.pdf", "Files/Second.pdf", third + "/0-Third.pdf"])
        await session.becameActive()
        let two = "2 shared PDFs are in your folder, but their library entries are still waiting."
        let both = "1 shared item is waiting to be added to your folder. " + CocoaError(.fileReadNoPermission).localizedDescription + " " + two
        try require(try contents(of: files) == ["Second.pdf", "Waiting.pdf"], "The second PDF was not copied once: \(try contents(of: files))")
        try require(session.sharedItemsMessage == both,
                    "The line did not tell the PDF that is waiting from the two in the folder: \(line())")
        try require(store.errorMessage == nil, "A drain that left three PDFs waiting asked for an alert: " + (store.errorMessage ?? ""))
        unreadable.set(["Files/Waiting.pdf", "Files/Second.pdf"])
        await session.becameActive()
        try require(try contents(of: files) == ["Second.pdf", "Third.pdf", "Waiting.pdf"] && store.documents.map(\.relativePath) == ["Third.pdf"],
                    "The third PDF was not added once it could be read: \(try contents(of: files))")
        try require(session.sharedItemsMessage == "Added 1 PDF. " + two,
                    "The line did not say one PDF was added and two are in the folder: \(line())")

        // (c) Another folder is chosen, as the folder picker does it. The two copies
        // are not in it and Sheaf does not put them there, so their batches leave the
        // inbox with nothing added and nothing waiting.
        try require(await store.connectFolder(other), "The other folder could not be chosen: " + (store.folderError ?? ""))
        await session.addSharedItems()
        await session.indexer.stop()
        try require(try contents(of: inbox).isEmpty && contents(of: other).isEmpty,
                    "Choosing another folder did not empty the inbox, or copied a PDF again: \(try contents(of: inbox)) \(try contents(of: other))")
        try require(try contents(of: files) == ["Second.pdf", "Third.pdf", "Waiting.pdf"],
                    "Choosing another folder changed the first one: \(try contents(of: files))")
        try require(session.sharedItemsMessage == nil, "The line still said something was waiting when nothing was: \(line())")
        try require(store.errorMessage == nil, "Choosing another folder asked for an alert: " + (store.errorMessage ?? ""))
        print("PASS: a shared PDF that is in the folder without its library entry is said to be in the folder, and the line goes once nothing is waiting")
    }

    /// A shared PDF is copied into the folder while the copy cannot be read, so
    /// its batch waits. What the next activation does with that batch follows
    /// what became of the copy. A copy the user replaced, with another PDF or
    /// with a folder of the same name, is gone: the batch leaves the inbox,
    /// nothing is copied again, and what is there now is left as it is, without
    /// the shared note. A copy that went back to iCloud is still the copy: its
    /// batch waits, and the PDF gets its record and the note once it is downloaded again.
    private static func retriedShareFollowsWhatBecameOfItsCopy(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let unreadable = UnreadableFiles()
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            if unreadable.contains(url) { throw CocoaError(.fileReadNoPermission) }
            return try PDFFolderFileServices.system.sha256(url)
        }
        let suite = "Sheaf.RetriedShareCopyChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox, fileServices: services)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))

        // Typed in the share sheet with each of the three PDFs.
        let note = "Read on the train"
        let one = "1 shared PDF is in your folder, but its library entry is still waiting."
        func contents(of folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
        func line() -> String { session.sharedItemsMessage ?? "nil" }
        /// Every record, with its notes.
        func records() -> [String] { store.documents.map { $0.relativePath + " note:" + $0.context }.sorted() }
        func alert() -> String { store.errorMessage ?? "nil" }

        /// Shares one PDF with the note, the way the share extension leaves a
        /// batch, and becomes active while its copy cannot be read back. The copy
        /// is made once and written down, it has no record, and its batch waits
        /// in the inbox. Returns the batch's id.
        func shareWhoseCopyWaits(_ name: String, _ data: Data) async throws -> String {
            let folderBefore = try contents(of: files), recordsBefore = records()
            let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
            try data.write(to: batch.appendingPathComponent("0-" + name))
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: note, filenames: ["0-" + name]))
                .write(to: batch.appendingPathComponent("manifest.json"))
            unreadable.set(["Files/" + name])
            await session.becameActive()
            try require(try contents(of: files) == (folderBefore + [name]).sorted() &&
                        Data(contentsOf: files.appendingPathComponent(name)) == data && records() == recordsBefore,
                        "\(name) was not copied once and left without a record: \(try contents(of: files)) \(records())")
            try require(try contents(of: inbox) == ["." + id.uuidString + ".added.json", id.uuidString],
                        "The batch of \(name) did not wait in the inbox with its copy written down: \(try contents(of: inbox))")
            try require(session.sharedItemsMessage == one && store.errorMessage == nil,
                        "\(name) was not said to be in the folder, or asked for an alert: \(line()), alert \(alert())")
            return id.uuidString
        }

        // (a) The user puts another PDF where the copy was. The copy is gone, so
        // its batch leaves the inbox. The other PDF is the user's own: it is not
        // changed, nothing is copied beside it, and the note is not given to it.
        _ = try await shareWhoseCopyWaits("Replaced.pdf", Data("a shared paper that the user replaces".utf8))
        let replaced = files.appendingPathComponent("Replaced.pdf")
        let replacement = Data("another paper, put where the shared copy was".utf8)
        try FileManager.default.removeItem(at: replaced)
        try replacement.write(to: replaced)
        unreadable.set([])
        await session.becameActive()
        try require(try contents(of: inbox).isEmpty,
                    "A batch whose copy was replaced by another PDF stayed in the inbox: \(try contents(of: inbox)), line \(line())")
        try require(session.sharedItemsMessage == nil && store.errorMessage == nil,
                    "A copy replaced by another PDF was still said to be waiting, or asked for an alert: \(line()), alert \(alert())")
        try require(try contents(of: files) == ["Replaced.pdf"] && Data(contentsOf: replaced) == replacement,
                    "The shared PDF was copied again, or the PDF that replaced its copy was changed: \(try contents(of: files))")
        try require(records() == ["Replaced.pdf note:"],
                    "The PDF that replaced the copy did not get its own record without the shared note: \(records())")

        // (b) A folder of the same name is where the copy was. That is not the copy either.
        _ = try await shareWhoseCopyWaits("Folder.pdf", Data("a shared paper that gives way to a folder".utf8))
        let folderInPlace = files.appendingPathComponent("Folder.pdf")
        let kept = "kept in the folder that took the copy's name"
        try FileManager.default.removeItem(at: folderInPlace)
        try write(kept, to: folderInPlace.appendingPathComponent("Kept.txt"))
        unreadable.set([])
        await session.becameActive()
        try require(try contents(of: inbox).isEmpty,
                    "A batch whose copy was replaced by a folder stayed in the inbox: \(try contents(of: inbox)), line \(line())")
        try require(session.sharedItemsMessage == nil && store.errorMessage == nil,
                    "A copy replaced by a folder was still said to be waiting, or asked for an alert: \(line()), alert \(alert())")
        try require(try contents(of: files) == ["Folder.pdf", "Replaced.pdf"] && contents(of: folderInPlace) == ["Kept.txt"] &&
                    Data(contentsOf: folderInPlace.appendingPathComponent("Kept.txt")) == Data(kept.utf8),
                    "The shared PDF was copied again, or the folder that replaced its copy was changed: \(try contents(of: files))")
        try require(records() == ["Replaced.pdf note:"],
                    "A copy replaced by a folder changed the records, or gave the shared note to another PDF: \(records())")

        // (c) The copy goes back to iCloud, shown the way an older system shows a
        // PDF that is not downloaded. It is still the copy, so its batch waits.
        let cloud = Data("a shared paper that goes back to iCloud".utf8)
        let third = try await shareWhoseCopyWaits("Cloud.pdf", cloud)
        let copy = files.appendingPathComponent("Cloud.pdf"), placeholder = files.appendingPathComponent(".Cloud.pdf.icloud")
        try FileManager.default.removeItem(at: copy)
        try Data("stands in for a PDF that is not downloaded".utf8).write(to: placeholder)
        // Nothing is unreadable now: the batch waits only because the copy is in iCloud.
        unreadable.set([])
        await session.becameActive()
        try require(store.waitingPaths == ["Cloud.pdf"], "The copy in iCloud was not listed as not downloaded: \(store.waitingPaths)")
        try require(try contents(of: inbox) == ["." + third + ".added.json", third],
                    "A batch whose copy went back to iCloud did not stay in the inbox: \(try contents(of: inbox))")
        try require(session.sharedItemsMessage == one && store.errorMessage == nil,
                    "A copy in iCloud was not said to be in the folder, or asked for an alert: \(line()), alert \(alert())")
        try require(try contents(of: files) == [".Cloud.pdf.icloud", "Folder.pdf", "Replaced.pdf"] && records() == ["Replaced.pdf note:"],
                    "A copy in iCloud was copied again or recorded unread: \(try contents(of: files)) \(records())")
        // The PDF is downloaded again. It gets its record with the note, and its batch leaves the inbox.
        try FileManager.default.removeItem(at: placeholder)
        try cloud.write(to: copy)
        await session.becameActive()
        await session.indexer.stop()
        try require(records() == ["Cloud.pdf note:" + note, "Replaced.pdf note:"],
                    "The PDF that came back from iCloud did not get its one record with the shared note: \(records())")
        try require(try contents(of: inbox).isEmpty, "A batch whose PDF came back from iCloud stayed in the inbox: \(try contents(of: inbox))")
        try require(try contents(of: files) == ["Cloud.pdf", "Folder.pdf", "Replaced.pdf"] && Data(contentsOf: copy) == cloud &&
                    Data(contentsOf: replaced) == replacement,
                    "The PDF that came back from iCloud was copied again, or a PDF in the folder was changed: \(try contents(of: files))")
        try require(session.sharedItemsMessage == nil && store.errorMessage == nil,
                    "The line still said something was waiting when nothing was, or an alert was asked for: \(line()), alert \(alert())")
        print("PASS: a retried share follows what became of its copy (a copy replaced by another PDF, or by a folder of the same name, is not copied again and its batch leaves the inbox, with the line gone and the shared note given to nothing; a copy that went back to iCloud keeps its batch waiting, and gets its record and its shared note once it is downloaded again)")
    }

    private static func notesWaitForPublishingFolder(_ area: URL) async throws {
        let files = area.appendingPathComponent("Original"), other = area.appendingPathComponent("Second")
        let library = area.appendingPathComponent("Library"), inbox = area.appendingPathComponent("Inbox")
        let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString), manager = FileManager.default
        try manager.createDirectory(at: files, withIntermediateDirectories: true)
        try write("same", to: other.appendingPathComponent("Paper.pdf"))
        try write("same", to: batch.appendingPathComponent("0-Paper.pdf"))
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "Only for A", filenames: ["0-Paper.pdf"]))
            .write(to: batch.appendingPathComponent("manifest.json"))
        let suite = "Sheaf.Destination." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        func launch(_ services: PDFFolderFileServices = .system) throws -> SheafSession {
            let session = try SheafSession(storageDirectory: library, preferences: UserDefaults(suiteName: suite)!,
                                           intakeDirectory: inbox, fileServices: services)
            session.indexer.pause()
            return session
        }
        do {
            var services = PDFFolderFileServices.system
            services.sha256 = { url in
                if url.deletingLastPathComponent().lastPathComponent == "Original" { throw CocoaError(.fileReadNoPermission) }
                return try PDFFolderFileServices.system.sha256(url)
            }
            let session = try launch(services)
            try require(await session.store.connectFolder(files), "Could not choose A")
            await session.addSharedItems()
            try require(try manager.contentsOfDirectory(atPath: files.path) == ["Paper.pdf"], "A never got its copy")
            try require(await session.store.connectFolder(other), "Could not choose B")
        }
        let session = try launch()
        for _ in 0..<2 {
            await session.becameActive()
            try require(session.store.documents.first?.context == "" && manager.fileExists(atPath: batch.path) &&
                        session.sharedItemsMessage?.contains("Shared notes are waiting") == true,
                        "A matching PDF in B stole or lost the note")
        }
        let empty = area.appendingPathComponent("Empty")
        try manager.createDirectory(at: empty, withIntermediateDirectories: false)
        try require(await session.store.connectFolder(empty), "Could not choose empty folder")
        await session.addSharedItems()
        try require(try manager.contentsOfDirectory(atPath: empty.path).isEmpty && manager.fileExists(atPath: batch.path),
                    "The empty folder replayed the copy or dropped the note")
        try require(await session.store.connectFolder(files), "Could not return to A")
        await session.addSharedItems()
        await session.addSharedItems()
        try require(try manager.contentsOfDirectory(atPath: files.path) == ["Paper.pdf"] &&
                    session.store.documents.first?.context == "Only for A" && !manager.fileExists(atPath: batch.path),
                    "The original note did not finish exactly once")
        session.enteredBackground()
    }

    /// Something else in the app reports a failure while a shared PDF is being
    /// added, and the add succeeds. The message is not the drain's, so it stays.
    private static func alertSetDuringASharedAddThatSucceedsStays(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        // The gate's folder is the batch here, so what it holds is the reading of
        // the shared PDF where it waits in the inbox: the first thing an add does,
        // with the main actor free meanwhile.
        let gate = HashGate(folderName: id.uuidString)
        defer { gate.release() }
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            gate.pass(url)
            return try PDFFolderFileServices.system.sha256(url)
        }
        let suite = "Sheaf.SharedAlertKeptChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox, fileServices: services)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))

        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
        try Data("a paper shared while something else failed".utf8).write(to: batch.appendingPathComponent("0-Paper.pdf"))
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: ["0-Paper.pdf"]))
            .write(to: batch.appendingPathComponent("manifest.json"))

        gate.hold("0-Paper.pdf")
        let draining = Task { @MainActor in await session.addSharedItems() }
        try await eventually("The drain did not read the shared PDF") { gate.isHolding }
        // What a save that fails elsewhere in the app does while the add is suspended.
        let unrelated = "Your changes could not be saved."
        store.errorMessage = unrelated
        gate.release()
        await draining.value
        await session.indexer.stop()
        let inFolder = try FileManager.default.contentsOfDirectory(atPath: files.path).sorted()
        let inInbox = try FileManager.default.contentsOfDirectory(atPath: inbox.path).sorted()
        try require(inFolder == ["Paper.pdf"] && inInbox.isEmpty && store.documents.map(\.relativePath) == ["Paper.pdf"],
                    "The shared PDF was not added: \(inFolder) \(inInbox)")
        try require(store.errorMessage == unrelated,
                    "A drain that added its PDF took down a message it had not set: " + (store.errorMessage ?? "nil"))
        try require(session.sharedItemsMessage == nil,
                    "A drain that added its PDF said something was waiting: \(session.sharedItemsMessage ?? "nil")")
        print("PASS: a message that something else set while a shared PDF was being added stays up when the add succeeds")
    }

    /// The folder opens but takes no new file, as a read-only or full volume
    /// does. No activation raises an alert for that, so the waiting line is the
    /// only place the reason is said: it follows the count each time. An alert
    /// that was already up is left as it was.
    private static func sharedItemsTheFolderRefusesSayWhy(_ area: URL) async throws {
        guard getuid() != 0 else {
            print("SKIP: refused-write check needs a non-root user")
            return
        }
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let suite = "Sheaf.SharedRefusedChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))

        let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
        try Data("a shared atlas".utf8).write(to: batch.appendingPathComponent("0-Atlas.pdf"))
        try Data("a shared ledger".utf8).write(to: batch.appendingPathComponent("1-Ledger.pdf"))
        try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: ["0-Atlas.pdf", "1-Ledger.pdf"]))
            .write(to: batch.appendingPathComponent("manifest.json"))
        func inFolder() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() }
        func inInbox() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: inbox.path).sorted() }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: files.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: files.path) }
        // What the system says of the last PDF tried: the same copy, refused the same way.
        let refusal: String
        do {
            try FileManager.default.copyItem(at: batch.appendingPathComponent("1-Ledger.pdf"),
                                             to: files.appendingPathComponent("Refused.pdf"))
            throw Failure(description: "A folder that was made read-only took a file")
        } catch let failure as Failure {
            throw failure
        } catch {
            refusal = error.localizedDescription
        }
        let earlier = "An alert the user has not answered yet."
        store.errorMessage = earlier

        for activation in 1...2 {
            await session.becameActive()
            try require(store.errorMessage == earlier,
                        "Activation \(activation) changed an alert that was already showing: " + (store.errorMessage ?? "nil"))
            try require(store.folderError == nil, "Activation \(activation) said the folder cannot be opened: " + (store.folderError ?? ""))
            try require(session.sharedItemsMessage == "2 shared items are waiting to be added to your folder. " + refusal,
                        "Activation \(activation) did not say how many shared PDFs are waiting and why: \(session.sharedItemsMessage ?? "nil")")
            try require(try inInbox() == [id.uuidString] && inFolder().isEmpty,
                        "Activation \(activation) did not keep the batch in the inbox: \(try inInbox()) \(try inFolder())")
        }

        // Once the folder takes files again, both PDFs are added and nothing is said to be waiting.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: files.path)
        await session.becameActive()
        await session.indexer.stop()
        try require(try inFolder() == ["Atlas.pdf", "Ledger.pdf"] && inInbox().isEmpty,
                    "The shared PDFs were not added once the folder took files again: \(try inFolder()) \(try inInbox())")
        try require(store.errorMessage == earlier,
                    "Adding the shared PDFs changed an alert that was already showing: " + (store.errorMessage ?? "nil"))
        try require(session.sharedItemsMessage == nil,
                    "The waiting line stayed after the shared PDFs were added: \(session.sharedItemsMessage ?? "nil")")
        print("PASS: shared PDFs a folder refuses say how many are waiting and why at each activation, with no new alert and an earlier one left as it was")
    }

    /// A PDF is shared before any folder was chosen, and Sheaf is then opened as
    /// the share sheet asks, through a real session with a temporary inbox.
    /// Nothing can be added yet, so each activation says what is waiting and
    /// that choosing a folder adds it, and the inbox is left as it was found.
    /// The same is said after the folder is given up.
    private static func sharedItemsBeforeAFolderIsChosenSayTheyWait(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), inbox = area.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let unreadable = UnreadableFiles()
        var services = PDFFolderFileServices.system
        services.sha256 = { url in
            if unreadable.contains(url) { throw CocoaError(.fileReadNoPermission) }
            return try PDFFolderFileServices.system.sha256(url)
        }
        let suite = "Sheaf.SharedBeforeFolderChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: area.appendingPathComponent("Library"),
                                       preferences: UserDefaults(suiteName: suite)!, intakeDirectory: inbox, fileServices: services)
        // Nothing here needs a PDF's text, so background reading never starts.
        session.indexer.pause()
        let store = session.store

        /// Publishes a batch the way the share extension leaves one: its files and
        /// a manifest, under its id. A stray file is one the manifest does not list.
        func share(_ names: [String], stray: String? = nil) throws -> String {
            let id = UUID(), batch = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
            for name in names + (stray.map { [$0] } ?? []) {
                try Data("a shared paper called \(name)".utf8).write(to: batch.appendingPathComponent(name))
            }
            try JSONEncoder().encode(IntakeEnvelope(id: id, context: "", filenames: names))
                .write(to: batch.appendingPathComponent("manifest.json"))
            return id.uuidString
        }
        func contents(of folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
        func line() -> String { session.sharedItemsMessage ?? "nil" }
        let one = "1 shared item is waiting. Sheaf adds it to your folder once you choose one."
        let two = "2 shared items are waiting. Sheaf adds them to your folder once you choose one."

        // (a) One PDF is shared and no folder was ever chosen. Each activation
        // says it is waiting, asks for no alert, and leaves the batch as it is.
        let first = try share(["0-Paper.pdf"])
        let paper = try Data(contentsOf: inbox.appendingPathComponent(first).appendingPathComponent("0-Paper.pdf"))
        for activation in 1...2 {
            await session.becameActive()
            try require(session.isReady && store.folderName == nil && store.folderError == nil && store.documents.isEmpty,
                        "Activation \(activation) did not leave a new library waiting for its folder")
            try require(session.sharedItemsMessage == one,
                        "Activation \(activation) did not say the shared PDF is waiting for a folder: \(line())")
            try require(store.errorMessage == nil,
                        "Activation \(activation) asked for an alert while a share waited for a folder: " + (store.errorMessage ?? ""))
            try require(try contents(of: inbox) == [first] &&
                        contents(of: inbox.appendingPathComponent(first)) == ["0-Paper.pdf", "manifest.json"],
                        "Activation \(activation) did not leave the batch alone in the inbox: \(try contents(of: inbox))")
        }

        // (b) A folder is chosen, as the folder picker does it. The PDF is added
        // once and nothing is said to be waiting.
        try require(await store.connectFolder(files), "The folder could not be chosen: " + (store.folderError ?? ""))
        await session.addSharedItems()
        try require(try contents(of: files) == ["Paper.pdf"] && store.documents.map(\.relativePath) == ["Paper.pdf"] &&
                    (try Data(contentsOf: files.appendingPathComponent("Paper.pdf"))) == paper,
                    "The shared PDF was not added once when a folder was chosen: \(try contents(of: files))")
        try require(try contents(of: inbox).isEmpty, "An added share left something in the inbox: \(try contents(of: inbox))")
        try require(session.sharedItemsMessage == nil, "The waiting line stayed after the share was added: \(line())")
        try require(store.errorMessage == nil, "Adding the share asked for an alert: " + (store.errorMessage ?? ""))

        // (c) The folder is given up and two PDFs are shared. The library still
        // has its PDF, so the sidebar shows the line the welcome screen showed.
        await store.disconnectFolder()
        try require(store.folderName == nil && store.needsFolderChoice, "The folder was not given up")
        let second = try share(["0-Atlas.pdf", "1-Ledger.pdf"])
        await session.becameActive()
        try require(session.sharedItemsMessage == two, "Two PDFs shared with no folder were not said to be waiting for one: \(line())")
        try require(try contents(of: inbox) == [second] && store.errorMessage == nil,
                    "An activation with no folder did not leave the batch alone in the inbox: \(try contents(of: inbox))")

        // (d) A batch that does not match its manifest is not counted. With no
        // folder it is not set aside either: the inbox is only read.
        let damaged = try share(["0-Memo.pdf"], stray: "Stray.pdf")
        await session.becameActive()
        try require(session.sharedItemsMessage == two, "A batch that does not match its manifest was counted as waiting: \(line())")
        try require(try contents(of: inbox) == [second, damaged].sorted(),
                    "An activation with no folder set a batch aside or changed the inbox: \(try contents(of: inbox))")

        // (e) The waiting batch stops matching its manifest too, so the drain that
        // follows a folder being chosen sets both aside and finds nothing waiting.
        // The line that promised to add two PDFs does not stay.
        try Data("not in the manifest".utf8).write(to: inbox.appendingPathComponent(second).appendingPathComponent("Stray.pdf"))
        try require(await store.connectFolder(files), "The folder could not be chosen again: " + (store.folderError ?? ""))
        await session.addSharedItems()
        try require(try contents(of: inbox) == [".Review"] && contents(of: files) == ["Paper.pdf"],
                    "Batches that do not match their manifests were not set aside, or one was added: \(try contents(of: inbox)) \(try contents(of: files))")
        try require(session.sharedItemsMessage == nil,
                    "The line still said shared items are waiting for a folder after one was chosen and nothing waited: \(line())")
        try require(store.errorMessage == nil, "Choosing the folder again asked for an alert: " + (store.errorMessage ?? ""))

        // (f) Two more PDFs are shared. The folder takes one and is given up before
        // it can take the other, so only the other is waiting for a folder.
        let third = try share(["0-Atlas.pdf", "1-Ledger.pdf"])
        unreadable.set([third + "/1-Ledger.pdf"])
        await session.addSharedItems()
        let partly = [".Review", "." + third + ".added.json", third].sorted()
        try require(try contents(of: files) == ["Atlas.pdf", "Paper.pdf"] && contents(of: inbox) == partly,
                    "The folder did not take one PDF of the two and leave their batch waiting: \(try contents(of: files)) \(try contents(of: inbox))")
        await store.disconnectFolder()
        await session.becameActive()
        try require(session.sharedItemsMessage == one,
                    "A PDF that a folder already took was said to be waiting for one, or the other was not: \(line())")
        try require(try contents(of: inbox) == partly && contents(of: files) == ["Atlas.pdf", "Paper.pdf"] && store.errorMessage == nil,
                    "An activation with no folder changed the inbox or the folder that was given up: \(try contents(of: inbox))")
        // Once a folder is chosen again, the PDF that waited is added once.
        unreadable.set([])
        try require(await store.connectFolder(files), "The folder could not be chosen a third time: " + (store.folderError ?? ""))
        await session.addSharedItems()
        await session.indexer.stop()
        try require(try contents(of: files) == ["Atlas.pdf", "Ledger.pdf", "Paper.pdf"] && contents(of: inbox) == [".Review"],
                    "The PDF that waited was not added once when a folder was chosen: \(try contents(of: files)) \(try contents(of: inbox))")
        try require(session.sharedItemsMessage == nil && store.errorMessage == nil,
                    "Something was still said to be waiting after the last PDF was added: \(line())")
        print("PASS: shared items that arrive before a folder is chosen say they are waiting, stay in the inbox untouched until one is, and say so again after the folder is given up")
    }

    /// Both folder pickers offer folders only, so a choice that fails there is a
    /// folder Sheaf could not find or reach, not a file. Such a choice says the
    /// folder could not be opened and what to do; a file is still called a
    /// file. Each refusal follows one that used the other sentence, so none
    /// passes on words left from the choice before it.
    private static func chosenFolderThatCannotBeOpenedSaysSo(_ area: URL) async throws {
        let locked = area.appendingPathComponent("Locked"), chosen = locked.appendingPathComponent("Chosen")
        let paper = chosen.appendingPathComponent("One.pdf")
        try write("the one paper", to: paper)
        let before = try FileManager.default.subpathsOfDirectory(atPath: locked.path).sorted()
        let store = try PDFLibraryStore(storageDirectory: area.appendingPathComponent("Library"))
        let cannotOpen = "Sheaf couldn’t open this folder. Choose it again, or choose another folder. Nothing in it was changed."
        let notAFile = "Choose a folder, not a file."

        /// Makes a choice that must fail, and requires that it left no folder
        /// and no record and said `sentence`.
        func refuse(_ url: URL, _ what: String, saying sentence: String) async throws {
            try require(!(await store.connectFolder(url)), what + " was accepted as the folder")
            try require(store.folderName == nil && store.documents.isEmpty, what + " left a folder named or a record")
            try require(store.folderError == sentence, what + " was refused with: " + (store.folderError ?? "nil"))
        }

        // A folder that is not where it was picked, as when it was moved or
        // removed while the picker was up.
        try await refuse(paper, "A file", saying: notAFile)
        try await refuse(area.appendingPathComponent("Gone/Chosen"), "A folder that is not there", saying: cannotOpen)

        // A folder Sheaf is not allowed to reach: the one above it is closed.
        if getuid() != 0 {
            try await refuse(paper, "A file", saying: notAFile)
            let permissions = try FileManager.default.attributesOfItem(atPath: locked.path)[.posixPermissions] ?? 0o755
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: locked.path) }
            try await refuse(chosen, "A folder Sheaf may not reach", saying: cannotOpen)
        } else {
            print("SKIP: the folder-without-permission part of the cannot-open check needs a non-root user")
        }

        // With the folder in reach again: a file is still a file, a link to a
        // folder that is gone cannot be opened, and the folder itself is chosen.
        try await refuse(paper, "A file", saying: notAFile)
        let link = area.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: area.appendingPathComponent("Gone/Chosen"))
        try await refuse(link, "A link to a folder that is not there", saying: cannotOpen)
        try require(await store.connectFolder(chosen), "The folder could not be chosen once it could be opened: " + (store.folderError ?? ""))
        try require(store.folderName == "Chosen" && store.folderError == nil,
                    "A chosen folder was not named, or still said it could not be opened: " + (store.folderError ?? "nil"))
        try require(store.documents.map(\.relativePath) == ["One.pdf"],
                    "The chosen folder did not give one record: \(store.documents.map(\.relativePath))")
        try require(try FileManager.default.subpathsOfDirectory(atPath: locked.path).sorted() == before &&
                    (try Data(contentsOf: paper)) == Data("the one paper".utf8),
                    "Choosing a folder that could not be opened changed what is in it")
        print("PASS: a chosen folder Sheaf cannot open says so, a file is still called a file, and the folder is chosen once it can be opened")
    }

    /// Sheaf names the chosen folder as Files and Finder do, which is not always
    /// the last part of its path: a folder whose name on disk ends ".localized"
    /// is shown without that ending, and iCloud Drive's own folder is
    /// "com~apple~CloudDocs" on disk. The name is saved with the choice, and
    /// the folder keeps the name it has on disk.
    private static func chosenFolderIsNamedAsTheSystemShowsIt(_ area: URL) async throws {
        let files = area.appendingPathComponent("Files"), library = area.appendingPathComponent("Library")
        let papers = files.appendingPathComponent("Papers.localized"), plain = files.appendingPathComponent("Kept PDFs")
        try write("the one paper", to: papers.appendingPathComponent("One.pdf"))
        try write("a kept paper", to: plain.appendingPathComponent("Kept.pdf"))
        let before = try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted()

        // The name this Mac shows for the folder, asked of the system another
        // way. A Mac that shows the ending too gives this check nothing to tell
        // apart, which Finder's "Show all filename extensions" may do.
        let shown = FileManager.default.displayName(atPath: papers.path)
        if shown != "Papers" {
            print("SKIP: this Mac shows the folder Papers.localized as \"\(shown)\", so the folder-name check could not tell that name from the last part of the path")
        }

        do {
            let store = try PDFLibraryStore(storageDirectory: library)
            try require(await store.connectFolder(papers), "The folder could not be chosen: " + (store.folderError ?? ""))
            try require(store.folderName == shown,
                        "A folder the system shows as \(shown) was named \(store.folderName ?? "nil")")
            try require(store.documents.map(\.relativePath) == ["One.pdf"],
                        "The chosen folder did not give one record: \(store.documents.map(\.relativePath))")
        }

        // A later launch shows the name that was saved, before and after its scan.
        let store = try PDFLibraryStore(storageDirectory: library)
        await store.loadFolderChoice()
        try require(store.folderName == shown && store.folderError == nil,
                    "The saved folder was named \(store.folderName ?? "nil") at the next launch, not \(shown): " + (store.folderError ?? ""))
        await store.scanFolder()
        try require(store.folderName == shown && store.folderError == nil &&
                    store.documents.map(\.relativePath) == ["One.pdf"] && store.documents.allSatisfy { !$0.isMissing },
                    "The saved folder was not read under its shown name: \(store.folderName ?? "nil") " + (store.folderError ?? ""))

        // A plain name is shown as it is, and choosing again replaces the saved name.
        try require(await store.connectFolder(plain), "The second folder could not be chosen: " + (store.folderError ?? ""))
        try require(store.folderName == "Kept PDFs",
                    "A folder named Kept PDFs was named \(store.folderName ?? "nil")")
        try require(try await store.folder.selection() == PDFFolder.Selection(displayName: "Kept PDFs"),
                    "Choosing another folder did not replace the saved name")

        // When the system gives no name, the last part of the path is the name,
        // as it was before. A path with nothing at it has no name to give.
        let unnamed = PDFFolder.shownName(of: area.appendingPathComponent("Gone.localized"))
        try require(unnamed == "Gone.localized", "A folder the system gave no name for was named \(unnamed)")

        try require(try FileManager.default.subpathsOfDirectory(atPath: files.path).sorted() == before,
                    "Naming the folder as the system shows it changed what is in the user's folder")
        print("PASS: a chosen folder is named as the system shows it, at once and at the next launch, and keeps its name on disk")
    }
}

private extension SheafCoverStore {
    /// Start on the store's actor so the request runs up to its first wait
    /// before the test releases the other copy's renderer.
    func beginCover(_ digest: String, at path: String, in folder: PDFFolder, size: Size) -> Task<CGImage?, Never> {
        Task.immediate { await self.cover(sha256: digest, relativePath: path, in: folder, size: size) }
    }
}
