#!/usr/bin/env bash
set -euo pipefail
bash -n "$0"
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
  echo "Run on a Mac with Xcode 26+ selected." >&2
  exit 1
fi
if [[ $# -ne 0 ]]; then
  echo "Usage: bash Scripts/verify_pdf_on_mac.sh" >&2
  exit 2
fi

swift build
sheaf_build_path="$(swift build --show-bin-path)"
mkdir -p DerivedData/PDFIntegration
if [[ -d "$sheaf_build_path/Modules" ]]; then
  sheaf_core_args=(-I "$sheaf_build_path/Modules" "$sheaf_build_path"/SheafCore.build/*.swift.o)
else
  sheaf_core_args=(-I "$sheaf_build_path" "$sheaf_build_path/SheafCore.o")
fi

# Active Sheaf behavior only: the local catalog, authorized folder, local
# indexing/search pipeline, reader contents and contact sheet, scan writer,
# share staging, and the editor's unsaved drafts. Fixtures use temporary
# synthetic documents.
# Shared sources still reference legacy types until the final pivot cleanup.
# Compile the check program in one frontend job to avoid parsing all of its
# other sources once per file. Keep it unoptimized, with debug assertions.
xcrun swiftc -whole-module-optimization -Onone -swift-version 6 -strict-concurrency=complete -parse-as-library -module-name Sheaf \
  "${sheaf_core_args[@]}" App/Models/*.swift App/Services/*.swift Shared/*.swift App/Views/PDFContactSheetCollection.swift \
  Tests/Integration/PDFLibraryStoreChecks.swift Tests/Integration/PDFFolderChecks.swift Tests/Integration/PDFIndexerChecks.swift \
  Tests/Integration/PDFOutlineChecks.swift Tests/Integration/ContactSheetCollectionChecks.swift \
  Tests/Integration/ScanPDFWriterChecks.swift Tests/Integration/ShareIntakeChecks.swift \
  Tests/Integration/EditorDraftChecks.swift \
  -o DerivedData/PDFIntegration/verify-pdf-library
DerivedData/PDFIntegration/verify-pdf-library
