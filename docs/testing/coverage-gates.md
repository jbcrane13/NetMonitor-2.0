# Coverage Gates

Coverage gates are enforced by `scripts/coverage/collect-and-gate.sh`. It runs and gates the areas it is
given (`ios`, `macos`, `packages`), or all three with no argument.

## What It Collects

- App coverage (`xccov`), from the unit-test targets only (`-only-testing:NetMonitor-iOSTests`,
  `-only-testing:NetMonitor-macOSTests`, parallel testing off). UI test suites are not part of the
  gate; they run on the automation node (mini-pro-2).
  - `NetMonitor-iOS.app`
  - `NetMonitor-macOS.app`
- Package coverage (`swift test --enable-code-coverage` + LLVM JSON):
  - `NetMonitorCore`
  - `NetworkScanKit`

## Floor Thresholds

- `NetMonitor-iOS.app`: `26%` (temporary; target `30%`, tracked in #713)
- `NetMonitor-macOS.app`: `17%` (temporary; target `20%`, tracked in #713)
- `NetMonitorCore`: `40%`
- `NetworkScanKit`: `38%`

The script exits non-zero when any target it ran falls below its floor, or when a test log shows a failed
run or a hidden crash (`scripts/ci/check-test-log.sh`).

## Outputs

The script writes artifacts to `build/coverage/`:

- `coverage-summary.json`
- `coverage-summary.md`
- `NetMonitor-iOS-coverage.json`
- `NetMonitor-macOS-coverage.json`
- `NetMonitorCore-coverage.json`
- `NetworkScanKit-coverage.json`

## CI

GitHub Actions workflow: `.github/workflows/coverage-gates.yml`

- Runs on pushes to `main` and all pull requests, on `macos-26` with Xcode 26.6 (the newest hosted
  Xcode; Xcode 16.4 can't build the apps)
- Runs one job per area, in parallel. A pull request runs only the areas `scripts/ci/affected-areas.sh`
  picks for its diff; a push to `main` runs all three
- Uploads coverage artifacts even when checks fail
