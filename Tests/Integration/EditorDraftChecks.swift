import Foundation
import Darwin

/// Runs in the default PDF gate (Scripts/verify_pdf_on_mac.sh, from
/// PDFLibraryStoreChecks) and in SyncIntegration from
/// `CaptureWorkflowChecks.run(root:)`. `EditorDraftStore` and
/// `EditorDraftSession` keep what a person typed in the PDF editor and has not
/// saved, so these cases cover recovery after a close, the encoded size limit,
/// a draft that cannot be read or preserved, and two editors of one PDF owning
/// separate draft files. Every fixture is synthetic and lives under `root`.
@MainActor enum EditorDraftChecks {
    private struct Failure: Error { let message: String }
    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func run(root: URL) async throws {
        try await editorDraftRecovery(root: root)
        try await changedDraftEntry(root: root)
    }

    private static func changedDraftEntry(root: URL) async throws {
        let files = FileManager.default
        let directory = root.appendingPathComponent("ActiveDrafts")
        let draft = EditorDraftSession(directory: directory, key: "note")
        await draft.load()
        draft.fields.text = "My writing"
        draft.changed()
        await draft.waitForWrites()
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard let file = entries.first, entries.count == 1 else { throw Failure(message: "Expected one draft") }
        let saved = root.appendingPathComponent("HeldDraft")
        try files.moveItem(at: file, to: saved)

        let bytes = Data("Other writing".utf8)
        try files.createDirectory(at: file, withIntermediateDirectories: false)
        let marker = file.appendingPathComponent("Other")
        try bytes.write(to: marker)
        let clearedTree = await draft.finish()
        try require(!clearedTree && draft.loaded && draft.error != nil && (try Data(contentsOf: marker)) == bytes,
                    "Clearing a draft removed a directory under its old name")
        try files.moveItem(at: file, to: root.appendingPathComponent("OtherTree"))

        try bytes.write(to: file)
        draft.fields.text = "Still editing"
        draft.changed()
        await draft.waitForWrites()
        try require(draft.error != nil && (try Data(contentsOf: file)) == bytes,
                    "A write replaced someone else’s draft")
        let clearedOther = await draft.finish()
        try require(!clearedOther && (try Data(contentsOf: file)) == bytes, "Discard removed someone else’s draft")
        try files.removeItem(at: file)
        try files.moveItem(at: saved, to: file)

        let held = root.appendingPathComponent("HeldDrafts")
        let outside = root.appendingPathComponent("SeparateDrafts")
        let other = outside.appendingPathComponent(file.lastPathComponent)
        try files.moveItem(at: directory, to: held)
        try files.createDirectory(at: outside, withIntermediateDirectories: false)
        try bytes.write(to: other)
        try files.createSymbolicLink(at: directory, withDestinationURL: outside)
        let clearedOutside = await draft.finish()
        try require(!clearedOutside && (try Data(contentsOf: other)) == bytes, "Discard followed a redirected parent")
        try files.removeItem(at: directory)
        try files.moveItem(at: held, to: directory)
        draft.changed()
        await draft.waitForWrites()
        try require(draft.error == nil, "Restoring the leased draft did not allow another write")
        try require(await draft.finish(), "Could not discard after restoring the leased file")
        try require(await draft.finish(), "An already absent draft prevented closing")
        try require(try files.contentsOfDirectory(atPath: directory.path).isEmpty, "Temporary draft files were left behind")
        await draft.close()
        print("PASS: editor save and discard reject changed entries and redirected parents, and retry the restored draft")
    }

    private static func editorDraftRecovery(root: URL) async throws {
        let directory = root.appendingPathComponent("EditorDraftRecovery")
        let baseline = EditorFields(title: "Confirmed title", context: "Confirmed context", tags: "confirmed")
        let draftStorage = EditorDraftStore()
        let session = EditorDraftSession(directory: directory, key: "metadata-fixture", baseline: baseline, storage: draftStorage)
        await session.load()
        try require(session.loaded && !session.isDirty && !session.restored, "Fresh editor is not clean")
        for index in 0..<30 {
            session.fields.context = "Unsaved revision \(index) 🐈"
            session.changed()
        }
        await session.waitForWrites()
        let writes = await draftStorage.completedWrites
        try require(writes == 1, "Rapid typing wrote intermediate drafts instead of coalescing them")
        await session.close()
        let changedOriginal = EditorFields(title: "New synced title", context: baseline.context, tags: baseline.tags)
        let reopened = EditorDraftSession(directory: directory, key: "metadata-fixture", baseline: changedOriginal)
        await reopened.load()
        try require(reopened.loaded && reopened.restored && reopened.originalChanged && reopened.isDirty &&
                    reopened.fields.title == baseline.title && reopened.fields.context == "Unsaved revision 29 🐈",
                    "Draft did not preserve exact last writing or signal a changed original")
        try require(baseline.context == "Confirmed context", "Draft changed committed metadata")
        // Finish must wait for in-flight writing before clearing, so a late save
        // cannot resurrect a discarded or committed draft on the next launch.
        reopened.fields.context = "Final pending revision"; reopened.changed()
        let cleared = await reopened.finish()
        try require(cleared, "Could not clear draft")
        let afterDiscard = EditorDraftSession(directory: directory, key: "metadata-fixture", baseline: changedOriginal)
        await afterDiscard.load()
        try require(!afterDiscard.restored && !afterDiscard.isDirty && afterDiscard.fields == changedOriginal,
                    "Late writing resurrected a finished draft")
        let note = EditorDraftSession(directory: directory, key: "note")
        await note.load(); note.fields.text = "An uncommitted synthetic note"; note.changed()
        await note.waitForWrites()
        let link = EditorDraftSession(directory: directory, key: "link")
        await link.load()
        try require(!link.restored && link.fields.text.isEmpty, "Note draft leaked into link composer")
        let otherLibrary = EditorDraftSession(directory: root.appendingPathComponent("OtherLibraryDrafts"), key: "note")
        await otherLibrary.load()
        try require(!otherLibrary.restored, "Draft crossed library boundary")
        // An unreadable draft must survive recovery failure rather than being
        // silently overwritten by the empty editor state.
        let damaged = directory.appendingPathComponent("damaged-" + UUID().uuidString + ".json")
        let bytes = Data("not a draft".utf8); try bytes.write(to: damaged)
        let broken = EditorDraftSession(directory: directory, key: "damaged")
        await broken.load(); broken.changed(); await broken.waitForWrites()
        let retainedBytes = try Data(contentsOf: damaged)
        try require(!broken.loaded && broken.error != nil && retainedBytes == bytes,
                    "Failed draft recovery replaced stored writing")
        await broken.startFresh()
        try require(broken.loaded && !broken.restored && !broken.originalChanged && !broken.isDirty &&
                    broken.preservationNotice != nil && broken.error == nil,
                    "Preserving an unreadable draft did not enable a clearly fresh editor")
        let preserved = directory.appendingPathComponent("Preserved")
        let retained = try FileManager.default.contentsOfDirectory(at: preserved, includingPropertiesForKeys: nil)
        try require(retained.count == 1 && (try Data(contentsOf: retained[0])) == bytes &&
                    !FileManager.default.fileExists(atPath: damaged.path),
                    "Starting fresh did not retain the exact unreadable bytes outside recovery selection")
        broken.fields.text = "Fresh writing after preserving damage 🐈"; broken.changed()
        await broken.close()
        let freshReopened = EditorDraftSession(directory: directory, key: "damaged")
        await freshReopened.load()
        try require(freshReopened.loaded && freshReopened.restored && freshReopened.fields.text == broken.fields.text,
                    "Reopening selected the preserved damage instead of the new draft")
        try require(await freshReopened.finish(), "Could not finish the new draft")
        try require(try Data(contentsOf: retained[0]) == bytes, "Finishing a new draft removed preserved writing")

        try await boundedDraftRecovery(root: root, baseline: baseline)
        try await draftPreservationFailures(root: root, baseline: baseline)
        try await cleanupDuringDraftAccess(root: root)
        try await draftAccessOwnership(root: root, baseline: baseline)
        // Concurrent windows own separate files even for the same document or
        // composer kind. Finishing one must never discard another's writing.
        for key in ["concurrent-note", "metadata-concurrent-document"] {
            let first = EditorDraftSession(directory: directory, key: key)
            let second = EditorDraftSession(directory: directory, key: key)
            await first.load(); await second.load()
            first.fields.text = "Window A"; first.changed()
            second.fields.text = "Window B 🐈"; second.changed()
            await first.waitForWrites(); await second.waitForWrites()
            let firstFinished = await first.finish()
            try require(firstFinished, "First editor did not finish")
            await second.close()
            let recovery = EditorDraftSession(directory: directory, key: key)
            await recovery.load()
            try require(recovery.restored && recovery.fields.text == "Window B 🐈",
                        "Finishing one concurrent editor destroyed the other's draft")
            await recovery.close()
        }
        print("PASS: local drafts recover exact ordered writing, signal changed metadata, remain library/editor scoped, survive failure, and clear after pending writes")
    }

    private static func boundedDraftRecovery(root: URL, baseline: EditorFields) async throws {
        let files = FileManager.default
        let directory = root.appendingPathComponent("BoundedDraftRecovery")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let storage = EditorDraftStore(maximumBytes: 2_048)
        let oversized = directory.appendingPathComponent("note-" + UUID().uuidString + ".json")
        let oversizedBytes = Data(repeating: 0x20, count: 2_049)
        try oversizedBytes.write(to: oversized)
        let draft = EditorDraftSession(directory: directory, key: "note", baseline: baseline, storage: storage)
        await draft.load()
        try require(!draft.loaded && draft.error != nil, "Oversized draft bypassed the injected encoded-byte limit")

        // A valid concurrent sibling must retain its claim when the failed owner
        // starts fresh, and finishing it must not discard the fresh owner's file.
        let sibling = EditorDraftSession(directory: directory, key: "note", baseline: baseline, storage: storage)
        await sibling.load()
        sibling.fields.text = "Other window's valid draft"; sibling.changed(); await sibling.waitForWrites()
        await draft.startFresh()
        try require(draft.loaded && draft.fields == baseline && !draft.restored,
                    "Fresh recovery adopted another owner's writing instead of the committed baseline")
        let preserved = try files.contentsOfDirectory(at: directory.appendingPathComponent("Preserved"), includingPropertiesForKeys: nil)
        try require(preserved.count == 1 && (try Data(contentsOf: preserved[0])) == oversizedBytes,
                    "Oversized draft was truncated or lost during preservation")
        draft.fields.text = "New draft under the limit"; draft.changed(); await draft.waitForWrites()
        try require(draft.error == nil && sibling.fields.text == "Other window's valid draft",
                    "Fresh recovery damaged a concurrently owned draft")
        try require(await sibling.finish(), "Could not finish the independent sibling draft")
        let liveFiles = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        try require(liveFiles.count == 1, "Starting fresh reused another owner's draft filename")
        let lastGoodBytes = try Data(contentsOf: liveFiles[0])
        draft.fields.text = String(repeating: "\u{0001}", count: 500)
        draft.changed(); await draft.waitForWrites()
        try require(draft.error != nil && draft.fields.text.utf8.count == 500 &&
                    (try Data(contentsOf: liveFiles[0])) == lastGoodBytes,
                    "Oversized encoded writing replaced the last readable draft or was truncated")
        // JSON escaping, rather than only the text length, must count toward the
        // budget. Closing retries the same write without replacing its good file.
        await draft.close()
        let reopened = EditorDraftSession(directory: directory, key: "note", baseline: baseline, storage: storage)
        await reopened.load()
        try require(reopened.loaded && reopened.restored && reopened.fields.text == "New draft under the limit",
                    "A failed oversized write left a self-unreadable draft on reopen")
        await reopened.close()
        print("PASS: oversized drafts preserve exact bytes; encoded write limits retain the last readable draft and isolate concurrent owners")
    }

    private static func draftPreservationFailures(root: URL, baseline: EditorFields) async throws {
        let files = FileManager.default
        let directory = root.appendingPathComponent("DraftPreservationFailure")
        let outside = root.appendingPathComponent("UnrelatedDraftDirectory")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        let original = directory.appendingPathComponent("note-" + UUID().uuidString + ".json")
        let bytes = Data("Unreadable draft retained after a failed move".utf8)
        try bytes.write(to: original)
        let preserved = directory.appendingPathComponent("Preserved")
        try files.createSymbolicLink(at: preserved, withDestinationURL: outside)
        let draft = EditorDraftSession(directory: directory, key: "note", baseline: baseline)
        await draft.load(); await draft.startFresh()
        try require(!draft.loaded && draft.error != nil && (try Data(contentsOf: original)) == bytes &&
                    (try files.contentsOfDirectory(atPath: outside.path)).isEmpty,
                    "Failed preservation followed the destination symlink or replaced the original draft")
        try files.removeItem(at: preserved)
        await draft.startFresh()
        try require(draft.loaded && draft.fields == baseline,
                    "Preservation failure lost the owner's lease and prevented a corrected retry")
        await draft.close()

        for special in ["symlink", "dangling", "fifo"] {
            let area = root.appendingPathComponent("DraftSpecial-" + special)
            try files.createDirectory(at: area, withIntermediateDirectories: true)
            let source = area.appendingPathComponent("note-" + UUID().uuidString + ".json")
            let target = outside.appendingPathComponent(special + ".json")
            if special == "fifo" { guard mkfifo(source.path, 0o600) == 0 else { throw POSIXError(.EIO) } }
            else {
                if special == "symlink" { try bytes.write(to: target) }
                try files.createSymbolicLink(at: source, withDestinationURL: target)
            }
            let rejected = EditorDraftSession(directory: area, key: "note")
            await rejected.load()
            try require(!rejected.loaded && rejected.error != nil, "Draft recovery followed or accepted a \(special) entry")
            await rejected.startFresh()
            try require(rejected.loaded && !rejected.restored, "Could not preserve a rejected \(special) entry")
            let entries = try files.contentsOfDirectory(at: area.appendingPathComponent("Preserved"), includingPropertiesForKeys: nil)
            var information = stat()
            try require(entries.count == 1 && lstat(entries[0].path, &information) == 0 &&
                        information.st_mode & S_IFMT == (special == "fifo" ? S_IFIFO : S_IFLNK),
                        "Preservation changed the rejected \(special) entry's type")
            if special == "symlink" { try require(try Data(contentsOf: target) == bytes, "Preservation modified the symlink target") }
            if special == "dangling" { try require(!files.fileExists(atPath: target.path), "Preservation created the dangling symlink target") }
            await rejected.close()
        }
        print("PASS: failed draft preservation retains ownership; symlinked destinations fail closed and source symlinks/FIFOs are preserved without following")
    }

    private actor DraftAccessGate {
        let held: EditorDraftStore.Access
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var entered = false
        init(_ held: EditorDraftStore.Access) { self.held = held }
        func wait(_ access: EditorDraftStore.Access) async {
            guard access == held, !released else { return }
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }

    private static func cleanupDuringDraftAccess(root: URL) async throws {
        let id = UUID(), directory = root.appendingPathComponent("ForgottenWhileOpening")
        let gate = DraftAccessGate(.open)
        let storage = EditorDraftStore(accessWillBegin: { await gate.wait($0) })
        let draft = EditorDraftSession(directory: directory, key: "pdf-" + id.uuidString, storage: storage)
        let opening = Task { await draft.load() }
        for _ in 0..<200 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try require(await gate.entered, "Draft did not pause before opening")
        let cleared = await storage.discardPDFDrafts(in: directory, for: [id])
        await gate.release()
        await opening.value
        try require(cleared && !draft.loaded, "A pending open took ownership after its PDF was forgotten")
        await draft.close()
    }

    private static func draftAccessOwnership(root: URL, baseline: EditorFields) async throws {
        for access in [EditorDraftStore.Access.open, .startFresh] {
            let directory = root.appendingPathComponent("ClosingDraft-" + String(describing: access))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let original = directory.appendingPathComponent("note-" + UUID().uuidString + ".json")
            let bytes = access == .open
                ? try JSONEncoder().encode(EditorDraft(baseline: baseline, fields: EditorFields(text: "Recoverable pending load")))
                : Data("Unreadable pending preservation".utf8)
            try bytes.write(to: original)
            let gate = DraftAccessGate(access)
            let storage = EditorDraftStore(accessWillBegin: { await gate.wait($0) })
            let draft = EditorDraftSession(directory: directory, key: "note", baseline: baseline, storage: storage)
            if access == .startFresh { await draft.load() }
            let operation = Task { if access == .open { await draft.load() } else { await draft.startFresh() } }
            for _ in 0..<200 {
                if await gate.entered { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            try require(await gate.entered, "Draft operation never reached its deterministic lifecycle gate")
            var didClose = false
            let closing = Task { await draft.close(); didClose = true }
            try await Task.sleep(for: .milliseconds(20))
            try require(!didClose && !draft.loaded, "Closing released the lease before its owned draft operation completed")
            // Reentrant UI requests during close cannot acquire another lease.
            await draft.load(); await draft.startFresh()
            await gate.release(); await operation.value; await closing.value
            try require(didClose && !draft.loaded && !draft.isOpening,
                        "A late draft operation reopened its dismissed editor")
            if access == .startFresh {
                let retained = try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("Preserved"), includingPropertiesForKeys: nil)
                try require(retained.count == 1 && (try Data(contentsOf: retained[0])) == bytes,
                            "Closing during preservation lost the unreadable draft")
            } else { try require(try Data(contentsOf: original) == bytes, "Closing during load changed recoverable writing") }
            await draft.load()
            try require(draft.loaded, "A closed draft session could not acquire a new operation lease")
            draft.fields.text = "Writing under the next operation's lease"; draft.changed(); await draft.waitForWrites()
            try require(draft.error == nil, "An old operation released the next operation's lease")
            let other = EditorDraftSession(directory: directory, key: "note", baseline: baseline, storage: storage)
            await other.load()
            try require(!other.restored, "Another owner acquired the reopened \(access) session's live draft")
            other.fields.text = "Other owner's independent writing 🐈"; other.changed(); await other.waitForWrites()
            try require(await draft.finish(), "Reopened \(access) session could not finish")
            await draft.close(); await other.close()
            let survivor = EditorDraftSession(directory: directory, key: "note", baseline: baseline, storage: storage)
            await survivor.load()
            try require(survivor.restored && survivor.fields.text == "Other owner's independent writing 🐈",
                        "Finishing the reopened \(access) session destroyed the other owner's exact writing")
            await survivor.close()
        }
        // A provider/temporary-directory alias may produce a constructed URL that
        // differs from enumeration's canonical parent for the very same entry.
        let physical = root.appendingPathComponent("DraftLeasePhysical")
        let directory = physical.appendingPathComponent("Drafts")
        let alias = root.appendingPathComponent("DraftLeaseAlias")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: physical)
        let storage = EditorDraftStore()
        let first = EditorDraftSession(directory: alias.appendingPathComponent("Drafts"), key: "note", storage: storage)
        await first.load(); first.fields.text = "First owner's alias writing"; first.changed(); await first.waitForWrites()
        let second = EditorDraftSession(directory: directory, key: "note", storage: storage)
        await second.load()
        try require(second.loaded && !second.restored, "Canonical enumeration ignored an aliased owner's live lease")
        second.fields.text = "Second owner's canonical writing"; second.changed(); await second.waitForWrites()
        try require(await first.finish(), "Aliased owner could not finish its own draft")
        await first.close(); await second.close()
        let survivor = EditorDraftSession(directory: directory, key: "note", storage: storage)
        await survivor.load()
        try require(survivor.restored && survivor.fields.text == "Second owner's canonical writing",
                    "Finishing an aliased lease destroyed the other owner's exact writing")
        await survivor.close()
        print("PASS: close waits for draft opening/preservation, ignores late UI results, and cannot release a later operation's lease")
        print("PASS: aliased and canonical directory paths preserve distinct draft ownership and independent writing")
    }
}
