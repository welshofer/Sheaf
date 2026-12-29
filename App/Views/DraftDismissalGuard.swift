import SwiftUI

extension View {
    func protectDraft(_ protected: Bool, attempt: @escaping () -> Void) -> some View {
        interactiveDismissDisabled(protected)
            #if os(iOS)
            .background(DraftDismissalGuard(protected: protected, attempt: attempt).frame(width: 0, height: 0))
            #else
            .onExitCommand(perform: attempt)
            #endif
    }
}

#if os(iOS)
import UIKit

/// SwiftUI can disable an interactive dismissal, but does not expose its attempted
/// dismissal callback. Forward the presentation delegate's other responsibilities.
private struct DraftDismissalGuard: UIViewControllerRepresentable {
    let protected: Bool
    let attempt: () -> Void

    func makeUIViewController(context: Context) -> Observer { Observer() }
    func updateUIViewController(_ controller: Observer, context: Context) {
        controller.protected = protected
        controller.attempt = attempt
        controller.install()
    }
    static func dismantleUIViewController(_ controller: Observer, coordinator: ()) { controller.uninstall() }

    final class Observer: UIViewController, UIAdaptivePresentationControllerDelegate {
        var protected = false
        var attempt: (() -> Void)?
        private weak var presentation: UIPresentationController?
        private weak var original: (any UIAdaptivePresentationControllerDelegate)?

        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); install() }
        override func didMove(toParent parent: UIViewController?) { super.didMove(toParent: parent); install() }

        func install() {
            // Children of a presented controller also report a presenting controller, and
            // reading their presentationController creates an unused one, so look for the
            // controller that is itself presented.
            var owner: UIViewController? = self
            while let current = owner {
                if current.presentingViewController?.presentedViewController === current,
                   let presentation = current.presentationController {
                    if presentation.delegate !== self {
                        uninstall()
                        self.presentation = presentation
                        original = presentation.delegate
                        presentation.delegate = self
                    }
                    return
                }
                owner = current.parent
            }
        }

        func uninstall() {
            if presentation?.delegate === self { presentation?.delegate = original }
            presentation = nil; original = nil
        }

        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
            !protected && (original?.presentationControllerShouldDismiss?(presentationController) ?? true)
        }
        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            if protected { attempt?() }
            else { original?.presentationControllerDidAttemptToDismiss?(presentationController) }
        }
        func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
            original?.presentationControllerWillDismiss?(presentationController)
        }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            original?.presentationControllerDidDismiss?(presentationController)
        }
    }
}
#endif

/// What an editor says about its unsaved draft: opening, recovered, or in trouble.
@MainActor @ViewBuilder
func draftNotice(_ draft: EditorDraftSession) -> some View {
    if !draft.loaded {
        if draft.isOpening { ProgressView("Opening draft…") }
        else if draft.error != nil {
            Button("Try opening draft again") { Task { await draft.load() } }
            Button("Keep previous draft and start fresh") { Task { await draft.startFresh() } }
        } else { ProgressView("Opening draft…") }
    }
    if let notice = draft.preservationNotice {
        Text(notice).font(.callout).foregroundStyle(.secondary)
    }
    if draft.restored {
        Text(draft.originalChanged
             ? "Recovered unsaved changes. This document has changed since the draft began; review before saving."
             : "Recovered your unsaved draft.")
            .font(.caption).foregroundStyle(.secondary)
    }
    if let error = draft.error { Text(error).font(.callout).foregroundStyle(.red) }
}
