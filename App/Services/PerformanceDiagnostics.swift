import Foundation
import Synchronization
import Darwin
import MachO
import os

/// Instruments-only intervals for the PDF reader, shown in Points of Interest.
/// Names are fixed literals and values are numbers: never pass a path, title or text.
/// Unlike PerformanceDiagnostics, these are always emitted; they are nearly free
/// unless a profiler is attached and never leave the device on their own.
enum ReaderSignposts {
    static let signposter = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "Sheaf", category: .pointsOfInterest)
}

/// Local, opt-in measurements. The API accepts only fixed operation/outcome names
/// and numbers: callers cannot accidentally record a query, path, token or title.
final class PerformanceDiagnostics: Sendable {
    static let shared = PerformanceDiagnostics()
    enum Operation: String, Codable, CaseIterable, Sendable {
        case libraryOpen, libraryRefresh, search, searchCacheScan, importBatch, sync, export, restore, pdfThumbnail, pdfPage, pdfOpen
        var title: String {
            switch self {
            case .libraryOpen: "Open library"
            case .libraryRefresh: "Refresh library"
            case .search: "Search"
            case .searchCacheScan: "Prepare search cache"
            case .importBatch: "Import batch"
            case .sync: "Sync pass"
            case .export: "Export backup"
            case .restore: "Restore backup"
            case .pdfThumbnail: "Render PDF thumbnail"
            case .pdfPage: "Render PDF page"
            case .pdfOpen: "Open PDF"
            }
        }
    }
    enum Outcome: String, Codable, Sendable { case completed, failed, cancelled, needsAttention }
    struct Span: Sendable {
        fileprivate let generation: UUID
        fileprivate let operation: Operation
        fileprivate let start: ContinuousClock.Instant
    }
    struct Event: Codable, Sendable {
        let operation: Operation
        let outcome: Outcome
        let milliseconds: Double
        let items: Int
    }
    struct Pulse: Codable, Sendable {
        let elapsedSeconds: Double
        let schedulingDelayMilliseconds: Double
        let footprintBytes: UInt64?
    }
    struct Snapshot: Codable, Sendable {
        let enabled: Bool
        let events: [Event]
        let pulses: [Pulse]
        let droppedEvents: Int
        let droppedPulses: Int
    }
    private struct State {
        var enabled = false
        var generation = UUID()
        var start = ContinuousClock.now
        var events: [Event] = []
        var pulses: [Pulse] = []
        var droppedEvents = 0
        var droppedPulses = 0
    }
    private let state = Mutex(State())
    static let eventLimit = 512
    static let pulseLimit = 1_000

    var recordingGeneration: UUID? {
        state.withLock { $0.enabled ? $0.generation : nil }
    }

    func setEnabled(_ enabled: Bool) {
        state.withLock { value in
            // Fence spans from a previous recording, including after off/on.
            guard enabled != value.enabled else { return }
            value = State(enabled: enabled)
        }
    }
    func clear() {
        state.withLock { value in value = State(enabled: value.enabled) }
    }
    func begin(_ operation: Operation) -> Span? {
        state.withLock { value in
            value.enabled ? Span(generation: value.generation, operation: operation, start: .now) : nil
        }
    }
    func end(_ span: Span?, outcome: Outcome = .completed, items: Int = 0) {
        guard let span else { return }
        let duration = span.start.duration(to: .now)
        let event = Event(operation: span.operation, outcome: outcome,
            milliseconds: Self.seconds(duration) * 1_000, items: max(0, items))
        state.withLock { value in
            guard value.enabled, value.generation == span.generation else { return }
            if value.events.count == Self.eventLimit { value.events.removeFirst(); value.droppedEvents += 1 }
            value.events.append(event)
        }
    }
    func pulse(delay: Duration, footprint: UInt64?) {
        state.withLock { value in
            guard value.enabled else { return }
            if value.pulses.count == Self.pulseLimit { value.pulses.removeFirst(); value.droppedPulses += 1 }
            value.pulses.append(.init(elapsedSeconds: Self.seconds(value.start.duration(to: .now)),
                schedulingDelayMilliseconds: max(0, Self.seconds(delay) * 1_000), footprintBytes: footprint))
        }
    }
    func snapshot() -> Snapshot {
        state.withLock { .init(enabled: $0.enabled, events: $0.events, pulses: $0.pulses,
                              droppedEvents: $0.droppedEvents, droppedPulses: $0.droppedPulses) }
    }
    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
    static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}

/// Weak witnesses of objects the reader has relinquished. No PDF content, paths,
/// object addresses, or strong references are retained. This is lifetime evidence,
/// not proof of a leak: native view teardown can legitimately finish later.
@MainActor final class PDFLifetimeDiagnostics {
    static let shared = PDFLifetimeDiagnostics()
    static let witnessLimit = 256
    static let settlementDelay: Duration = .seconds(5)
    enum Kind: String, Codable, CaseIterable, Sendable {
        case controller, view, document
        var title: String {
            switch self {
            case .controller: "Closed PDF readers"
            case .view: "Detached PDF views"
            case .document: "Detached PDF documents"
            }
        }
    }
    struct Counts: Codable, Sendable, Identifiable {
        let kind: Kind
        var released = 0
        var settling = 0
        var aliveAfterSettlement = 0
        var id: Kind { kind }
    }
    struct Snapshot: Codable, Sendable {
        let counts: [Counts]
        let droppedWitnesses: Int
    }
    private struct Witness {
        weak var object: AnyObject?
        let kind: Kind
        let retired: ContinuousClock.Instant
    }
    private let recorder: PerformanceDiagnostics
    private var generation: UUID?
    private var witnesses: [Witness] = []
    private var droppedWitnesses = 0

    init(recorder: PerformanceDiagnostics = .shared) { self.recorder = recorder }

    private func synchronizeRecording() {
        let current = recorder.recordingGeneration
        if current != generation {
            witnesses.removeAll(); droppedWitnesses = 0; generation = current
        }
    }

    func retire(_ object: AnyObject, kind: Kind, at now: ContinuousClock.Instant = .now) {
        synchronizeRecording()
        guard generation != nil else { return }
        guard !witnesses.contains(where: { $0.kind == kind && $0.object === object }) else { return }
        if witnesses.count == Self.witnessLimit { witnesses.removeFirst(); droppedWitnesses += 1 }
        witnesses.append(Witness(object: object, kind: kind, retired: now))
    }

    func snapshot(at now: ContinuousClock.Instant = .now) -> Snapshot {
        synchronizeRecording()
        let counts = Kind.allCases.map { kind in
            var result = Counts(kind: kind)
            for witness in witnesses where witness.kind == kind {
                if witness.object == nil { result.released += 1 }
                else if witness.retired.duration(to: now) < Self.settlementDelay { result.settling += 1 }
                else { result.aliveAfterSettlement += 1 }
            }
            return result
        }
        return Snapshot(counts: counts, droppedWitnesses: droppedWitnesses)
    }
}

enum GatherBuildIdentity {
    /// UUIDs come from the loaded binaries, so rebuilding from Xcode also changes
    /// the identity. Debug's executable stub alone does not identify the app code.
    static let binaryID: String = {
        var images: [(String, String)] = []
        for index in 0..<_dyld_image_count() {
            guard let name = _dyld_get_image_name(index), let header = _dyld_get_image_header(index) else { continue }
            let path = String(cString: name)
            guard path.hasPrefix(Bundle.main.bundlePath + "/"), header.pointee.magic == MH_MAGIC_64 else { continue }
            var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            for _ in 0..<header.pointee.ncmds {
                let load = command.load(as: load_command.self)
                guard load.cmdsize >= MemoryLayout<load_command>.size else { break }
                if load.cmd == LC_UUID {
                    let uuid = command.load(as: uuid_command.self).uuid
                    images.append((URL(fileURLWithPath: path).lastPathComponent, UUID(uuid: uuid).uuidString))
                    break
                }
                command = command.advanced(by: Int(load.cmdsize))
            }
        }
        return images.sorted { $0.0 < $1.0 }.map { $0.0 + ":" + $0.1 }.joined(separator: ", ")
    }()
    static var label: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local"
        return "Gather \(version) (\(number))"
    }
}
