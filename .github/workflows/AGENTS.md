<!-- Parent: ../../AGENTS.md -->
<!-- Generated: 2026-02-24 -->

# .github/workflows

## Purpose
GitHub Actions CI/CD workflows. Runs on every pull request and on pushes to `main`.

## Key Files
| File | Description |
|------|-------------|
| `coverage-gates.yml` | Picks the affected areas with `scripts/ci/affected-areas.sh` (a push to `main` runs all three), then runs `scripts/coverage/collect-and-gate.sh <area>` in one job per area: iOS, macOS, packages. Uploads coverage artifacts, enforces per-target line coverage thresholds and fails on a hidden crash |

## For AI Agents

### Working In This Directory
- The test jobs use `macos-26` with Xcode 26.6 and have a 60-minute timeout. A PR that affects no area runs none of them.
- In `lint.yml`, `code-quality.yml` and `coverage-gates.yml`, a new push to a PR cancels its older run. Runs on `main` are never cancelled.
- Coverage thresholds are not defined here — they live as environment variable defaults in `scripts/coverage/collect-and-gate.sh` (`IOS_APP_FLOOR`, `MACOS_APP_FLOOR`, `NETMONITORCORE_FLOOR`, `NETWORKSCANKIT_FLOOR`). To change a threshold, edit the script, not this file.
- Artifacts uploaded by each test job (including failures), as `coverage-gate-artifacts-<area>`: `build/coverage/coverage-summary.json`, `build/coverage/coverage-summary.md`, and per-target JSON files.
- Do not add new jobs without confirming the macOS runner cost and timeout impact.
- Workflow triggers (`on: pull_request` + `push: branches: [main]`) are intentional — do not narrow them without a documented reason.

<!-- MANUAL: -->
