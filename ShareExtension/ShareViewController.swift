@preconcurrency import UIKit
import SwiftUI
import SheafCore
import Observation
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    private let progress = ShareProgressState()
    override func viewDidLoad() {
        super.viewDidLoad()
        let form = ShareForm(progress: progress) { [weak self] context in
            guard let self else { return "The share session ended. Please try again." }
            return await save(context: context)
        } onCancel: { [weak self] in
            self?.extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
        }
        let host = UIHostingController(rootView: form)
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }

    private func save(context: String) async -> String? {
        guard let inbox = AppGroup.inboxURL else {
            return "The shared inbox is unavailable. Configure the same App Group for Sheaf and its share extension in Xcode."
        }
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else { return "This app did not provide a supported attachment." }
        let id = UUID()
        var ownedStaging: URL?
        let final = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        var status = ShareCaptureStatus(id: id, expectedAttachments: providers.count)
        progress.batchID = id; progress.total = providers.count; progress.current = 0; progress.fraction = nil
        defer { if progress.batchID == id { progress.batchID = nil } }
        do {
            try IntakeEnvelope.validate(context: context, attachmentCount: providers.count)
            let staging = try IntakeValidation.createStagingDirectory(in: inbox, id: id)
            ownedStaging = staging
            try status.write(to: staging)
            // Each attachment Sheaf cannot keep, or that is over its own size
            // limit, is left out and counted; the rest of the share is kept.
            let batch = try await SharedAttachmentStager.stageBatch(providers, folder: staging, policy: .sheaf,
                willStage: { [progress] index in progress.current = index + 1; progress.fraction = nil },
                progress: { [weak self] index, update in
                    Task { @MainActor [weak self] in
                        guard let self, self.progress.batchID == id, self.progress.current == index + 1 else { return }
                        self.progress.fraction = update.fraction
                    }
                },
                didStage: { index, staged in
                    status.expectedAttachments = min(IntakeEnvelope.maximumAttachments,
                                                     staged.filenames.count + providers.count - index - 1)
                    status.completedAttachments = staged.filenames.count; status.updatedAt = .now
                    try status.write(to: staging)
                })
            // Nothing kept: the reason names what was too large as well as what Sheaf does not take.
            if let reason = batch.nothingKeptReason(for: .sheaf) { throw ShareError.nothingKept(reason) }
            let envelope = IntakeEnvelope(id: id, context: context, filenames: batch.filenames,
                                          skippedAttachments: batch.skipped > 0 ? batch.skipped : nil,
                                          oversizedAttachments: batch.oversized > 0 ? batch.oversized : nil)
            try JSONEncoder().encode(envelope).write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: staging.appendingPathComponent(".status.json"))
            _ = try IntakeValidation.read(folder: staging, expectedID: id)
            // One rename publishes the complete batch; the app ignores dot-prefixed directories.
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: staging, to: final)
            extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            return nil
        } catch {
            let reason = (error as? SharedAttachmentStager.StageError)?.message(for: .sheaf) ?? error.localizedDescription
            status.phase = error is CancellationError ? .cancelled : .failed
            // Provider errors may include personal paths. Keep them out of
            // the durable receipt shared with the app.
            status.updatedAt = .now
            if let staging = ownedStaging {
                if status.completedAttachments == 0 { try? FileManager.default.removeItem(at: staging) }
                else { try? status.write(to: staging) }
            }
            return error is CancellationError ? "Sharing cancelled. Nothing was added to Sheaf." :
                reason + " Nothing was added to Sheaf."
        }
    }

    private enum ShareError: LocalizedError {
        /// Carries `BatchResult.nothingKeptReason`, where the sentence is chosen and checked.
        case nothingKept(String)
        var errorDescription: String? {
            switch self {
            case .nothingKept(let reason): reason
            }
        }
    }
}

@MainActor @Observable
private final class ShareProgressState {
    var batchID: UUID?
    var current = 0
    var total = 0
    var fraction: Double?
}

private struct ShareForm: View {
    let progress: ShareProgressState
    let onSave: @MainActor (String) async -> String?
    let onCancel: @MainActor () -> Void
    @State private var context = ""
    @State private var saving = false
    @State private var cancelling = false
    @State private var saveTask: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("Add it to Sheaf", systemImage: "tray.and.arrow.down.fill").font(.title2.bold())
                    Text("Add a note now to make it easier to find later.").foregroundStyle(.secondary)
                }
                Section("Notes · optional") {
                    TextField("What will help you find this later?", text: $context, axis: .vertical).lineLimit(3...6)
                }
                Section {
                    Text("Saved on this device now. Open Sheaf to copy it into your PDF folder. PDFs are added as they are; a photo or screenshot becomes a one-page PDF.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if saving {
                    Section {
                        Text(cancelling ? "Cancelling…" : "Attachment \(progress.current) of \(progress.total)")
                        if let fraction = progress.fraction { ProgressView(value: fraction) }
                        else { ProgressView("Waiting for the source app…") }
                    }
                }
                if let message { Text(message).foregroundStyle(.red) }
            }
            .navigationTitle("Sheaf")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(cancelling ? "Cancelling…" : "Cancel") {
                        if saving { cancelling = true; saveTask?.cancel() }
                        else { onCancel() }
                    }.disabled(cancelling)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        saving = true
                        saveTask = Task {
                            message = await onSave(context)
                            saving = false; saveTask = nil
                            if cancelling { onCancel() }
                        }
                    }.disabled(saving)
                }
            }
        }.tint(.teal).interactiveDismissDisabled(saving)
            .onDisappear { saveTask?.cancel() }
    }
}
