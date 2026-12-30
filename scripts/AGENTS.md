<!-- Parent: ../AGENTS.md -->
<!-- Generated: 2026-02-24 -->

# scripts

## Purpose
Build and utility scripts for the project. Contains code coverage collection and gating infrastructure used by CI.

## Subdirectories
| Directory | Purpose |
|-----------|---------|
| `coverage/` | Test coverage collection and threshold enforcement scripts |
| `accessibility/` | `audit-identifiers.py` static accessibility-identifier audit and guard (`--check`), with `allowlist.txt` exceptions |
| `mac-ui/` | Mac tests on mini-pro-2: `prepare.sh` copies a pushed commit there as the isolated test build's source, `run.sh` builds it and runs UI tests or the unit suite. Window guard for Mac UI tests: `with-unlocked-console.sh` runs one test command while no window is in the way, `test-window-guard.sh` checks the guard with real windows |
| `hooks/` | Git hook installer (`install-hooks.sh`) — points `core.hooksPath` at `.githooks/` |
| `ci/` | CI helpers: `affected-areas.sh <base> <head>` prints the test areas a diff needs, `check-test-log.sh <log>` fails on a failed run or a hidden crash (tests for both and the coverage gate: `test_ci_scripts.py`), `install-swiftformat.sh` installs the pinned SwiftFormat release binary and checks its SHA-256 |

## For AI Agents

### Working In This Directory
- Scripts are invoked by GitHub Actions workflows — changes here affect CI directly.
- All scripts use `set -euo pipefail`. Maintain this convention in any new scripts.
- New scripts must be executable (`chmod +x`) before committing.
- Place new scripts in a purpose-named subdirectory rather than at the `scripts/` root.

<!-- MANUAL: -->
