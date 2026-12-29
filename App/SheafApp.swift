import SwiftUI
import SwiftData

/// Sheaf: a PDF reader and organizer for one folder on this device.
@main
struct SheafApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("gatherAppearance") private var appearance = GatherAppearance.system
    @State private var session: SheafSession?
    @State private var openingError: String?
    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
    @State private var preparingSmokeFixture = false
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                if let session {
                    SheafLibraryView(session: session)
                        .defaultAppStorage(session.preferences)
                        .modelContainer(session.store.container)
                        .modifier(PerformanceDiagnosticsLifecycle())
                } else if let openingError {
                    ContentUnavailableView {
                        Label("Sheaf couldn’t open its library", systemImage: "externaldrive.badge.exclamationmark")
                    } description: {
                        Text(openingError)
                        Text("Your PDFs are in your own folder and have not been changed.")
                    } actions: {
                        Button("Try again") { open() }
                    }
                } else {
                    ProgressView("Opening your library…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .tint(.teal)
            .preferredColorScheme(appearance.colorScheme)
            .task { open() }
        }
        .onChange(of: scenePhase, initial: true) { updateLifecycle() }
        #if os(macOS)
        .defaultSize(width: 1_240, height: 840)
        .commands { SheafCommands() }
        #endif

        #if os(macOS)
        Settings {
            Group {
                if let session {
                    SheafSettingsView(session: session)
                        .defaultAppStorage(session.preferences)
                } else {
                    ContentUnavailableView("Settings are available once your library opens", systemImage: "gearshape")
                }
            }
            .frame(minWidth: 480, minHeight: 360)
            .preferredColorScheme(appearance.colorScheme)
        }
        #endif
    }

    private func open() {
        guard session == nil else { return }
        #if DEBUG && (os(macOS) || targetEnvironment(simulator))
        let arguments = ProcessInfo.processInfo.arguments
        let coverGridFixture = arguments.contains("--sheaf-cover-grid-fixture")
        if coverGridFixture || arguments.contains("--sheaf-smoke-fixture") {
            guard !preparingSmokeFixture else { return }
            preparingSmokeFixture = true
            Task { @MainActor in
                do {
                    let preparedSession = try await SheafSmokeFixture.makeSession(coverGrid: coverGridFixture)
                    // Preparation can span the scene's first activation. Finish
                    // initial readiness explicitly before publishing this session;
                    // this task's captured scene phase may still be inactive.
                    await preparedSession.becameActive()
                    session = preparedSession
                    openingError = nil
                    preparingSmokeFixture = false
                    // `updateLifecycle()` is not called from here: this task's copy of the app
                    // can read the scene phase as background while the window is in front, and
                    // the session was then told it was out of sight for good, so no PDF was read.
                    // A real change of phase still arrives through `onChange` below.
                } catch {
                    openingError = error.localizedDescription
                    preparingSmokeFixture = false
                }
            }
            return
        }
        #endif
        do {
            session = try SheafSession()
            openingError = nil
            updateLifecycle()
        } catch {
            // A launch in the background can find storage still locked; activation retries.
            openingError = error.localizedDescription
        }
    }

    private func updateLifecycle() {
        // A successful open already delivers the first activation. Falling
        // through here starts a second scan and inbox drain on a cold launch.
        if scenePhase == .active, session == nil { open(); return }
        guard let session else { return }
        if scenePhase == .background {
            session.enteredBackground()
        } else if scenePhase == .active {
            Task { await session.becameActive() }
        }
    }
}
