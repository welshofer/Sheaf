import Foundation

/// Bounds shared by every synced record type. A peer record or a tampered iCloud
/// file must not carry unbounded personal fields into each client's memory and UI.
enum SyncLimits {
    static let maximumTitleBytes = 4_096
    static let maximumContextBytes = 128 * 1_024
    static let maximumCollectionIDs = 1_000
    static let maximumCapturedDates = 1_000

    static func validTerms(_ terms: [String]) -> Bool {
        terms.count <= 1_000 && terms.allSatisfy { !$0.isEmpty && $0.utf8.count <= 1_024 }
    }

    /// One path component with no separators, C0/C1 controls, or bidirectional
    /// overrides. Format characters such as ZWJ, ZWNJ and the directional marks
    /// are legitimate in real file names and stay valid. Display names such as a
    /// linked folder may legitimately start with "."; incoming peer records are
    /// additionally bounded by `SyncDocument.validateIncomingBounds()`.
    static func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\\")
            && !value.unicodeScalars.contains(where: isSpoofingScalar)
    }

    static func isSpoofingScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }
}
