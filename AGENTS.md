# Sheaf

Read [README.md](README.md), [CONTRIBUTING.md](CONTRIBUTING.md), and [Docs/Architecture.md](Docs/Architecture.md) before editing.

- Preserve the file and record rules in the architecture guide. Never replace a file, move it to another folder, or delete it outright. Only a requested rename or a confirmed Mac Move to Trash may change an existing file. Hide must say that the file stays in the folder.
- Keep all catalog state per device. Never mark a PDF missing from an incomplete scan or discard a record because the file is missing. Only the two confirmed reset actions in Settings can delete records.
- Keep SwiftData on the main actor. Only `PDFLibraryStore` writes `PDFRecord` and `PDFCollectionRecord`. Keep SheafCore deterministic and Sendable.
- Commit a new original before reporting capture success. Keep indexing separate. Preserve user-written fields, source pages, and match reasons. Keep private data and real documents out of source control.
- Use Swift 6 strict concurrency and SwiftUI. Preserve offline operation. Do not introduce sync, telemetry, third-party inference, or automatic uploads.
- Regenerate the project after adding or removing Swift files with `python3 Scripts/generate_project.py`. Run `bash Scripts/verify_on_mac.sh` on a Mac. It compiles the interface tests. After interface changes, run those tests for each affected platform using the commands in the README. Report which checks actually ran.
