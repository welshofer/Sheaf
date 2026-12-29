# Contributing to Sheaf

For a bug report, include the platform, OS version, steps to reproduce, and what happened. A short example using a synthetic PDF is especially useful. Remove document titles, personal paths, device identifiers, and signing details from screenshots and logs.

For a change, describe the user-visible behavior, the tests you ran, and what still needs a physical device. Keep contributions compatible with the [MIT License](LICENSE). Include the source and license of any new assets.

## Where to work

| Location | Responsibility |
| --- | --- |
| `App/SheafApp.swift`, `App/Services/SheafSession.swift` | App lifecycle, library session, scanning and intake |
| `App/Models`, `App/Services/PDFLibraryStore.swift` | SwiftData records, metadata and collections |
| `App/Services/PDFFolder.swift` | Folder authorization, coordinated access and file operations |
| `App/Services/PDFLibraryIndexer.swift` | Text extraction, recognition, search and automatic organization |
| `App/Views` | Reader, library, navigation, settings and editing |
| `Sources/SheafCore` | Sendable values and deterministic business logic |
| `Shared`, `ShareExtension` | iOS share inbox, validation and staging |
| `Tests`, `Scripts` | Core and native tests, interface tests, performance tools and project generation |

## Before submitting

1. Read the [architecture and data rules](Docs/Architecture.md). Keep Swift 6 strict concurrency enabled. Keep SwiftData on the main actor and send snapshots or file URLs to background services.
2. Use generated fixtures. Keep personal documents, actual library data, signing material, and local configuration out of Git.
3. After adding or removing Swift files, run `python3 Scripts/generate_project.py`. The generator also owns the project, shared schemes, Info.plists and entitlements. Edit their definitions in the generator and run `python3 Scripts/generate_project.py --check` to confirm the generated files match.
4. Add regression coverage and run the [Mac verification gate](README.md#verify-on-a-mac). Run the interface suite for each platform whose interface changed. Distinguish compilation, simulator checks, and signed device testing in the results.

The app uses Apple frameworks and a local Swift package. Keep reading, search, and organization usable without a network connection. Discuss dependencies and changes to privacy or file behavior before implementing them.
