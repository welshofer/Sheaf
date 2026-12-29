# How Sheaf works

Sheaf reads PDFs in one user-selected folder per device. A file, its catalog record, and its search index have separate lifetimes. A PDF can open before indexing finishes. Its notes and saved passages can outlive access to the file.

## From folder to reader

1. [SheafApp](../App/SheafApp.swift) opens a [SheafSession](../App/Services/SheafSession.swift). The session owns the store, indexer, and background work budget. Startup opens the local catalog in Application Support and leaves unrelated folders and credentials alone.
2. [PDFFolder](../App/Services/PDFFolder.swift) is an actor that resolves the folder bookmark and coordinates file access. Folder and file leases keep access alive during reads. A scan skips hidden items and symbolic links. The watcher requests a debounced scan when files change. It never writes to the folder.
3. [PDFLibraryPlan](../Sources/SheafCore/PDFLibrary.swift) matches observations by path, then by content hash when a previous path is gone. Cached hashes are reusable only while file identity, size, and change timestamps still match. An incomplete scan cannot establish that a file is missing or moved. An unavailable file keeps its record.
4. [PDFLibraryStore](../App/Services/PDFLibraryStore.swift) is the only writer of `PDFRecord` and `PDFCollectionRecord`. SwiftData stays on the main actor with CloudKit disabled. Services receive immutable snapshots or file URLs. A title follows the filename until the reader supplies a custom title.
5. [PDFLibraryIndexer](../App/Services/PDFLibraryIndexer.swift) extracts text and runs Vision recognition on the device. It checkpoints progress by page and defers work when the reader needs resources. If a file changes under it, the indexer sets it aside for the next scan. Suggested terms never overwrite personal tags.
6. [SheafLibraryView](../App/Views/SheafLibraryView.swift) shows the tree or search results alongside the reader. Expansion and selection are independent. [SheafDocumentView](../App/Views/SheafDocumentView.swift) opens the original via a file lease. Search keeps the matching field and source page so readers can check the evidence.

## File and record rules

| Action | Effect |
| --- | --- |
| Scan a folder | Reconcile observations with the catalog. Leave files unchanged. |
| Edit a title, tag, note, or collection | Update local metadata only. |
| Hide in Sheaf | Hide the record. The file stays in the folder. |
| Rename File… | Rename the named file in the same folder. Refuse a conflicting destination. |
| Move to Trash… on Mac | Ask for confirmation. Keep the record hidden and marked missing. Undo restores the file only if its old location is free. |
| Add, share, drop, or scan a new document | Publish a PDF under an unused name. Never replace an existing file. |
| Remove PDFs No Longer in the Folder… | After confirmation in Settings, forget the missing records. Leave files unchanged. |
| Start Over… | After confirmation in Settings, clear records and collections and rescan. Leave files unchanged. |

An explicit rename or move invalidates a competing folder scan. The store runs a fresh scan so stale observations cannot undo a file action. A PDF that changes contents and name between scans may appear as a new document.

## Sharing and local state

The [share extension](../ShareExtension/ShareViewController.swift) accepts PDFs and images. It stages and validates attachments in an App Group shared with the iOS app. When active, the app drains the durable inbox into the chosen folder. It commits the PDF and local metadata before acknowledging the batch. Failed or interrupted work stays available for retry. Indexing runs separately.

Find can show recognized text beside the original page. The passage finder checks the digest and match range. Saving a passage records its quote, title, page, digest, date, and optional note. The library can reopen the page after checking the source version. Hidden PDFs stay out of the saved list. Saved passages stay outside the search index, Spotlight, and metadata export.

Continue Reading stores up to six reading positions in device preferences. Covers are generated locally and kept in Caches. Spotlight and Shortcuts use the local library. There is no app-managed sync. File providers determine which files are downloaded.
