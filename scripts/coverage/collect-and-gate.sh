#!/usr/bin/env bash
# Runs the unit suites with coverage and checks each target's minimum.
#
#   collect-and-gate.sh [ios|macos|packages]...   # no area: all three
#
# DERIVED_DATA_PATH=<dir> gives the app builds a private DerivedData. Unset, xcodebuild picks.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/build/coverage}"

IOS_SCHEME="${IOS_SCHEME:-NetMonitor-iOS}"
MACOS_SCHEME="${MACOS_SCHEME:-NetMonitor-macOS}"
IOS_DESTINATION="${IOS_DESTINATION:-platform=iOS Simulator,OS=latest,name=iPhone 17}"
MACOS_DESTINATION="${MACOS_DESTINATION:-platform=macOS}"

# App minimums lowered to the unit-test baseline per Blake (#535, #665); raise back to 30/20 in #713.
IOS_APP_FLOOR="${IOS_APP_FLOOR:-26}"
MACOS_APP_FLOOR="${MACOS_APP_FLOOR:-17}"
NETMONITORCORE_FLOOR="${NETMONITORCORE_FLOOR:-40}"
NETWORKSCANKIT_FLOOR="${NETWORKSCANKIT_FLOOR:-38}"

SKIP_XCODE_TESTS="${SKIP_XCODE_TESTS:-0}"
SKIP_PACKAGE_TESTS="${SKIP_PACKAGE_TESTS:-0}"

IOS_RESULT="$BUILD_DIR/${IOS_SCHEME}.xcresult"
MACOS_RESULT="$BUILD_DIR/${MACOS_SCHEME}.xcresult"

IOS_COVERAGE_JSON="$BUILD_DIR/${IOS_SCHEME}-coverage.json"
MACOS_COVERAGE_JSON="$BUILD_DIR/${MACOS_SCHEME}-coverage.json"
NETMONITORCORE_COVERAGE_JSON="$BUILD_DIR/NetMonitorCore-coverage.json"
NETWORKSCANKIT_COVERAGE_JSON="$BUILD_DIR/NetworkScanKit-coverage.json"

SUMMARY_JSON="$BUILD_DIR/coverage-summary.json"
SUMMARY_MD="$BUILD_DIR/coverage-summary.md"

DERIVED_DATA_ARGS=()
if [[ -n "${DERIVED_DATA_PATH:-}" ]]; then
  DERIVED_DATA_ARGS=(-derivedDataPath "$DERIVED_DATA_PATH")
fi

RUN_IOS=0
RUN_MACOS=0
RUN_PACKAGES=0
if [[ $# -eq 0 ]]; then
  set -- ios macos packages
fi
for area in "$@"; do
  case "$area" in
    ios) RUN_IOS=1 ;;
    macos) RUN_MACOS=1 ;;
    packages) RUN_PACKAGES=1 ;;
    *)
      echo "Unknown area: $area (expected ios, macos or packages)" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$BUILD_DIR"

check_log() {
  "$ROOT_DIR/scripts/ci/check-test-log.sh" "$1"
}

# Unit-test targets only: the floors measure unit-test coverage. UI suites run on the
# automation node and can't finish in the job's time on a hosted runner (#535).
run_ios_tests() {
  local log="$BUILD_DIR/${IOS_SCHEME}-xcodebuild.log"
  rm -rf "$IOS_RESULT"

  xcodebuild test \
    -scheme "$IOS_SCHEME" \
    -destination "$IOS_DESTINATION" \
    -only-testing:NetMonitor-iOSTests \
    -parallel-testing-enabled NO \
    -enableCodeCoverage YES \
    ${DERIVED_DATA_ARGS[@]+"${DERIVED_DATA_ARGS[@]}"} \
    -resultBundlePath "$IOS_RESULT" 2>&1 | tee "$log"

  check_log "$log"
  xcrun xccov view --report --json "$IOS_RESULT" > "$IOS_COVERAGE_JSON"
}

run_macos_tests() {
  local log="$BUILD_DIR/${MACOS_SCHEME}-xcodebuild.log"
  rm -rf "$MACOS_RESULT"

  xcodebuild test \
    -scheme "$MACOS_SCHEME" \
    -destination "$MACOS_DESTINATION" \
    -only-testing:NetMonitor-macOSTests \
    -parallel-testing-enabled NO \
    CODE_SIGN_IDENTITY='' CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    -enableCodeCoverage YES \
    ${DERIVED_DATA_ARGS[@]+"${DERIVED_DATA_ARGS[@]}"} \
    -resultBundlePath "$MACOS_RESULT" 2>&1 | tee "$log"

  check_log "$log"
  xcrun xccov view --report --json "$MACOS_RESULT" > "$MACOS_COVERAGE_JSON"
}

run_package_coverage_tests() {
  # --no-parallel prevents concurrent test suite execution which triggers
  # EXC_BREAKPOINT crashes in Foundation's Swift URLSession on macOS 26 beta
  # when SpeedTestService creates real ephemeral sessions concurrently with
  # mock sessions from other suites. Remove if the bug is fixed in a later OS.
  #
  # NOTE: swift test --enable-code-coverage may crash with signal 5 (SIGTRAP)
  # when using Swift Testing framework on Swift 6. If this happens, generate a
  # placeholder coverage file so the gate doesn't fail entirely.
  (
    cd "$ROOT_DIR/Packages/NetMonitorCore"
    if swift test --enable-code-coverage --no-parallel 2>&1 | tee "$BUILD_DIR/NetMonitorCore-swift-test.log"; then
      cp "$(swift test --show-codecov-path)" "$NETMONITORCORE_COVERAGE_JSON"
    else
      echo "warning: NetMonitorCore swift test crashed (signal 5 known issue with Swift Testing)"
      echo '{"data":[{"totals":{"lines":{"percent":0}}}]}' > "$NETMONITORCORE_COVERAGE_JSON"
    fi
  )

  (
    cd "$ROOT_DIR/Packages/NetworkScanKit"
    if swift test --enable-code-coverage --no-parallel 2>&1 | tee "$BUILD_DIR/NetworkScanKit-swift-test.log"; then
      cp "$(swift test --show-codecov-path)" "$NETWORKSCANKIT_COVERAGE_JSON"
    else
      echo "warning: NetworkScanKit swift test crashed (signal 5 known issue with Swift Testing)"
      echo '{"data":[{"totals":{"lines":{"percent":0}}}]}' > "$NETWORKSCANKIT_COVERAGE_JSON"
    fi
  )

  check_log "$BUILD_DIR/NetMonitorCore-swift-test.log"
  check_log "$BUILD_DIR/NetworkScanKit-swift-test.log"
}

extract_xccov_target_percent() {
  local report_json="$1"
  local target_name="$2"
  python3 - "$report_json" "$target_name" <<'PY'
import json
import sys

report_path = sys.argv[1]
target_name = sys.argv[2]

with open(report_path, "r", encoding="utf-8") as handle:
    payload = json.load(handle)

targets = payload.get("targets", [])
target = None
for candidate in targets:
    if candidate.get("name") == target_name:
        target = candidate
        break

if target is None:
    raise SystemExit(f"Target '{target_name}' not found in {report_path}")

covered = float(target.get("coveredLines", 0))
executable = float(target.get("executableLines", 0))
percent = (covered / executable * 100.0) if executable else 0.0
print(f"{percent:.2f}")
PY
}

extract_llvm_line_percent() {
  local report_json="$1"
  python3 - "$report_json" <<'PY'
import json
import sys

report_path = sys.argv[1]
with open(report_path, "r", encoding="utf-8") as handle:
    payload = json.load(handle)

try:
    percent = float(payload["data"][0]["totals"]["lines"]["percent"])
except (KeyError, IndexError, TypeError):
    raise SystemExit(f"Unable to locate line coverage in {report_path}")

print(f"{percent:.2f}")
PY
}

is_at_least_floor() {
  local actual="$1"
  local floor="$2"
  python3 - "$actual" "$floor" <<'PY'
import sys
actual = float(sys.argv[1])
floor = float(sys.argv[2])
sys.exit(0 if actual >= floor else 1)
PY
}

check_floor() {
  local label="$1"
  local actual="$2"
  local floor="$3"

  if is_at_least_floor "$actual" "$floor"; then
    echo "PASS ${label}: ${actual}% >= ${floor}%"
    return 0
  fi

  echo "FAIL ${label}: ${actual}% < ${floor}%"
  return 1
}

failures=0
summary_rows=()

# Records one target's row and checks its floor.
gate_target() {
  local name="$1"
  local percent="$2"
  local floor="$3"
  local status="PASS"

  if ! check_floor "$name" "$percent" "$floor"; then
    status="FAIL"
    failures=$((failures + 1))
  fi
  summary_rows+=("$name|$percent|$floor|$status")
}

require_file() {
  if [[ ! -f "$1" ]]; then
    echo "Missing required coverage artifact: $1"
    exit 1
  fi
}

if [[ "$SKIP_XCODE_TESTS" != "1" ]]; then
  if [[ "$RUN_IOS" == "1" ]]; then run_ios_tests; fi
  if [[ "$RUN_MACOS" == "1" ]]; then run_macos_tests; fi
fi

if [[ "$SKIP_PACKAGE_TESTS" != "1" && "$RUN_PACKAGES" == "1" ]]; then
  run_package_coverage_tests
fi

echo
echo "Coverage summary:"

if [[ "$RUN_IOS" == "1" ]]; then
  require_file "$IOS_COVERAGE_JSON"
  percent="$(extract_xccov_target_percent "$IOS_COVERAGE_JSON" "NetMonitor-iOS.app")"
  gate_target "NetMonitor-iOS.app" "$percent" "$IOS_APP_FLOOR"
fi

if [[ "$RUN_MACOS" == "1" ]]; then
  require_file "$MACOS_COVERAGE_JSON"
  percent="$(extract_xccov_target_percent "$MACOS_COVERAGE_JSON" "NetMonitor-macOS.app")"
  gate_target "NetMonitor-macOS.app" "$percent" "$MACOS_APP_FLOOR"
fi

if [[ "$RUN_PACKAGES" == "1" ]]; then
  require_file "$NETMONITORCORE_COVERAGE_JSON"
  require_file "$NETWORKSCANKIT_COVERAGE_JSON"
  percent="$(extract_llvm_line_percent "$NETMONITORCORE_COVERAGE_JSON")"
  gate_target "NetMonitorCore" "$percent" "$NETMONITORCORE_FLOOR"
  percent="$(extract_llvm_line_percent "$NETWORKSCANKIT_COVERAGE_JSON")"
  gate_target "NetworkScanKit" "$percent" "$NETWORKSCANKIT_FLOOR"
fi

python3 - "$SUMMARY_JSON" "$SUMMARY_MD" "${summary_rows[@]}" <<'PY'
import json
import sys
from datetime import datetime, timezone

json_path, md_path = sys.argv[1:3]
rows = [row.split("|") for row in sys.argv[3:]]
generated_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

payload = {
    "generatedAt": generated_at,
    "targets": [
        {"name": name, "coverage": float(percent), "floor": float(floor), "status": status}
        for name, percent, floor, status in rows
    ],
}
with open(json_path, "w", encoding="utf-8") as handle:
    json.dump(payload, handle, indent=2)
    handle.write("\n")

with open(md_path, "w", encoding="utf-8") as handle:
    handle.write(f"# Coverage Summary\n\nGenerated: {generated_at}\n\n")
    handle.write("| Target | Coverage | Floor | Status |\n| --- | ---: | ---: | --- |\n")
    for name, percent, floor, status in rows:
        handle.write(f"| {name} | {percent}% | {floor}% | {status} |\n")
PY

echo
echo "Wrote coverage artifacts:"
echo "  $SUMMARY_JSON"
echo "  $SUMMARY_MD"

if [[ "$failures" -gt 0 ]]; then
  echo
  echo "Coverage gate failed with ${failures} threshold violation(s)."
  exit 1
fi

echo
echo "Coverage gate passed."
