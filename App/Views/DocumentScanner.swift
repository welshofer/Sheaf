#if os(iOS)
import SwiftUI
import VisionKit
import SheafCore

@MainActor
struct DocumentScanner: View {
    private static var syntheticScan: Bool {
        #if DEBUG && targetEnvironment(simulator)
        SheafSmokeFixture.scanRecovery
        #else
        false
        #endif
    }
    static var isSupported: Bool { syntheticScan || VNDocumentCameraViewController.isSupported }
    /// Returns the reason the PDF could not be kept, or nil after publication.
    let onSave: @MainActor (URL) async -> String?
    let onFailure: @MainActor (Error) -> Void
    let onCancel: @MainActor () -> Void
    @State private var saveTask: Task<Void, Never>?
    @State private var completedPages = 0
    @State private var totalPages = 0
    @State private var phase = "Preparing scan…"
    @State private var cancelling = false

    @State private var pending: ScanPDFWriter.FinishedScan?
    @State private var failure = ""
    @State private var confirmingDiscard = false

    var body: some View {
        ZStack {
            if let pending {
                ScrollView {
                    VStack(spacing: 16) {
                        Text("Scan hasn’t been saved").font(.title2.bold())
                        Text(failure)
                        Text("Keep this screen open. Closing the app may lose these pages.")
                            .foregroundStyle(.secondary)
                        Button("Retry Save") { retry(pending) }.buttonStyle(.borderedProminent)
                        Button("Discard Scan…", role: .destructive) { confirmingDiscard = true }
                    }
                    .disabled(saveTask != nil)
                    .multilineTextAlignment(.center).padding(32)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.center, for: .alignment)
                .alert("Discard this scan?", isPresented: $confirmingDiscard) {
                    Button("Discard Scan", role: .destructive) {
                        saveTask = Task {
                            await pending.writer.discard()
                            onCancel()
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("The unsaved pages will be lost.") }
            } else if Self.syntheticScan {
                #if DEBUG && targetEnvironment(simulator)
                Color.clear.onAppear {
                    save(pageCount: 2) { SheafSmokeFixture.scanPage($0) }
                }
                #endif
            } else {
                Camera(onScan: { scan in
                    save(pageCount: scan.pageCount) { scan.imageOfPage(at: $0) }
                }, onCancel: onCancel, onFailure: onFailure)
            }
        }
        .overlay {
            if saveTask != nil {
                ScanSaveProgress(completedPages: completedPages, totalPages: totalPages,
                                 phase: phase, cancelling: cancelling) {
                    cancelling = true
                    saveTask?.cancel()
                }
            }
        }
        .interactiveDismissDisabled(saveTask != nil || pending != nil)
        .onDisappear { saveTask?.cancel() }
    }

    private func retry(_ scan: ScanPDFWriter.FinishedScan) {
        guard saveTask == nil else { return }
        cancelling = false
        saveTask = ScanPDFWriter.startSave(holding: Self.backgroundTime) {
            await publish(scan)
            saveTask = nil
        }
    }

    private func publish(_ scan: ScanPDFWriter.FinishedScan) async {
        phase = "Saving to your library…"
        if let reason = await scan.publish(onSave) {
            if Task.isCancelled {
                // A cancelled retry still has the last completed scan.
                if pending == nil { await scan.writer.discard(); onCancel() }
            } else {
                failure = reason
                pending = scan
            }
        } else {
            onCancel()
        }
    }

    private func save(pageCount: Int, imageOfPage: @escaping @MainActor (Int) -> UIImage) {
        guard saveTask == nil else { return }
        totalPages = pageCount; completedPages = 0; cancelling = false
        // The pages exist only in memory and in the temporary PDF until onSave has put the
        // scan in the folder or the inbox, so the save holds background time until it ends
        // (see ScanPDFWriter.startSave).
        saveTask = ScanPDFWriter.startSave(holding: Self.backgroundTime) {
            let writer = ScanPDFWriter()
            do {
                try await writer.begin(pageCount: pageCount)
                for index in 0..<pageCount {
                    // Let the progress and Cancel button render before acquiring
                    // the next UIImage. No array of camera pages is retained.
                    await Task.yield()
                    try Task.checkCancellation()
                    phase = "Preparing page…"
                    let data: Data = try autoreleasepool {
                        let image = imageOfPage(index)
                        let width = image.size.width * image.scale
                        let height = image.size.height * image.scale
                        guard width.isFinite, height.isFinite, width > 0, height > 0,
                              width <= CGFloat(ScanPDFWriter.maximumDimension), height <= CGFloat(ScanPDFWriter.maximumDimension),
                              width * height <= CGFloat(ScanPDFWriter.maximumPixels),
                              let data = image.jpegData(compressionQuality: 1),
                              data.count <= ScanPDFWriter.maximumPageBytes else { throw ScanPDFWriter.WriteError.invalidPage }
                        return data
                    }
                    try Task.checkCancellation()
                    phase = "Writing page…"
                    try await writer.append(encodedPage: data)
                    completedPages = index + 1
                }
                phase = "Finishing PDF…"
                let prepared = try await writer.finish()
                try Task.checkCancellation()
                await publish(.init(pdf: prepared, writer: writer))
            } catch is CancellationError {
                await writer.discard()
                onCancel()
            } catch {
                await writer.discard()
                onFailure(error)
            }
            saveTask = nil
        }
    }

    /// UIApplication's background tasks, which let a save go on for a short while after the
    /// phone is locked or Sheaf is left.
    private static let backgroundTime = ScanPDFWriter.BackgroundTime(begin: { expired in
        let task = UIApplication.shared.beginBackgroundTask(withName: "Saving scan", expirationHandler: expired)
        return task == .invalid ? nil : task.rawValue
    }, end: { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: $0)) })

    private struct Camera: UIViewControllerRepresentable {
        let onScan: @MainActor (VNDocumentCameraScan) -> Void
        let onCancel: @MainActor () -> Void
        let onFailure: @MainActor (Error) -> Void
        func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
            let controller = VNDocumentCameraViewController()
            controller.delegate = context.coordinator
            return controller
        }
        func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}
        func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

        @MainActor final class Coordinator: NSObject, @MainActor VNDocumentCameraViewControllerDelegate {
            let parent: Camera
            init(parent: Camera) { self.parent = parent }
            func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { parent.onCancel() }
            func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
                parent.onFailure(error)
            }
            func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
                parent.onScan(scan)
            }
        }
    }
}

/// Keep app-owned save controls together and clear of the active fold/camera.
/// The system scanner still owns camera selection and capture presentation.
private struct ScanSaveProgress: View {
    let completedPages: Int
    let totalPages: Int
    let phase: String
    let cancelling: Bool
    let cancel: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size).insetBy(dx: 16, dy: 16)
            if let area = ReaderPalettePlacement.largestAvailableArea(in: bounds, avoiding: exclusions(in: geometry)) {
                VStack(spacing: 8) {
                    if area.height >= 120 && area.width >= 160 {
                        ScrollView {
                            VStack(spacing: 16) {
                                Text(cancelling ? "Cancelling…" : "Saving scan").font(.title2.bold())
                                if completedPages < totalPages {
                                    ProgressView(value: Double(completedPages), total: Double(max(1, totalPages)))
                                    Text("Page \(completedPages + 1) of \(totalPages)").monospacedDigit()
                                } else { ProgressView() }
                                Text(phase).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(8)
                        }
                        .defaultScrollAnchor(.center, for: .alignment)
                    }
                    Button(role: .cancel, action: cancel) {
                        if area.height >= 120 && area.width >= 160 {
                            Label("Cancel", systemImage: "xmark").frame(minHeight: 44)
                        } else {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }
                    }
                    .accessibilityLabel("Cancel saving scan")
                    .disabled(cancelling)
                }
                .frame(width: min(420, area.width), height: area.height)
                .position(x: area.midX, y: area.midY)
            }
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    }

    private func exclusions(in geometry: GeometryProxy) -> [CGRect] {
        #if GATHER_HAS_DUO_API
        if #available(iOS 27.1, *) {
            return geometry.reservedRegions(kind: .division, options: .includeInactive, layoutDirectionBehavior: .fixed)
                .filter(\.isActive).map(\.frame)
                + geometry.reservedRegions(kind: .occlusion, options: .includeInactive, layoutDirectionBehavior: .fixed)
                .filter(\.isActive).map(\.frame)
        }
        #endif
        return []
    }
}
#endif
