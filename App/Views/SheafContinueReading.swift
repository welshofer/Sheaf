import SwiftUI

/// Expanding this branch leaves the reader alone. Only a tap on a saved
/// place asks it to open a PDF and go to the page shown.
struct SheafContinueReading: View {
    let reading: SheafReadingList
    let store: PDFLibraryStore
    @Binding var expanded: Bool
    let open: (UUID, Int) -> Void

    @State private var confirmingClear = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var coverWidth: CGFloat = 24

    var body: some View {
        let entries = reading.entries(in: store)
        if !entries.isEmpty {
            #if os(macOS)
            DisclosureGroup(isExpanded: $expanded) {
                if expanded { rows(entries) }
            } label: {
                header(count: entries.count)
            }
            .selectionDisabled()
            #else
            header(count: entries.count)
            if expanded { rows(entries).padding(.leading, 22) }
            #endif
        }
    }

    private func header(count: Int) -> some View {
        let summary = count == 1 ? "1 PDF" : "\(count.formatted()) PDFs"
        return Button { expanded.toggle() } label: {
            HStack(spacing: 8) {
                Label("Continue Reading", systemImage: "book")
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                Spacer(minLength: 4)
                Text(count.formatted()).font(.caption).foregroundStyle(.secondary)
                #if os(iOS)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                #endif
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .selectionDisabled()
        .accessibilityLabel("Continue Reading")
        .accessibilityValue(summary + (expanded ? ", expanded" : ", collapsed"))
        .accessibilityIdentifier("library.branch.continueReading")
        .contextMenu {
            Button("Clear Continue Reading…", systemImage: "xmark.circle") { confirmingClear = true }
        }
        .confirmationDialog("Clear Continue Reading?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear List", role: .destructive) { reading.clear(); expanded = false }
        } message: {
            Text("This clears the list on this device. Your PDFs stay in your library and folder.")
        }
    }

    private func rows(_ entries: [SheafReadingList.Entry]) -> some View {
        ForEach(entries) { entry in
            if let document = store.document(entry.id) {
                let progress = "Page \(entry.page.formatted()) of \(entry.pageCount.formatted())"
                Button {
                    guard reading.entries(in: store).contains(entry) else { return }
                    open(entry.id, entry.page)
                } label: {
                    HStack(spacing: 8) {
                        SheafCover(document: document, folder: store.folder, cornerRadius: 2, size: .row)
                            .frame(width: coverWidth, height: coverWidth * 1.3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(document.title).lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                            Text(progress).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .selectionDisabled()
                .help(document.title + "\n" + document.relativePath)
                .accessibilityLabel(document.title)
                .accessibilityValue(progress)
                .accessibilityHint("Resumes reading on this page")
                .accessibilityIdentifier("reading.document." + document.filename)
                .contextMenu {
                    Button("Remove from Continue Reading", systemImage: "minus.circle") {
                        reading.forget(ids: [entry.id])
                    }
                }
            }
        }
    }
}
