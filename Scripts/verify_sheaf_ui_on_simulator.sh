#!/usr/bin/env bash
# Runs the Sheaf UI tests (Tests/SheafUITests) against the shipping Sheaf iOS app,
# launched with its synthetic smoke fixture, on one dedicated simulator.
#   bash Scripts/verify_sheaf_ui_on_simulator.sh <UDID>                    every Sheaf UI test
#   bash Scripts/verify_sheaf_ui_on_simulator.sh <UDID> Class/testName     only that test
#   bash Scripts/verify_sheaf_ui_on_simulator.sh --summarize <test.log>    summarize a finished run's log
#   bash Scripts/verify_sheaf_ui_on_simulator.sh --self-test               check the summary on made-up logs; no simulator
set -euo pipefail
# A caller may have CDPATH exported. cd would then print the directory it moved to, into any path
# captured from "$(cd ... && pwd)", and could move to a directory of the same name somewhere else.
unset CDPATH
sheaf_ui_script="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

# summarize_log <test.log> [label]: prints each skipped test, then PASS (or PASS with N skipped)
# as the last line. Returns 1, with a FAILED line last, when the log shows a failed test or a
# failed run, has no total, or no test was checked (none ran, or every one that ran was skipped).
# Counts come from the FINAL total line.
summarize_log() {
  local log="$1" label="${2:-Sheaf UI smoke checks}" total skipped=0 failures ran skipped_part
  local failed failed_count failed_noun=tests
  local total_re='Executed ([0-9]+) tests?, with (([0-9]+) tests? skipped and )?([0-9]+) failures?'
  # A failed test restarts the runner, and the totals after that cover only the new launch.
  # So a failed test or a failed run is looked for in the whole log before any total is believed.
  failed="$(grep -E "^Test Case '.*' failed" "$log" \
    | sed -E "s/^Test Case '(.*)' failed.*$/\1/; s/^-\[(.*)\]$/\1/" | sort -u || true)"
  if [[ -n "$failed" ]]; then
    failed_count="$(grep -c . <<< "$failed")"
    if [[ "$failed_count" -eq 1 ]]; then failed_noun=test; fi
    echo "Failed tests:"
    sed 's/^/  /' <<< "$failed"
    echo "FAILED: $failed_count Sheaf UI $failed_noun failed. Log: $log" >&2
    return 1
  fi
  if grep -Fq '** TEST FAILED **' "$log"; then
    tail -n 30 "$log"
    echo "FAILED: the Sheaf UI run ended with ** TEST FAILED **. Log: $log" >&2
    return 1
  fi
  total="$(grep -E 'Executed [0-9]+ tests?, with ' "$log" | tail -n 1 || true)"
  if ! [[ "$total" =~ $total_re ]]; then
    tail -n 30 "$log"
    echo "FAILED: no Sheaf UI test total found. Log: $log" >&2
    return 1
  fi
  ran="${BASH_REMATCH[1]}"
  skipped_part="${BASH_REMATCH[3]}"
  failures="${BASH_REMATCH[4]}"
  if [[ -n "$skipped_part" ]]; then skipped="$skipped_part"; fi
  if [[ "$ran" -lt 1 ]]; then
    tail -n 30 "$log"
    echo "FAILED: no Sheaf UI test ran. Log: $log" >&2
    return 1
  fi
  if [[ "$failures" -ne 0 ]]; then
    tail -n 30 "$log"
    echo "FAILED: $failures Sheaf UI test failures. Log: $log" >&2
    return 1
  fi
  grep -E "^Test Case '.*' passed" "$log" || true
  if [[ "$skipped" -gt 0 ]]; then
    echo "Skipped tests:"
    grep -E ': Test skipped' "$log" \
      | sed -E 's/^.*-\[([^]]*)\] : Test skipped - /  \1: /; s/^.*-\[([^]]*)\] : Test skipped$/  \1/' \
      | sort -u || true
  fi
  # "Executed" counts skipped tests too, so a run can execute tests and still check nothing.
  if [[ $((ran - skipped)) -lt 1 ]]; then
    echo "FAILED: every Sheaf UI test in this run was skipped, so none was checked. Log: $log" >&2
    return 1
  fi
  if [[ "$skipped" -gt 0 ]]; then
    echo "PASS with $skipped skipped: $label; skipped tests only run on another device (for example iPad), so they were not checked in this run"
  else
    echo "PASS: $label"
  fi
}

# self_test_case <case> <directory to run in> <log path as given> <exit status> <last line> [<line that must be printed>]
# Runs --summarize the way a caller would and compares what came back.
sheaf_ui_self_test_cases=0
sheaf_ui_self_test_failed=0
self_test_case() {
  local name="$1" from="$2" log="$3" want_status="$4" want_last="$5" want_line="${6:-}" out status=0 last
  sheaf_ui_self_test_cases=$((sheaf_ui_self_test_cases + 1))
  if [[ -n "${SHEAF_UI_SELF_TEST_CDPATH:-}" ]]; then
    # The run self_test_with_cdpath starts: --summarize has CDPATH exported as well.
    out="$(cd "$from" && CDPATH="$SHEAF_UI_SELF_TEST_CDPATH" "$BASH" "$sheaf_ui_script" --summarize "$log" 2>&1)" || status=$?
  else
    out="$(cd "$from" && "$BASH" "$sheaf_ui_script" --summarize "$log" 2>&1)" || status=$?
  fi
  last="$(tail -n 1 <<< "$out")"
  if [[ "$status" -eq "$want_status" && "$last" == "$want_last" ]] \
    && { [[ -z "$want_line" ]] || grep -Fxq -- "$want_line" <<< "$out"; }; then
    echo "ok: $name"
    return 0
  fi
  sheaf_ui_self_test_failed=$((sheaf_ui_self_test_failed + 1))
  echo "NOT OK: $name"
  echo "  wanted exit $want_status and last line: $want_last"
  echo "  got    exit $status and last line: $last"
  if [[ -n "$want_line" ]]; then echo "  wanted this line printed: $want_line"; fi
}

# self_test_with_cdpath <CDPATH>: runs the cases counted so far once more with CDPATH exported,
# the script started by a relative path as the gate starts it, and requires every one to pass.
# If cd is left to follow CDPATH it prints the directory it moved to, the path captured from
# "$(cd ... && pwd)" gets two lines in it, and this script cannot find itself.
self_test_with_cdpath() {
  local cdpath="$1" scripts started_as name out status=0 last
  local want_last="PASS: Sheaf UI summary self-test ($sheaf_ui_self_test_cases cases)"
  scripts="$(dirname "$sheaf_ui_script")"
  started_as="$(basename "$scripts")/$(basename "$sheaf_ui_script")"
  name="CDPATH exported, started as $started_as: the $sheaf_ui_self_test_cases cases above again"
  sheaf_ui_self_test_cases=$((sheaf_ui_self_test_cases + 1))
  out="$(cd "$(dirname "$scripts")" && CDPATH="$cdpath" SHEAF_UI_SELF_TEST_CDPATH="$cdpath" \
    "$BASH" "$started_as" --self-test 2>&1)" || status=$?
  last="$(tail -n 1 <<< "$out")"
  if [[ "$status" -eq 0 && "$last" == "$want_last" ]]; then
    echo "ok: $name"
    return 0
  fi
  sheaf_ui_self_test_failed=$((sheaf_ui_self_test_failed + 1))
  echo "NOT OK: $name"
  echo "  wanted exit 0 and last line: $want_last"
  echo "  got    exit $status and last line: $last"
  echo "  all of its output:"
  sed 's/^/    /' <<< "$out"
}

# self_test: writes small made-up logs to a temporary directory and requires the right exit status
# and last line from --summarize for each, then the same again with CDPATH exported. No simulator
# and no build. Lines are shaped like xcodebuild's (a total line starts with a tab); names and
# paths are made up.
self_test() {
  local tmp="${TMPDIR:-/tmp}" dir tab=$'\t'
  local smoke="SheafUITests.SheafSmokeTests" sidebar="SheafUITests.SheafSidebarTests"
  local wrap="testTitlesWrapAtAccessibilityTextSizes" clean="with 0 failures (0 unexpected) in 1.000 (1.001) seconds"
  local reason="skipped tests only run on another device (for example iPad), so they were not checked in this run"
  # The simulator half of this script cannot run here; at least require that all of it parses.
  "$BASH" -n "$sheaf_ui_script"
  dir="$(mktemp -d "${tmp%/}/sheaf-ui-self-test.XXXXXX")"

  printf '%s\n' \
    "Test Case '-[$smoke testOpeningTheGuideShowsPageOneOfTwelve]' passed (5.869 seconds)." \
    "Test Case '-[$smoke testDetailsShowTheTitleAndNotes]' passed (8.618 seconds)." \
    "Test Suite 'All tests' passed at 2026-01-01 09:00:14.487." \
    "$tab Executed 2 tests, $clean" \
    "** TEST SUCCEEDED **" > "$dir/all-pass.log"
  self_test_case "all tests pass" / "$dir/all-pass.log" 0 "PASS: Sheaf UI smoke checks"

  # The first suite's total differs from the final one, which is the one that counts.
  printf '%s\n' \
    "Test Case '-[$smoke testOpeningTheGuideShowsPageOneOfTwelve]' passed (5.869 seconds)." \
    "$tab Executed 1 test, $clean" \
    "Test Case '-[$sidebar testBranchHeadersAreSingleLabelledControls]' passed (5.796 seconds)." \
    "/Synthetic/Tests/SheafUITests/SheafSidebarTests.swift:42: -[$sidebar $wrap] : Test skipped - Wrapping is checked on iPad." \
    "Test Case '-[$sidebar $wrap]' skipped (0.050 seconds)." \
    "$tab Executed 2 tests, with 1 test skipped and 0 failures (0 unexpected) in 5.846 (5.848) seconds" \
    "Test Suite 'All tests' passed at 2026-01-01 09:00:11.715." \
    "$tab Executed 3 tests, with 1 test skipped and 0 failures (0 unexpected) in 11.715 (11.720) seconds" \
    "** TEST SUCCEEDED **" > "$dir/pass-with-skips.log"
  self_test_case "tests pass and one is skipped" / "$dir/pass-with-skips.log" 0 \
    "PASS with 1 skipped: Sheaf UI smoke checks; $reason" \
    "  $sidebar $wrap: Wrapping is checked on iPad."

  printf '%s\n' \
    "/Synthetic/Tests/SheafUITests/SheafSidebarTests.swift:42: -[$sidebar $wrap] : Test skipped - Wrapping is checked on iPad." \
    "Test Case '-[$sidebar $wrap]' skipped (0.050 seconds)." \
    "Test Suite 'Selected tests' passed at 2026-01-01 09:00:00.050." \
    "$tab Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.050 (0.052) seconds" \
    "** TEST SUCCEEDED **" > "$dir/all-skipped.log"
  self_test_case "every test that ran was skipped" / "$dir/all-skipped.log" 1 \
    "FAILED: every Sheaf UI test in this run was skipped, so none was checked. Log: $dir/all-skipped.log" \
    "  $sidebar $wrap: Wrapping is checked on iPad."

  # Cut down to its totals: no failed test line and no closing line, so only the total says it failed.
  printf '%s\n' \
    "Test Case '-[$smoke testOpeningTheGuideShowsPageOneOfTwelve]' passed (5.869 seconds)." \
    "Test Suite 'All tests' failed at 2026-01-01 09:01:40.000." \
    "$tab Executed 3 tests, with 2 failures (2 unexpected) in 100.000 (100.004) seconds" > "$dir/total-failures.log"
  self_test_case "the final total counts failures" / "$dir/total-failures.log" 1 \
    "FAILED: 2 Sheaf UI test failures. Log: $dir/total-failures.log"

  # After a failed test the runner restarts, and the totals that follow leave the failure out.
  printf '%s\n' \
    "/Synthetic/Tests/SheafUITests/SheafSmokeTests.swift:53: error: -[$smoke testReturnInFindMovesToTheNextMatch] : failed - Timed out after 45 s" \
    "Test Case '-[$smoke testReturnInFindMovesToTheNextMatch]' failed (56.818 seconds)." \
    "Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches." \
    "Test Case '-[$smoke testFindInThePDFLandsOnTheMatchingPage]' passed (15.600 seconds)." \
    "Test Suite 'All tests' passed at 2026-01-01 09:01:12.418." \
    "$tab Executed 1 test, with 0 failures (0 unexpected) in 15.600 (15.605) seconds" \
    "Failing tests:" \
    "${tab}SheafSmokeTests.testReturnInFindMovesToTheNextMatch()" \
    "** TEST FAILED **" > "$dir/failed-test-clean-total.log"
  self_test_case "a test failed and the final total leaves it out" / "$dir/failed-test-clean-total.log" 1 \
    "FAILED: 1 Sheaf UI test failed. Log: $dir/failed-test-clean-total.log" \
    "  $smoke testReturnInFindMovesToTheNextMatch"

  printf '%s\n' \
    "Test Case '-[$smoke testOpeningTheGuideShowsPageOneOfTwelve]' passed (5.869 seconds)." \
    "Test Suite 'All tests' passed at 2026-01-01 09:00:05.869." \
    "$tab Executed 1 test, with 0 failures (0 unexpected) in 5.869 (5.870) seconds" \
    "** TEST FAILED **" > "$dir/run-failed.log"
  self_test_case "the run ended with ** TEST FAILED **" / "$dir/run-failed.log" 1 \
    "FAILED: the Sheaf UI run ended with ** TEST FAILED **. Log: $dir/run-failed.log"

  printf '%s\n' \
    "Test Suite 'Selected tests' passed at 2026-01-01 09:00:00.001." \
    "$tab Executed 0 tests, $clean" \
    "** TEST SUCCEEDED **" > "$dir/no-tests.log"
  self_test_case "no test ran" / "$dir/no-tests.log" 1 "FAILED: no Sheaf UI test ran. Log: $dir/no-tests.log"

  printf '%s\n' \
    "xcodebuild: error: Unable to find a device matching the provided destination specifier:" \
    "$tab$tab{ id:00000000-0000-0000-0000-000000000000 }" > "$dir/no-total.log"
  self_test_case "the log has no total line" / "$dir/no-total.log" 1 \
    "FAILED: no Sheaf UI test total found. Log: $dir/no-total.log"

  self_test_case "a relative path, from the log's own directory" "$dir" all-pass.log 0 "PASS: Sheaf UI smoke checks"

  # The run this starts leaves it out, or it would start itself again.
  if [[ -z "${SHEAF_UI_SELF_TEST_CDPATH:-}" ]]; then
    self_test_with_cdpath ".:$dir"
  fi

  if [[ "$sheaf_ui_self_test_failed" -ne 0 ]]; then
    echo "FAILED: $sheaf_ui_self_test_failed of $sheaf_ui_self_test_cases Sheaf UI summary self-test cases. Logs kept in: $dir" >&2
    return 1
  fi
  rm -f "${dir:?}"/*.log
  rmdir "$dir" 2>/dev/null || true
  echo "PASS: Sheaf UI summary self-test ($sheaf_ui_self_test_cases cases)"
}

# --summarize and --self-test run from the caller's directory, so a relative log path means what
# the caller sees. Only the simulator run below works from the repository root.
if [[ "${1:-}" == --summarize ]]; then
  if [[ $# -ne 2 || ! -f "$2" ]]; then
    echo 'Usage: bash Scripts/verify_sheaf_ui_on_simulator.sh --summarize <test.log>' >&2
    exit 2
  fi
  summarize_log "$2"
  exit $?
fi
if [[ "${1:-}" == --self-test ]]; then
  if [[ $# -ne 1 ]]; then
    echo 'Usage: bash Scripts/verify_sheaf_ui_on_simulator.sh --self-test' >&2
    exit 2
  fi
  self_test
  exit $?
fi

cd "$(dirname "$0")/.."
if [[ $# -lt 1 || $# -gt 2 || "$1" == booted ]]; then
  echo 'Usage: bash Scripts/verify_sheaf_ui_on_simulator.sh <explicit-simulator-UDID> [Class/testName]' >&2
  echo 'Use a dedicated simulator; the app there opens only its synthetic smoke fixture.' >&2
  exit 2
fi
udid="$1"
only="${2:-}"
selection=()
if [[ -n "$only" ]]; then
  if [[ "$only" != */* ]]; then
    echo "Name a single test as Class/testName, for example SheafSmokeTests/testOpeningTheGuideShowsPageOneOfTwelve" >&2
    exit 2
  fi
  selection=("-only-testing:Sheaf UI Tests/$only")
fi
mkdir -p DerivedData
sheaf_ui_run="$(mktemp -d "$PWD/DerivedData/SheafUI-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
python3 Scripts/generate_project.py --check
xcodebuild -project Sheaf.xcodeproj -scheme 'Sheaf iOS' \
  -destination "platform=iOS Simulator,id=$udid" -derivedDataPath DerivedData/SheafUI \
  -resultBundlePath "$sheaf_ui_run/SheafUI.xcresult" \
  ${selection[@]+"${selection[@]}"} \
  CODE_SIGNING_ALLOWED=NO test > "$sheaf_ui_run/test.log" 2>&1 || {
    tail -n 60 "$sheaf_ui_run/test.log"
    echo "FAILED: Sheaf UI tests. Logs: $sheaf_ui_run" >&2
    exit 1
  }
# XCUI returns from pinch() after both fingers lift. Check the same app build's
# UIKit layout between recognizer events as part of the full and targeted pinch runs.
case "$only" in
  "") pinch_check=all ;;
  SheafSmokeTests/testPinchingThePageGridChangesHowManyGoAcross) pinch_check=reader ;;
  SheafFileActionTests/testPinchingLibraryAndCollectionCoversOnIPad) pinch_check=covers ;;
  *) pinch_check="" ;;
esac
if [[ -n "$pinch_check" ]]; then
  products="$PWD/DerivedData/SheafUI/Build/Products/Debug-iphonesimulator"
  {
    xcrun --sdk iphonesimulator swiftc -swift-version 6 -strict-concurrency=complete -parse-as-library \
      -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target "$(uname -m)-apple-ios26.0-simulator" \
      -I "$products" "$products/Sheaf.app/Sheaf.debug.dylib" -Xlinker -rpath -Xlinker "$products/Sheaf.app" \
      Tests/Integration/ContactSheetPinchChecks.swift -o "$sheaf_ui_run/check-grid-pinch" &&
      xcrun simctl bootstatus "$udid" -b &&
      xcrun simctl spawn "$udid" "$sheaf_ui_run/check-grid-pinch" "$pinch_check"
  } 2>&1 | tee -a "$sheaf_ui_run/test.log" || {
    echo "Live grid pinch check ($pinch_check): ** TEST FAILED **. Log: $sheaf_ui_run/test.log" | tee -a "$sheaf_ui_run/test.log" >&2
    exit 1
  }
fi
# A selection that matches nothing still "succeeds"; the summary requires tests to have run.
echo "Logs: $sheaf_ui_run"
if [[ -n "$only" ]]; then
  summarize_log "$sheaf_ui_run/test.log" "Sheaf UI check $only"
else
  summarize_log "$sheaf_ui_run/test.log"
fi
