#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin || $# -ne 0 ]]; then
  echo "Run bash Scripts/benchmark_library_on_mac.sh on a Mac with Xcode selected." >&2
  exit 1
fi

swift build -c release
products="$(swift build -c release --show-bin-path)"
if [[ -d "$products/Modules" ]]; then
  core=(-I "$products/Modules" "$products"/SheafCore.build/*.swift.o)
else
  core=(-I "$products" "$products/SheafCore.o")
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/SheafBenchmark.XXXXXX")"
trap 'rm -f "$scratch/benchmark"; rmdir "$scratch"' EXIT
xcrun swiftc -O -whole-module-optimization -swift-version 6 -strict-concurrency=complete -parse-as-library \
  "${core[@]}" App/Services/{LocalSQLiteFiles,PageTextStore,ChunkedIndexFiles,PersistentSearchIndex}.swift \
  Shared/IntakeValidation.swift Tests/Performance/LibraryBenchmark.swift -o "$scratch/benchmark"
"$scratch/benchmark"
