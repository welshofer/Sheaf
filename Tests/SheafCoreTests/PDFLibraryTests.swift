import Foundation
import Testing
@testable import SheafCore

private let digestA = String(repeating: "a", count: 64)
private let digestB = String(repeating: "b", count: 64)
private let digestC = String(repeating: "c", count: 64)
private let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

private func file(_ path: String, _ digest: String?, bytes: Int64 = 10) throws -> PDFFileObservation {
    try PDFFileObservation(relativePath: path, sha256: digest, byteCount: bytes)
}

@Test func pdfPathSeparatorsStaySeparateFromCombiningMarks() throws {
    let name = "\u{301}Book.PDF", path = "Papers/\u{301}Notes/" + name
    #expect(PDFLibraryPath.isValid(path))
    #expect(PDFLibraryPath.components(of: path) == ["Papers", "\u{301}Notes", name])
    #expect(PDFLibraryPath.filename(of: path) == name)
    #expect(PDFLibraryPath.defaultTitle(for: path) == "\u{301}Book")
    for invalid in ["/" + name, "A//" + name, "../" + name, "A/./" + name, "A\\" + name] {
        #expect(!PDFLibraryPath.isValid(invalid))
        #expect(throws: PDFLibraryError.invalidPath(invalid)) { try file(invalid, digestA) }
    }
}

@Test func pdfPathsStayInsideTheFolderAndNameTheirDefaultTitle() throws {
    for path in ["Paper.pdf", "Studies/2026/Paper.PDF", "Studies/ä b.pdf"] {
        #expect(PDFLibraryPath.isValid(path))
    }
    for path in ["", "/tmp/Paper.pdf", "../Paper.pdf", "A/../Paper.pdf", "A//Paper.pdf", "./Paper.pdf",
                 "A\\Paper.pdf", "A\0.pdf", "Paper.txt", "Studies/"] {
        #expect(!PDFLibraryPath.isValid(path))
        #expect(throws: PDFLibraryError.invalidPath(path)) { try file(path, digestA) }
    }
    #expect(PDFLibraryPath.defaultTitle(for: "Studies/Tax return 2025.pdf") == "Tax return 2025")
    #expect(PDFLibraryPath.defaultTitle(for: "Scan.PDF") == "Scan")
    #expect(PDFLibraryPath.defaultTitle(for: ".pdf") == ".pdf")
    #expect(PDFLibraryPath.filename(of: "A/B/C.pdf") == "C.pdf")
}

@Test func pdfObservationsRejectContentThatCannotBeIdentified() throws {
    #expect(PDFLibraryPath.isDigest(digestA))
    for digest in ["", String(repeating: "A", count: 64), String(repeating: "a", count: 63), String(repeating: "g", count: 64)] {
        #expect(!PDFLibraryPath.isDigest(digest))
        #expect(throws: PDFLibraryError.invalidContent("Paper.pdf")) { try file("Paper.pdf", digest) }
    }
    #expect(throws: PDFLibraryError.invalidContent("Paper.pdf")) { try file("Paper.pdf", digestA, bytes: -1) }
    #expect(try file("Paper.pdf", nil).sha256 == nil)
}

@Test func aFirstScanAddsEveryReadablePDFAndWaitsForTheRest() throws {
    let plan = PDFLibraryPlan.make(known: [], observed: [
        try file("B.pdf", digestB), try file("A.pdf", digestA), try file("Cloud.pdf", nil)
    ], scanIsComplete: true)
    #expect(plan.added.map(\.relativePath) == ["A.pdf", "B.pdf"])
    #expect(plan.waiting == ["Cloud.pdf"])
    #expect(plan.present.isEmpty && plan.revised.isEmpty && plan.moved.isEmpty && plan.missing.isEmpty)
    #expect(!plan.isEmpty)
}

@Test func anUnchangedFolderChangesNothing() throws {
    let known = [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA),
                 KnownPDF(id: second, relativePath: "Sub/B.pdf", sha256: digestB)]
    let plan = PDFLibraryPlan.make(known: known, observed: [
        try file("A.pdf", digestA), try file("Sub/B.pdf", nil)
    ], scanIsComplete: true)
    #expect(plan.isEmpty && plan.waiting.isEmpty)
    #expect(plan.present.map(\.relativePath) == ["A.pdf", "Sub/B.pdf"])
}

@Test func newContentAtTheSamePathKeepsTheEntry() throws {
    let plan = PDFLibraryPlan.make(known: [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA)],
                                   observed: [try file("A.pdf", digestB)], scanIsComplete: true)
    #expect(plan.revised.map(\.id) == [first] && plan.revised.first?.file.sha256 == digestB)
    #expect(plan.added.isEmpty && plan.moved.isEmpty && plan.missing.isEmpty)
}

@Test func aRenamedOrMovedFileKeepsItsEntry() throws {
    let known = [KnownPDF(id: first, relativePath: "Inbox/Scan 1.pdf", sha256: digestA),
                 KnownPDF(id: second, relativePath: "Other.pdf", sha256: digestB)]
    let plan = PDFLibraryPlan.make(known: known, observed: [
        try file("Taxes/2025 return.pdf", digestA), try file("Other.pdf", digestB)
    ], scanIsComplete: true)
    #expect(plan.moved == [.init(id: first, file: try file("Taxes/2025 return.pdf", digestA))])
    #expect(plan.added.isEmpty && plan.missing.isEmpty && plan.revised.isEmpty)
}

@Test func aCopyBesideItsOriginalIsANewEntry() throws {
    let plan = PDFLibraryPlan.make(known: [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA)],
                                   observed: [try file("A.pdf", digestA), try file("A copy.pdf", digestA)],
                                   scanIsComplete: true)
    #expect(plan.added.map(\.relativePath) == ["A copy.pdf"])
    #expect(plan.moved.isEmpty && plan.missing.isEmpty)
}

@Test func identicalFilesThatMoveTogetherArePairedInPathOrder() throws {
    let known = [KnownPDF(id: second, relativePath: "Old/2.pdf", sha256: digestA),
                 KnownPDF(id: first, relativePath: "Old/1.pdf", sha256: digestA)]
    let plan = PDFLibraryPlan.make(known: known, observed: [
        try file("New/b.pdf", digestA), try file("New/a.pdf", digestA), try file("New/c.pdf", digestA)
    ], scanIsComplete: true)
    #expect(plan.moved.map(\.id) == [first, second])
    #expect(plan.moved.map(\.file.relativePath) == ["New/a.pdf", "New/b.pdf"])
    #expect(plan.added.map(\.relativePath) == ["New/c.pdf"] && plan.missing.isEmpty)
}

@Test func groupsOfIdenticalMovesKeepPathOrderAcrossSurplusAndMissingCopies() throws {
    let paths = (0..<2_000).map { String(format: "%04d.pdf", $0) }
    let known = paths.enumerated().map { i, path in
        KnownPDF(id: UUID(), relativePath: "Old/" + path, sha256: i.isMultiple(of: 2) ? digestA : digestB)
    }
    // Both groups lose one path. There is one extra new copy of A and one fewer of B.
    var observed = try paths.dropLast(2).enumerated().map { i, path in
        try file("New/" + path, i.isMultiple(of: 2) ? digestA : digestB)
    }
    observed += [try file("New/1998.pdf", digestA), try file("New/1999.pdf", digestA)]
    let complete = PDFLibraryPlan.make(known: known.reversed(), observed: observed.reversed(), scanIsComplete: true)
    #expect(complete.moved.map(\.id) == known.dropLast().map(\.id))
    #expect(complete.moved.map(\.file) == Array(observed.dropLast()))
    #expect(complete.added == [observed[1999]])
    #expect(complete.missing == [known[1999].id])
    let partial = PDFLibraryPlan.make(known: known, observed: observed, scanIsComplete: false)
    #expect(partial.isEmpty && partial.waiting == observed.map(\.relativePath))
}

@Test func mixedMovesKeepMissingRecordsInPathOrderAndRespectUnreadSizes() throws {
    let records = ["Z", "B", "Q", "A", "E", "C", "K"].map { name in
        KnownPDF(id: UUID(), relativePath: name + ".pdf", sha256: ["A", "E", "Z"].contains(name) ? digestA : digestB,
                 byteCount: name == "Q" ? 77 : 10)
    }
    let observed = try [file("New/B.pdf", digestB), file("New/A.pdf", digestA), file("Cloud.pdf", nil, bytes: 77),
                        file("K.pdf", digestB), file("Other.pdf", digestC)]
    let full = PDFLibraryPlan.make(known: records, observed: observed, scanIsComplete: true)
    #expect(full.moved.map(\.id) == [records[3].id, records[1].id]) // A, B
    #expect(full.missing == [records[5].id, records[4].id, records[0].id]) // C, E, Z
    #expect(full.present == [observed[3]] && full.added == [observed[4]])
    #expect(full.waiting == ["Cloud.pdf"] && full.notDownloaded == ["Cloud.pdf"])
    #expect(full == PDFLibraryPlan.make(known: records.reversed(), observed: observed.reversed(), scanIsComplete: true))

    let partial = PDFLibraryPlan.make(known: records, observed: observed, scanIsComplete: false)
    #expect(partial.missing.isEmpty && partial.moved.isEmpty)
    #expect(partial.waiting == ["Cloud.pdf", "New/A.pdf", "New/B.pdf"])
    #expect(partial.present == full.present && partial.added == full.added)
}

@Test func aFileThatIsGoneIsReportedMissingOnlyByACompleteScan() throws {
    let known = [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA),
                 KnownPDF(id: second, relativePath: "B.pdf", sha256: digestB)]
    let observed = [try file("B.pdf", digestB)]
    #expect(PDFLibraryPlan.make(known: known, observed: observed, scanIsComplete: true).missing == [first])
    let partial = PDFLibraryPlan.make(known: known, observed: observed, scanIsComplete: false)
    #expect(partial.missing.isEmpty && partial.isEmpty)
}

@Test func anIncompleteScanDoesNotGuessBetweenAMoveAndACopy() throws {
    let known = [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA)]
    let plan = PDFLibraryPlan.make(known: known, observed: [
        try file("Renamed.pdf", digestA), try file("New.pdf", digestC)
    ], scanIsComplete: false)
    #expect(plan.waiting == ["Renamed.pdf"])
    #expect(plan.added.map(\.relativePath) == ["New.pdf"])
    #expect(plan.moved.isEmpty && plan.missing.isEmpty)
}

@Test func partialScanDefersEveryPossibleMoveButNotACopyOfAnAlreadyMatchedEntry() throws {
    let known = [KnownPDF(id: first, relativePath: "Original.pdf", sha256: digestA),
                 KnownPDF(id: second, relativePath: "Unseen.pdf", sha256: digestB)]
    let observed = try [
        file("New/Z.pdf", digestB), file("Original.pdf", digestC), file("Copy.pdf", digestA),
        file("Cloud.pdf", nil), file("New/A.pdf", digestB),
        PDFFileObservation(relativePath: "Unread.pdf", sha256: nil, byteCount: 10, isDownloaded: true)
    ]

    let partial = PDFLibraryPlan.make(known: known, observed: observed, scanIsComplete: false)
    #expect(partial.revised == [.init(id: first, file: observed[1])])
    #expect(partial.added == [observed[2]])
    #expect(partial.waiting == ["Cloud.pdf", "New/A.pdf", "New/Z.pdf", "Unread.pdf"])
    #expect(partial.notDownloaded == ["Cloud.pdf"])
    #expect(partial.moved.isEmpty && partial.missing.isEmpty)

    let full = PDFLibraryPlan.make(known: known, observed: observed, scanIsComplete: true)
    #expect(full.revised == partial.revised)
    #expect(full.moved == [.init(id: second, file: observed[4])])
    #expect(full.added == [observed[2], observed[0]])
    #expect(full.waiting == ["Cloud.pdf", "Unread.pdf"] && full.notDownloaded == ["Cloud.pdf"])
    #expect(full.missing.isEmpty)
}

@Test func aMissingEntryIsReclaimedWhenItsFileReturnsAnywhere() throws {
    let known = [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA)]
    let samePath = PDFLibraryPlan.make(known: known, observed: [try file("A.pdf", digestA)], scanIsComplete: true)
    #expect(samePath.present.map(\.relativePath) == ["A.pdf"] && samePath.isEmpty)
    let elsewhere = PDFLibraryPlan.make(known: known, observed: [try file("Back/A.pdf", digestA)], scanIsComplete: true)
    #expect(elsewhere.moved.map(\.id) == [first] && elsewhere.added.isEmpty)
}

@Test func aPDFRenamedWhileItsBytesAreInICloudIsNotMissingUntilTheyArrive() throws {
    // Report.pdf's bytes went back to iCloud, and it was renamed in Finder or Files, or on
    // another device. A complete scan finds Q3.pdf, of the same size, without its bytes.
    let known = [KnownPDF(id: first, relativePath: "Report.pdf", sha256: digestA, byteCount: 1_234)]
    let renamed = PDFLibraryPlan.make(known: known, observed: [try file("Q3.pdf", nil, bytes: 1_234)],
                                      scanIsComplete: true)
    #expect(renamed.missing == [])
    #expect(renamed.isEmpty && renamed.waiting == ["Q3.pdf"] && renamed.notDownloaded == ["Q3.pdf"])
    // Once its bytes are here, its contents move the entry to the new name.
    let arrived = PDFLibraryPlan.make(known: known, observed: [try file("Q3.pdf", digestA, bytes: 1_234)],
                                      scanIsComplete: true)
    #expect(arrived.moved == [.init(id: first, file: try file("Q3.pdf", digestA, bytes: 1_234))])
    #expect(arrived.missing.isEmpty && arrived.added.isEmpty && arrived.waiting.isEmpty)
}

@Test func aPDFThatIsGoneIsMissingBesideUnreadFilesOfOtherSizes() throws {
    let known = [KnownPDF(id: first, relativePath: "Report.pdf", sha256: digestA, byteCount: 1_234),
                 KnownPDF(id: second, relativePath: "Empty.pdf", sha256: digestB, byteCount: 0)]
    // Report.pdf is gone, and no file whose bytes are not here has its size. Size zero proves
    // nothing: older systems show such a file as a placeholder recorded with size zero.
    let plan = PDFLibraryPlan.make(known: known, observed: [
        try file("Cloud.pdf", nil, bytes: 1_235),
        try PDFFileObservation(relativePath: "Placeholder.pdf", sha256: nil, byteCount: 0, isDownloaded: false)
    ], scanIsComplete: true)
    #expect(plan.missing == [second, first])
    #expect(plan.waiting == ["Cloud.pdf", "Placeholder.pdf"] && plan.moved.isEmpty && plan.added.isEmpty)
    // An entry whose size is not known is missing as before.
    let unsized = PDFLibraryPlan.make(known: [KnownPDF(id: first, relativePath: "Report.pdf", sha256: digestA)],
                                      observed: [try file("Cloud.pdf", nil, bytes: 1_234)], scanIsComplete: true)
    #expect(unsized.missing == [first])
}

@Test func everyEntryOfAnUnreadFilesSizeWaitsUntilItIsRead() throws {
    let known = [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA, byteCount: 10),
                 KnownPDF(id: second, relativePath: "B.pdf", sha256: digestB, byteCount: 10)]
    // A file at a new path that is on this device but could not be read holds them back too.
    let unread = try PDFFileObservation(relativePath: "New.pdf", sha256: nil, byteCount: 10, isDownloaded: true)
    let waiting = PDFLibraryPlan.make(known: known, observed: [unread], scanIsComplete: true)
    #expect(waiting.missing == [])
    #expect(waiting.isEmpty && waiting.waiting == ["New.pdf"] && waiting.notDownloaded.isEmpty)
    // Once it is read, the entry it matches moves and the other is missing.
    let read = PDFLibraryPlan.make(known: known, observed: [try file("New.pdf", digestB)], scanIsComplete: true)
    #expect(read.moved.map(\.id) == [second] && read.missing == [first] && read.added.isEmpty)
    // An incomplete scan still marks nothing missing.
    let partial = PDFLibraryPlan.make(known: known, observed: [try file("Other.pdf", nil, bytes: 11)], scanIsComplete: false)
    #expect(partial.missing.isEmpty && partial.isEmpty)
}

@Test func repeatedPathsInOneScanCountOnce() throws {
    let plan = PDFLibraryPlan.make(known: [], observed: [try file("A.pdf", digestA), try file("A.pdf", digestB)],
                                   scanIsComplete: true)
    #expect(plan.added.count == 1)
}

@Test func repeatedKnownAndObservedPathsUseTheFirstEntryExactlyOnce() throws {
    let known = [KnownPDF(id: second, relativePath: "Z.pdf", sha256: digestB),
                 KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA),
                 KnownPDF(id: second, relativePath: "A.pdf", sha256: digestB)]
    let observations = [try file("A.pdf", digestC), try file("A.pdf", digestB)]
    let complete = PDFLibraryPlan.make(known: known, observed: observations, scanIsComplete: true)
    #expect(complete.revised == [.init(id: first, file: observations[0])])
    #expect(complete.added.isEmpty && complete.moved.isEmpty && complete.missing == [second])
    let partial = PDFLibraryPlan.make(known: known, observed: observations, scanIsComplete: false)
    #expect(partial.revised == complete.revised && partial.missing.isEmpty && partial.added.isEmpty)
    #expect(PDFLibraryPlan.make(known: known, observed: [], scanIsComplete: true).missing == [first, second])
}

@Test func waitingListsOnlyUndownloadedFiles() throws {
    let known = [KnownPDF(id: first, relativePath: "A.pdf", sha256: digestA)]
    let plan = PDFLibraryPlan.make(known: known, observed: [
        try PDFFileObservation(relativePath: "Cloud.pdf", sha256: nil, byteCount: 0, isDownloaded: false),
        try PDFFileObservation(relativePath: "Too large.pdf", sha256: nil, byteCount: 10, isDownloaded: true),
        try file("Renamed.pdf", digestA), try file("Unsaid.pdf", nil)
    ], scanIsComplete: false)
    // Every file without a decision still waits; only those not on this device can be downloaded.
    #expect(plan.waiting == ["Cloud.pdf", "Renamed.pdf", "Too large.pdf", "Unsaid.pdf"])
    #expect(plan.notDownloaded == ["Cloud.pdf", "Unsaid.pdf"])
    #expect(plan.added.isEmpty && plan.moved.isEmpty && plan.missing.isEmpty)
    // A caller that does not say counts a file without a hash as not downloaded.
    #expect(try !file("Unsaid.pdf", nil).isDownloaded && file("Read.pdf", digestA).isDownloaded)
}
