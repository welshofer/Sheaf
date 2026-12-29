import SwiftUI
import SheafCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A temporary comparison inside Find. The reader's PDFView, navigation and zoom
/// stay where they are. Only the saved page and an optional rendering are loaded.
struct SheafPageTextView<ReturnControl: View>: View {
    let passage: PDFSearchPassage
    let title: String
    let folder: PDFFolder
    let lease: PDFFileLease
    let digest: String
    let incomplete: Bool
    let load: @MainActor () async throws -> MatchedPageText
    let save: @MainActor (_ quote: String, _ note: String) async -> String?
    let back: () -> Void
    @ViewBuilder let returnControl: () -> ReturnControl

    @State private var page: MatchedPageText?
    @State private var failed = false
    @State private var comparing = false
    @State private var selection = NSRange(location: 0, length: 0)
    private enum Feedback { case copied, copiedWithSource, saved }
    @State private var feedback: Feedback?
    @State private var draft: PassageDraft?

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            HStack {
                backButton
                Spacer()
                Text("Page \(passage.cursor.page)").font(.headline)
                Spacer()
                returnControl()
            }
            .padding()
            Divider()
            #endif
            if let page {
                comparison(page)
                Divider()
                actions
                #if os(iOS)
                returnControl().font(.callout).padding(.bottom, 8)
                #endif
            } else if failed {
                ContentUnavailableView("Page Text Unavailable", systemImage: "text.page",
                    description: Text("Go back to Find and search again to check the latest text."))
            } else {
                ProgressView("Loading page text…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if os(iOS)
        .tint(.primary)
        .navigationTitle("Page \(passage.cursor.page)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { backButton } }
        #endif
        .task {
            do {
                let result = try await load()
                try Task.checkCancellation()
                page = result
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .sheet(item: $draft) { draft in
            SavePassageSheet(draft: draft) { note in
                if let error = await save(draft.quote, note) { return error }
                feedback = .saved
                AccessibilityNotification.Announcement("Passage saved").post()
                return nil
            }
        }
        .task(id: feedback) {
            guard feedback != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { feedback = nil }
        }
    }

    private var backButton: some View {
        Button("Find", systemImage: "chevron.backward", action: back)
            .accessibilityLabel("Back to Find")
            .accessibilityIdentifier("find.pageText.back")
    }

    private func comparison(_ page: MatchedPageText) -> some View {
        GeometryReader { size in
            let wide = size.size.width >= 680 || size.size.width > size.size.height * 1.4
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                if comparing {
                    OriginalPage(folder: folder, lease: lease, digest: digest, number: passage.cursor.page)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Extracted text").font(.headline).accessibilityAddTraits(.isHeader)
                    Text(incomplete ? "Some text couldn’t be read. Check the original for missing or misread words."
                                    : "Text recognition can misread words and numbers.")
                        .font(.footnote).foregroundStyle(.secondary)
                    SelectablePageText(page: page, selection: $selection) { copy($0) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding()
            }
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                pageActions
                copyActions
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack {
                HStack { pageActions }
                HStack { copyActions }
            }
            .labelStyle(.titleOnly)
            .fixedSize(horizontal: true, vertical: false)
            HStack {
                pageActions
                copyActions
            }
            .labelStyle(.iconOnly)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .buttonStyle(.bordered)
        .font(.callout)
        .padding(12)
    }

    @ViewBuilder private var pageActions: some View {
        Button(comparing ? "Hide Original" : "Show Original", systemImage: comparing ? "eye.slash" : "doc") {
            comparing.toggle()
        }
        .accessibilityIdentifier(comparing ? "find.pageText.extracted" : "find.pageText.original")
        Button(feedback == .saved ? "Saved" : "Save Passage",
               systemImage: feedback == .saved ? "checkmark" : "bookmark") {
            // Capture before presenting the note field, which can move focus and clear the selection.
            guard let quote = page?.quote(selection: selection) else { return }
            draft = PassageDraft(quote: quote, title: title, page: passage.cursor.page)
        }
        .accessibilityHint(selection.length == 0 ? "Save the Find excerpt with an optional note."
                                                : "Save the selection with an optional note.")
        .accessibilityIdentifier("find.pageText.save")
    }

    @ViewBuilder private var copyActions: some View {
        Button(feedback == .copied ? "Copied" : selection.length == 0 ? "Copy Passage" : "Copy Selection",
               systemImage: feedback == .copied ? "checkmark" : "doc.on.doc") {
            copy(selection)
        }
        .accessibilityHint(selection.length == 0 ? "Copies the excerpt shown in Find." : "Copies the selected text.")
        .accessibilityIdentifier("find.pageText.copy")
        Button(feedback == .copiedWithSource ? "Copied" : "Copy with Source",
               systemImage: feedback == .copiedWithSource ? "checkmark" : "text.quote") {
            copy(selection, withSource: true)
        }
        .accessibilityHint(selection.length == 0 ? "Copies the Find excerpt, PDF title and page number."
                                                : "Copies the selection, PDF title and page number.")
        .accessibilityIdentifier("find.pageText.copySource")
    }

    /// Toolbar, keyboard and selection menu use the same explicit device-only copy.
    private func copy(_ range: NSRange, withSource: Bool = false) {
        guard let text = page?.copyText(selection: range, sourceTitle: withSource ? title : nil),
              PassageClipboard.copy(text) else { return }
        feedback = withSource ? .copiedWithSource : .copied
        AccessibilityNotification.Announcement(withSource ? "Copied with source" : "Copied").post()
    }
}

@MainActor enum PassageClipboard {
    static func copy(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        #if os(iOS)
        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
        return true
        #else
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(text, forType: .string)
        #endif
    }
}

private struct PassageDraft: Identifiable {
    let id = UUID()
    let quote: String
    let title: String
    let page: Int
}

private struct SavePassageSheet: View {
    let draft: PassageDraft
    let save: @MainActor (String) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ScrollView {
                        Text(verbatim: draft.quote)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(minHeight: 96, maxHeight: 200)
                } header: {
                    Text("\(draft.title) · Page \(draft.page)").textCase(nil)
                }
                Section {
                    TextField("Note", text: $note, prompt: Text("Add a note (optional)"), axis: .vertical)
                        .lineLimit(3...6).labelsHidden().accessibilityLabel("Note")
                        .accessibilityIdentifier("find.savePassage.note")
                        .disabled(saving)
                } footer: {
                    Text("Find it in your library’s Saved Passages on this device. The PDF stays unchanged.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Save Passage")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                        .accessibilityIdentifier("find.savePassage.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saving = true }
                        .disabled(saving)
                        .accessibilityIdentifier("find.savePassage.confirm")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
        .interactiveDismissDisabled(saving || !note.isEmpty)
        .task(id: saving) {
            guard saving else { return }
            if let message = await save(note) {
                error = message
                saving = false
            } else {
                dismiss()
            }
        }
        .alert("Couldn’t Save Passage", isPresented: Binding(get: { error != nil },
                                                           set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }
}

/// A separate one-page rendering avoids changing the reader's selection or
/// projecting OCR coordinates onto the PDF. Verify the leased file on both sides.
private struct OriginalPage: View {
    let folder: PDFFolder
    let lease: PDFFileLease
    let digest: String
    let number: Int
    @State private var image: CGImage?
    @State private var failed = false
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    private func bounded(_ scale: CGFloat) -> CGFloat { min(5, max(1, scale)) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Original").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { zoom = bounded(zoom / 1.5) }
                    .disabled(zoom <= 1)
                Button("Zoom In", systemImage: "plus.magnifyingglass") { zoom = bounded(zoom * 1.5) }
                    .disabled(zoom >= 5)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .padding(.horizontal).padding(.vertical, 8)
            if let image {
                GeometryReader { proxy in
                    let fit = min(proxy.size.width / CGFloat(image.width), proxy.size.height / CGFloat(image.height))
                    let scale = fit * bounded(zoom * pinch)
                    ScrollView([.horizontal, .vertical]) {
                        Image(decorative: image, scale: 1).resizable()
                            .frame(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                            .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                            .accessibilityElement()
                            .accessibilityLabel("Original page \(number)")
                            .accessibilityIdentifier("find.pageText.preview")
                    }
                    .simultaneousGesture(MagnifyGesture()
                        .updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { zoom = bounded(zoom * $0.magnification) })
                }
                .padding([.horizontal, .bottom], 10)
            } else if failed {
                Text("The original page couldn’t be verified. Reopen the PDF to check it.")
                    .foregroundStyle(.secondary).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(.quaternary.opacity(0.5))
        .task {
            do {
                guard try await folder.contentMatches(lease, sha256: digest) else { throw PageTextError.superseded }
                let rendered = try await PDFThumbnailRenderer().image(url: lease.url, page: number,
                    maximumPixelDimension: PDFThumbnailSize.largestDimension)
                guard await folder.isUnchanged(lease) else { throw PageTextError.superseded }
                try Task.checkCancellation()
                image = rendered
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

// Use native read-only text views for arbitrary selection and scrolling directly
// to this occurrence, even when it lies far below the fold on a long page.
#if os(iOS)
private struct SelectablePageText: UIViewRepresentable {
    let page: MatchedPageText
    @Binding var selection: NSRange
    let copy: (NSRange) -> Void

    final class PageView: UITextView, UITextViewDelegate {
        var selectionChanged: ((NSRange) -> Void)?
        var copyRange: ((NSRange) -> Void)?
        var match = NSRange()
        private var viewport = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard viewport != bounds.size, bounds.width > 0, bounds.height > 0 else { return }
            viewport = bounds.size
            scrollRangeToVisible(selectedRange.length > 0 ? selectedRange : match)
        }

        func textViewDidChangeSelection(_ textView: UITextView) { selectionChanged?(selectedRange) }
        override func copy(_ sender: Any?) {
            if selectedRange.length > 0 { copyRange?(selectedRange) }
        }
    }

    func makeUIView(context: Context) -> PageView {
        let view = PageView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        let body = NSMutableAttributedString(string: page.text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label
        ])
        body.addAttributes([.backgroundColor: UIColor.systemYellow, .foregroundColor: UIColor.black],
                           range: page.passage.cursor.range)
        view.attributedText = body
        view.match = page.passage.cursor.range
        view.accessibilityIdentifier = "find.pageText.body"
        view.accessibilityLabel = "Extracted text, page \(page.passage.cursor.page)"
        view.delegate = view
        return view
    }

    func updateUIView(_ view: PageView, context: Context) {
        view.selectionChanged = { selection = $0 }
        view.copyRange = copy
    }
}
#else
private struct SelectablePageText: NSViewRepresentable {
    let page: MatchedPageText
    @Binding var selection: NSRange
    let copy: (NSRange) -> Void

    final class PageView: NSTextView, NSTextViewDelegate {
        var selectionChanged: ((NSRange) -> Void)?
        var copyRange: ((NSRange) -> Void)?
        var match = NSRange()
        private var viewport = CGSize.zero

        override func layout() {
            super.layout()
            guard let size = enclosingScrollView?.contentSize, viewport != size,
                  size.width > 0, size.height > 0 else { return }
            viewport = size
            scrollRangeToVisible(selectedRange().length > 0 ? selectedRange() : match)
        }

        func textViewDidChangeSelection(_ notification: Notification) { selectionChanged?(selectedRange()) }
        override func copy(_ sender: Any?) {
            if selectedRange().length > 0 { copyRange?(selectedRange()) }
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let view = PageView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.lineFragmentPadding = 0
        let body = NSMutableAttributedString(string: page.text, attributes: [
            .font: NSFont.preferredFont(forTextStyle: .body), .foregroundColor: NSColor.labelColor
        ])
        body.addAttributes([.backgroundColor: NSColor.systemYellow, .foregroundColor: NSColor.black],
                           range: page.passage.cursor.range)
        view.textStorage?.setAttributedString(body)
        view.match = page.passage.cursor.range
        view.setAccessibilityIdentifier("find.pageText.body")
        view.setAccessibilityLabel("Extracted text, page \(page.passage.cursor.page)")
        view.delegate = view
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? PageView else { return }
        view.selectionChanged = { selection = $0 }
        view.copyRange = copy
    }
}
#endif
