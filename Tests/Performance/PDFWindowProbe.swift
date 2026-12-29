import AppKit
import Foundation
import PDFKit

/// A live-window component probe, not a library or end-to-end acceptance test.
/// Compiled separately by run_pdf_window_probe.py; never part of the shipping app.
@main
@MainActor
enum PDFWindowProbe {
    static func main() {
        guard CommandLine.arguments.count == 8,
              let cycles = Int(CommandLine.arguments[3]), (1...10).contains(cycles),
              ["control", "accessibility"].contains(CommandLine.arguments[4]),
              CommandLine.arguments[5] == "native",
              ["all", "singlePage"].contains(CommandLine.arguments[6]),
              let dwell = Int(CommandLine.arguments[7]), (1...30).contains(dwell) else {
            fatalError("Expected fixtures, output, cycles, condition, native backend, layouts, dwell seconds")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ProbeDelegate(
            fixtures: URL(fileURLWithPath: CommandLine.arguments[1]),
            output: URL(fileURLWithPath: CommandLine.arguments[2]),
            cycles: cycles, condition: CommandLine.arguments[4], backend: CommandLine.arguments[5],
            singlePageOnly: CommandLine.arguments[6] == "singlePage", dwell: dwell)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class ProbeDelegate: NSObject, NSApplicationDelegate {
    let fixtures: URL
    let output: URL
    let cycles: Int
    let condition: String
    let backend: String
    let singlePageOnly: Bool
    let dwell: Int
    let budget = BackgroundWorkBudget(monitorsSystem: false)
    var window: NSWindow?
    var reader: PDFReaderController?
    var sampler: Task<Void, Never>?
    let start = ContinuousClock.now
    var stage = "launch"
    var eventFile: FileHandle?
    var peakFootprint: UInt64 = 0
    var maxDelayMilliseconds: Double = 0
    var hiddenSamples = 0
    var sampleCount = 0

    init(fixtures: URL, output: URL, cycles: Int, condition: String,
         backend: String, singlePageOnly: Bool, dwell: Int) {
        self.fixtures = fixtures; self.output = output; self.cycles = cycles; self.condition = condition
        self.backend = backend; self.singlePageOnly = singlePageOnly; self.dwell = dwell
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            // The launcher generates and hashes both fixtures. Refuse missing or
            // mismatched page counts as a second check before any rendering.
            for (name, count) in [("Synthetic text.pdf", 300), ("Synthetic scans.pdf", 120)] {
                guard let pdf = CGPDFDocument(fixtures.appendingPathComponent(name) as CFURL),
                      pdf.numberOfPages == count else { throw ProbeError.fixture }
            }
            guard FileManager.default.createFile(atPath: output.appendingPathComponent("events.jsonl").path,
                                                  contents: nil) else { throw ProbeError.output }
            eventFile = try FileHandle(forWritingTo: output.appendingPathComponent("events.jsonl"))
            PerformanceDiagnostics.shared.setEnabled(true)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 850),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Sheaf PDF Window Probe — synthetic documents"
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
            showEmptyWindow()
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            sampler = Task { [weak self] in
                while !Task.isCancelled {
                    let expected = ContinuousClock.now + .milliseconds(500)
                    do { try await Task.sleep(until: expected, clock: .continuous) } catch { return }
                    guard let self else { return }
                    let delay = seconds(expected.duration(to: .now)) * 1_000
                    maxDelayMilliseconds = max(maxDelayMilliseconds, delay)
                    sampleCount += 1
                    if window.occlusionState.contains(.visible) == false { hiddenSamples += 1 }
                    record("sample", extra: ["delayMilliseconds": max(0, delay)])
                }
            }
            Task {
                do { try await runScenario(); finish(success: true) }
                catch { record("failure", extra: ["description": String(describing: error)]); finish(success: false) }
            }
        } catch { fputs("Probe setup failed: \(error)\n", stderr); exit(1) }
    }

    func runScenario() async throws {
        // Baseline and final holds allow /usr/bin/leaks without an AX request.
        stage = "baseline"
        record("checkpoint")
        try await Task.sleep(for: .seconds(15))
        for cycle in 1...cycles {
            for (name, count) in [("Synthetic scans.pdf", 120), ("Synthetic text.pdf", 300)] {
                stage = "cycle-\(cycle)-\(count)-open"
                reader = PDFReaderController(workBudget: budget)
                await reader!.open(fixtures.appendingPathComponent(name),
                                   layout: singlePageOnly ? .singlePage : .continuous, separateCover: false)
                guard reader?.pageCount == count else { throw ProbeError.fixture }
                autoreleasepool {
                    let view = reader!.view
                    window?.contentView = view
                    view.autoresizingMask = [.width, .height]
                }
                let layouts: [PDFReadingLayout] = singlePageOnly ? [.singlePage] : [.continuous, .singlePage, .twoUp]
                for layout in layouts {
                    for page in [1, count / 2, count] {
                        stage = "cycle-\(cycle)-\(count)-\(layout.rawValue)-\(page)"
                        autoreleasepool {
                            reader!.setLayout(layout, separateCover: false)
                            reader!.go(to: page)
                            reader!.view.layoutDocumentView()
                            reader!.view.displayIfNeeded()
                        }
                        // External inspection is the only intended condition difference.
                        // No .string, character count, selection, or accessibility reads here.
                        record("navigation", extra: ["requestedPage": page, "layout": layout.rawValue])
                        try await Task.sleep(for: .seconds(dwell))
                        record("displayed", extra: ["actualPage": reader!.currentPage,
                            "nativeMode": reader!.view.displayMode.rawValue])
                    }
                }
                stage = "cycle-\(cycle)-\(count)-closed"
                autoreleasepool {
                    showEmptyWindow()
                    PDFLifetimeDiagnostics.shared.retire(reader!, kind: .controller)
                    reader!.close()
                    reader = nil
                }
                for wait in [5, 10, 15] {
                    try await Task.sleep(for: .seconds(wait))
                    record("settled", extra: ["secondsAfterClose": wait == 5 ? 5 : (wait == 10 ? 15 : 30),
                                              "lifetimes": lifetimeDictionary()])
                }
            }
        }
        stage = "final-hold"
        record("checkpoint", extra: ["lifetimes": lifetimeDictionary()])
        try await Task.sleep(for: .seconds(20))
    }

    func showEmptyWindow() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 850))
        let label = NSTextField(labelWithString: "Synthetic PDF component measurement\nNo library is opened")
        label.frame = NSRect(x: 30, y: 400, width: 600, height: 50)
        view.addSubview(label)
        window?.contentView = view
    }

    func lifetimeDictionary() -> [String: Any] {
        let snapshot = PDFLifetimeDiagnostics.shared.snapshot()
        return Dictionary(uniqueKeysWithValues: snapshot.counts.map {
            ($0.kind.rawValue, ["released": $0.released, "settling": $0.settling,
                               "aliveAfterSettlement": $0.aliveAfterSettlement])
        }).merging(["droppedWitnesses": snapshot.droppedWitnesses]) { first, _ in first }
    }

    func record(_ event: String, extra: [String: Any] = [:]) {
        let footprint = PerformanceDiagnostics.footprint() ?? 0
        peakFootprint = max(peakFootprint, footprint)
        var row: [String: Any] = ["event": event, "stage": stage, "condition": condition,
            "backend": backend, "unixTime": Date().timeIntervalSince1970,
            "seconds": seconds(start.duration(to: .now)), "footprintBytes": footprint,
            "visible": window?.occlusionState.contains(.visible) == true,
            "active": NSApplication.shared.isActive,
            "thermalState": ProcessInfo.processInfo.thermalState.rawValue]
        row.merge(extra) { _, value in value }
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            data.append(10)
            try eventFile?.write(contentsOf: data)
        } catch { fputs("Could not record measurement\n", stderr); exit(1) }
    }

    func finish(success: Bool) {
        sampler?.cancel(); sampler = nil
        record("finished", extra: ["success": success, "lifetimes": lifetimeDictionary(),
            "peakFootprintBytes": peakFootprint, "maxDelayMilliseconds": maxDelayMilliseconds,
            "sampleCount": sampleCount, "hiddenSamples": hiddenSamples])
        try? eventFile?.close()
        window?.orderOut(nil)
        exit(success ? 0 : 1)
    }

    func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    enum ProbeError: Error { case fixture, output }
}
