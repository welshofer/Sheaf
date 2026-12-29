#!/usr/bin/env bash
set -euo pipefail
# macOS Bash can report zero for a parse error after an EXIT trap runs.
# Parse the complete script before installing that trap or running any checks.
bash -n "$0"
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
  echo "Run this script on a Mac with Xcode 26+ selected."
  exit 1
fi
if [[ $# -ne 0 ]]; then
  echo "Usage: bash Scripts/verify_on_mac.sh" >&2
  exit 2
fi
mkdir -p DerivedData
gather_verify_dir="$(mktemp -d "$PWD/DerivedData/Verification-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
# A source revision alone is insufficient when validating uncommitted work.
{
  date -u
  git rev-parse HEAD
  git status --short
  xcodebuild -version
  swift --version
} > "$gather_verify_dir/environment.txt" 2>&1
gather_step=starting
trap 'gather_result=$?; if [[ $gather_result -ne 0 ]]; then printf "FAILED: %s (exit %s)\n" "$gather_step" "$gather_result" | tee "$gather_verify_dir/result.txt"; fi; exit "$gather_result"' EXIT
verify_step() {
  gather_step="$1"; shift
  echo "Verifying ${gather_step}..."
  "$@" > "$gather_verify_dir/$gather_step.log" 2>&1
  echo "PASS: $gather_step"
}
verify_step project-membership python3 Scripts/generate_project.py --check
verify_step core swift test
verify_step native-script-syntax bash -n Scripts/verify_pdf_on_mac.sh
verify_step native-pdf-integration bash Scripts/verify_pdf_on_mac.sh
verify_step interface-summary-self-test bash Scripts/verify_sheaf_ui_on_simulator.sh --self-test
verify_step macOS xcodebuild -project Sheaf.xcodeproj -scheme 'Sheaf macOS' -destination 'generic/platform=macOS' -derivedDataPath DerivedData/macOS CODE_SIGNING_ALLOWED=NO build
verify_step iOS-Simulator xcodebuild -project Sheaf.xcodeproj -scheme 'Sheaf iOS' -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData/iOS CODE_SIGNING_ALLOWED=NO build-for-testing
verify_step macOS-interface-tests xcodebuild -project Sheaf.xcodeproj -scheme 'Sheaf macOS' -destination 'platform=macOS' -derivedDataPath DerivedData/MacUI CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= build-for-testing
gather_step=binary-identity
{
  for gather_binary in DerivedData/macOS/Build/Products/Debug/Sheaf.app/Contents/MacOS/Sheaf DerivedData/macOS/Build/Products/Debug/Sheaf.app/Contents/MacOS/Sheaf.debug.dylib DerivedData/iOS/Build/Products/Debug-iphonesimulator/Sheaf.app/Sheaf DerivedData/iOS/Build/Products/Debug-iphonesimulator/Sheaf.app/Sheaf.debug.dylib; do
    if [[ -f "$gather_binary" ]]; then xcrun dwarfdump --uuid "$gather_binary"; fi
  done
} > "$gather_verify_dir/binaries.txt"
printf 'PASS: automated gate. Physical UI/endurance and system file-provider acceptance remain separate.\nLogs: %s\n' "$gather_verify_dir" | tee "$gather_verify_dir/result.txt"
