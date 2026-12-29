import SwiftUI
import UniformTypeIdentifiers

@MainActor final class PerformanceMonitor {
    static let shared = PerformanceMonitor()
    private var activeScenes: Set<UUID> = []
    private var enabled = false
    private var task: Task<Void, Never>?

    func setEnabled(_ value: Bool) {
        enabled = value
        PerformanceDiagnostics.shared.setEnabled(value)
        _ = PDFLifetimeDiagnostics.shared.snapshot()
        update()
    }
    func setActive(_ value: Bool, scene: UUID) {
        if value { activeScenes.insert(scene) } else { activeScenes.remove(scene) }
        update()
    }
    private func update() {
        guard enabled, !activeScenes.isEmpty else { task?.cancel(); task = nil; return }
        guard task == nil else { return }
        task = Task {
            while !Task.isCancelled {
                let expected = ContinuousClock.now + .seconds(2)
                do { try await Task.sleep(until: expected, clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                PerformanceDiagnostics.shared.pulse(delay: expected.duration(to: .now),
                    footprint: PerformanceDiagnostics.footprint())
            }
        }
    }
}

struct PerformanceDiagnosticsLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var sceneID = UUID()
    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                PerformanceMonitor.shared.setActive(phase == .active, scene: sceneID)
            }
            .onDisappear { PerformanceMonitor.shared.setActive(false, scene: sceneID) }
    }
}

struct PerformanceDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("gatherPerformanceDiagnostics") private var enabled = false
    @State private var snapshot = PerformanceDiagnostics.shared.snapshot()
    @State private var pdfLifetimes = PDFLifetimeDiagnostics.shared.snapshot()
    @State private var report = ""
    @State private var exportDocument = PerformanceSnapshotDocument(text: "")
    @State private var showingExport = false
    @State private var exportError = ""
    @State private var showingExportError = false

    var body: some View {
        NavigationStack {
            List {
                Section("This build") {
                    Text(GatherBuildIdentity.label).font(.headline)
                    Text(GatherBuildIdentity.binaryID.isEmpty ? "Binary identity unavailable" : GatherBuildIdentity.binaryID)
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
                Section("Local performance recording") {
                    Toggle("Record performance", isOn: $enabled)
                        .onChange(of: enabled) { _, value in PerformanceMonitor.shared.setEnabled(value); refresh() }
                    Text("Records operation times and foreground memory samples on this device. No document names, text, searches, URLs, or credentials are recorded. Nothing is uploaded automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Turning recording off clears it. Up to 512 operations and 1,000 memory samples are kept in memory; closing Gather clears them.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Refresh measurements") { refresh() }
                        Button("Clear recording") { PerformanceDiagnostics.shared.clear(); refresh() }
                    }
                }
                Section("Recorded measurements") {
                    LabeledContent("Operations", value: snapshot.events.count.formatted())
                    LabeledContent("Foreground samples", value: snapshot.pulses.count.formatted())
                    if snapshot.droppedEvents > 0 || snapshot.droppedPulses > 0 {
                        Text("Older measurements omitted: \(snapshot.droppedEvents.formatted()) operations and \(snapshot.droppedPulses.formatted()) samples. Values below cover only the retained recording.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let bytes = snapshot.pulses.last?.footprintBytes {
                        LabeledContent("Latest footprint", value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory))
                    }
                    if let delay = snapshot.pulses.map(\.schedulingDelayMilliseconds).max() {
                        LabeledContent("Longest scheduling delay", value: "\(Int(delay.rounded())) ms")
                    }
                    Text("Operation completion means the pass returned; it does not confirm that iCloud has received every file.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Samples arrive every two seconds while a Gather window is active. Scheduling delay is a responsiveness signal, not a frame-rate or crash measurement. Peaks between samples can be missed.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(PerformanceDiagnostics.Operation.allCases, id: \.self) { operation in
                        let events = snapshot.events.filter { $0.operation == operation }
                        if let slowest = events.map(\.milliseconds).max() {
                            LabeledContent(operation.title, value: "\(events.count) · max \(Int(slowest.rounded())) ms")
                        }
                    }
                }
                Section("PDF reader lifetimes") {
                    ForEach(pdfLifetimes.counts) { count in
                        LabeledContent(count.kind.title,
                            value: "\(count.released) released · \(count.settling) settling · \(count.aliveAfterSettlement) still alive")
                    }
                    Text("Weak references check whether closed readers and detached native views/documents disappear. Still alive means at least five seconds after release by Gather; it is a lead for investigation, not proof of a leak. Refresh after closing a PDF. Framework allocations are not measured here.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Only the latest \(PDFLifetimeDiagnostics.witnessLimit) objects are tracked. Older witnesses omitted: \(pdfLifetimes.droppedWitnesses.formatted()).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Button("Save diagnostic snapshot", systemImage: "square.and.arrow.down") {
                        refresh()
                        exportDocument = PerformanceSnapshotDocument(text: report)
                        showingExport = true
                    }
                    .disabled(report.isEmpty)
                    ShareLink("Share diagnostic snapshot", item: report).disabled(report.isEmpty)
                    Text("The shared snapshot includes the build identity, OS version, and the measurements shown here. Refresh before sharing to include new samples.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Performance")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } } }
            .onAppear { refresh() }
        }
        #if os(macOS)
        .frame(minWidth: 320, idealWidth: 600, minHeight: 440)
        #endif
        .fileExporter(isPresented: $showingExport, document: exportDocument,
            contentType: .json, defaultFilename: "Gather-diagnostics") { result in
                if case .failure(let error) = result {
                    let cocoa = error as NSError
                    guard cocoa.domain != NSCocoaErrorDomain || cocoa.code != NSUserCancelledError else { return }
                    exportError = error.localizedDescription
                    showingExportError = true
                }
            }
        .alert("Couldn’t save diagnostics", isPresented: $showingExportError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError)
        }
    }

    private func refresh() {
        snapshot = PerformanceDiagnostics.shared.snapshot()
        pdfLifetimes = PDFLifetimeDiagnostics.shared.snapshot()
        struct Report: Encodable {
            let format = 2
            let build: String
            let binaries: String
            let os: String
            let measurements: PerformanceDiagnostics.Snapshot
            let pdfLifetimes: PDFLifetimeDiagnostics.Snapshot
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let value = Report(build: GatherBuildIdentity.label, binaries: GatherBuildIdentity.binaryID,
            os: ProcessInfo.processInfo.operatingSystemVersionString, measurements: snapshot, pdfLifetimes: pdfLifetimes)
        report = (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

private struct PerformanceSnapshotDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
