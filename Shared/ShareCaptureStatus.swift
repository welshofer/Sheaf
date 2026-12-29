import Foundation

/// A small receipt for unpublished share staging. It carries no user context.
struct ShareCaptureStatus: Codable, Sendable {
    enum Phase: String, Codable, Sendable { case saving, cancelled, failed }
    let id: UUID
    var expectedAttachments: Int
    var completedAttachments = 0
    var updatedAt = Date.now
    var phase = Phase.saving
    var message: String?

    func write(to folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent(".status.json"), options: .atomic)
    }
}
