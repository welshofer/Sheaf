import Foundation
import CryptoKit
import SheafCore

/// File operations run only on service actors. The manifest is published last;
/// readers verify every piece before selecting a page-store revision.
enum ChunkedIndexFiles {
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func chunksDirectory(for manifest: URL) -> URL {
        manifest.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("IndexChunks", isDirectory: true)
    }
    static func readChunk(_ url: URL, part: ChunkedIndex.Part) throws -> Data {
        try Task.checkCancellation()
        let data = try IntakeValidation.readData(url, maximumBytes: ChunkedIndex.maximumChunkBytes)
        guard data.count == part.byteCount, digest(data) == part.sha256 else { throw SyncRecordError.invalidRecord }
        return data
    }
    static func write(legacy: URL, index: DerivedIndex) throws -> URL {
        guard let reference = DerivedIndexReference(filename: legacy.lastPathComponent) else { throw SyncRecordError.invalidRecord }
        let directory = chunksDirectory(for: legacy)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var pages: [ChunkedIndex.Page] = []
        for page in index.pages {
            try Task.checkCancellation()
            try autoreleasepool {
                let bytes = Data(page.text.utf8)
                var parts: [ChunkedIndex.Part] = []
                for offset in stride(from: 0, to: bytes.count, by: ChunkedIndex.maximumChunkBytes) {
                    try Task.checkCancellation()
                    let part = bytes.subdata(in: offset..<min(bytes.count, offset + ChunkedIndex.maximumChunkBytes))
                    let hash = digest(part)
                    let url = directory.appendingPathComponent(hash + ".chunk")
                    let descriptor = ChunkedIndex.Part(sha256: hash, byteCount: part.count)
                    // Repair only this app-owned derived copy; never overwrite cloud input.
                    if (try? readChunk(url, part: descriptor)) == nil { try part.write(to: url, options: .atomic) }
                    parts.append(descriptor)
                }
                pages.append(.init(number: page.number, byteCount: bytes.count, sha256: digest(bytes), parts: parts))
            }
        }
        var metadata = index; metadata.pages = []; metadata.insights = nil
        let manifest = ChunkedIndex(legacyFilename: reference.filename, metadata: metadata, insights: index.insights, pages: pages)
        try manifest.validate()
        let data = try SyncCoding.encode(manifest)
        guard data.count <= ChunkedIndex.maximumManifestBytes else { throw SyncRecordError.invalidRecord }
        let name = ChunkedIndexReference(legacy: reference, contentSHA256: digest(data)).filename
        let url = legacy.deletingLastPathComponent().appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return url
    }
}

struct ChunkedIndexReader {
    let manifest: ChunkedIndex
    let url: URL
    init(_ url: URL, filename: String? = nil) throws {
        self.url = url
        guard let reference = ChunkedIndexReference(filename: filename ?? url.lastPathComponent) else { throw SyncRecordError.invalidRecord }
        let data = try IntakeValidation.readData(url, maximumBytes: ChunkedIndex.maximumManifestBytes)
        guard ChunkedIndexFiles.digest(data) == reference.contentSHA256 else { throw SyncRecordError.invalidRecord }
        manifest = try SyncCoding.decode(ChunkedIndex.self, from: data)
        try manifest.validate()
        guard manifest.legacyFilename == reference.legacy.filename else { throw SyncRecordError.invalidRecord }
    }
    func page(_ number: Int) throws -> ExtractedPage {
        guard number > 0, number <= manifest.pages.count else { throw SyncRecordError.invalidRecord }
        let page = manifest.pages[number - 1]
        var data = Data(); data.reserveCapacity(page.byteCount)
        for part in page.parts {
            try autoreleasepool {
                data.append(try ChunkedIndexFiles.readChunk(ChunkedIndexFiles.chunksDirectory(for: url).appendingPathComponent(part.sha256 + ".chunk"), part: part))
            }
        }
        guard data.count == page.byteCount, ChunkedIndexFiles.digest(data) == page.sha256,
              let text = String(data: data, encoding: .utf8) else { throw SyncRecordError.invalidRecord }
        return .init(number: number, text: text)
    }
    func validatePages() throws {
        for number in manifest.pages.indices { try autoreleasepool { _ = try page(number + 1) } }
        if let insights = manifest.insights, insights.version == DocumentInsights.currentVersion {
            try insights.validate(originalSHA256: manifest.metadata.originalSHA256, totalPages: manifest.pages.count) { try page($0).text }
        }
    }
}
