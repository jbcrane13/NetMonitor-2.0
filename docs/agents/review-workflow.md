# Review and merge workflow

Use this to review and merge a pull request in NetMonitor-2.0. GitHub Actions is green on `main`, so a red check is news. It proves:

- There is no new SwiftLint violation against the baseline (`.swiftlint_baseline.json`), and SwiftFormat and the accessibility audit pass.
- The unit suites of every area the change can affect pass on macOS 26 with Xcode 26.6, with no hidden crash and with coverage above the minimums. A push to `main` runs all three areas.
- The UI-test target of each app it tests compiles. CI runs no UI test, and nothing on macOS 27.

The **gates** below cover the rest.

Roles:

- **Worker:** builds the change in its own worktree and opens the PR.
- **Lead:** the orchestrating session. Reviews, decides and merges.
- **Reviewers:** independent read-only agents the lead starts.

A worker's own inline review is welcome, but it never counts as the review.

## 1. Pin the review point

Record the PR's base and head commit hashes. Every reviewer diffs exactly `base...head`.

When the head moves after a review (fix commits, PR-agent pushes, a rebase), anything not re-checked is stale: re-check the new commits before merging.

CI picks the test areas from the PR's base when a run starts, and changing a PR's base branch starts no run. After changing the base, close and reopen the PR (or push) so Coverage Gates picks the areas again, and pin the new base.

**Draft PR at hand-over (trial, approved by Blake on 2026-12-30, #1097).** This covers PRs into `main`. When a head is handed over for review, the lead has the worker open its PR as a draft, so CI runs while the reviews run.

- Until the draft is open, the worker pushes its branch after every commit. With no PR, that starts no CI.
- Once the PR is open, the worker pushes its branch only when the lead says so, which is when a new head goes back for review. That cancels the older CI run and starts a new one. Commits in between go to `backup/<issue>-<sha>`.
- A CI failure on the draft that the PR may have caused goes on the same fix list as the review findings. The lead handles any other by step 5.
- If a release candidate, or a PR that has passed its reviews, is waiting for a macOS runner, the lead holds the push, or the opening of the draft, until those jobs have started. The reviews don't wait for this.
- The lead marks the PR ready for review when every review layer has passed on its head and nothing holds the PR. That starts no CI run, but it does start the GitHub Codex review: the Codex connector's own review on GitHub, separate from `/codex:review` and not one of the layers. Its summary comment on the PR names the commit and shows Running, then Completed.
- If the GitHub Codex review hasn't finished after 5 minutes, the lead comments `@codex review` once. If it hasn't finished on this head 20 minutes after the PR was marked ready, the lead records that on the PR, goes on without it, and reads the result if it comes later.
- If a ready PR needs a new head for any reason (a finding, a CI failure, a rebase), the lead converts it back to a draft before the push. The new head is a new fix round (step 3). A push alone starts no GitHub Codex review; marking the PR ready again does.
- The issue moves to `status:review` when the PR is marked ready, not when the draft opens, and back to `status:in-progress` if the PR goes back to a draft.
- A PR on hold is a draft, with a comment that says what ends the hold.
- A PR that exists only for CI, or as a must-fail proof, starts its title with `DO NOT MERGE:` and is never marked ready.
- A draft is never merged.

Done when: both hashes are written down and, for a PR into `main`, the draft is open or its opening is held for a runner.

## 2. Two-axis review

Use `pocock-github-workflow:pocock-code-review`. Start **two independent reviewers** in parallel, each in a fresh context and strictly **read-only**: `git diff` and `git show` only. Reviewers never run `git checkout`, `switch`, `reset` or `stash`. One reviewer once detached a worker's branch that way.

**Standards reviewer**

- Checks the diff against `AGENTS.md`, `~/.claude/apple.md` and the code-smell baseline.
- Name the risk areas for this PR in its brief. Examples: Swift 6 isolation, test isolation from the user's real data, UI-test code in production paths, raw IPs, MACs or hostnames in logs.

**Spec reviewer**

- Checks the diff against the issue and its comments, the worker's brief, Blake's recorded decisions, and the worker's report of deviations.
- Asks for each requirement: done, partial, or wrong, with a concrete failing case.
- For any model-written text, checks whether the model can still state a wrong pairing or contradict the app's verdict.

The lead reads both reports, makes each call, and sends one consolidated fix list to the worker.

**Codex review:**
- **`/codex:review`** is the per-PR Codex layer. The lead runs it on the head pinned in step 1, and again on each new head after fixes, except that a small late change (step 3) is reviewed only from the reviewed head: `~/.claude/scripts/codex-review.sh review <worktree> --base origin/main`. A worker can't run the slash command itself. It takes no brief and reviews the diff as is; its findings are handled like any other review thread.
- **`/codex:adversarial-review`** is run on demand when a PR carries risk: concurrency, data integrity or migration, privacy or security, the companion protocol, or model output that the user sees as fact. The lead runs `~/.claude/scripts/codex-review.sh adversarial-review <worktree> --base origin/main "<brief>"`.
  - It accepts a text brief and needs one. Give it the PR's intent, Blake's recorded decisions, the accepted deviations and the risk areas to attack, the same context the spec reviewer gets.
- **The `codex-review` gate is not a per-PR review.** It is a Claude Code Stop hook that reviews each turn's edits when the turn stops, and it must be active in every worktree. `scripts/setup-worktree.sh` enables it through `~/.claude/scripts/enable-review-gate.sh` and prints the hook's `state.json` path. A new worktree isn't ready for work until that line appears.

None of these replaces the two-axis review; they add to it.

Done when: both reports are in, and every finding is fixed, filed as an issue, or explicitly accepted with a reason.

## 3. Verify the fix round

When the fixes land, give a verification reviewer the item-by-item fix list against `previous-head..new-head`. Small rounds can be checked by the lead directly.

**Small late change (trial, approved by Blake on 2026-12-28, #1005).** For this repo, this narrows the general "a new push means re-running the layers" rule. It applies when the new head differs from the reviewed head in a way that meets all of these:

- the reviewed head is an ancestor of the new head (`git merge-base --is-ancestor <reviewed-head> <new-head>`); a rebase or any other rewritten history gets the full round;
- every change answers an item on the recorded fix list; a rewrite, or a behaviour change outside that list, gets the full round;
- it changes only files the review already covered;
- it changes at most one area, by `scripts/ci/affected-areas.sh <reviewed-head> <new-head>`;
- it doesn't touch saved data (SwiftData models or schema), pairing (`CompanionAuth/`), the companion protocol, or anything sent off the device;
- it wouldn't call for `/codex:adversarial-review`: concurrency, data integrity, privacy or security, or model output shown as fact.

The lead then does this instead of the full round:

1. Rerun locally that area's unit suite (with no area there is none to rerun), any user-flow test the change touches or whose screen it changes, and strict lint on the changed files.
2. Run `/codex:review` on `reviewed-head..new-head`: `~/.claude/scripts/codex-review.sh review <worktree> --base <reviewed-head>`.
3. Check the fix list.

CI still has to pass on the new head (step 4). Any other change gets the full round.

Done when: every item is confirmed or sent back.

## 4. Gates on the PR's final code

**Trial, approved by Blake on 2026-12-28 (#1005):** CI is the full-suite gate, and the lead no longer repeats every suite locally. For this repo, this narrows the general "a new push means re-running the layers" rule for the test gate only: CI reruns the suites on each new head. The review layers still rerun on each new head, except under the small late change (step 3).

List the areas the PR's whole diff needs, with the hashes pinned in step 1. CI uses the same script:

```bash
scripts/ci/affected-areas.sh <base> <head>
```

**In CI:** the `Tests (ios)`, `Tests (macos)` and `Tests (packages)` jobs of Coverage Gates pass on the PR head, for each area the script marks `true`. If a job couldn't run for an outside reason, run the gate locally, with the pinned head checked out and no local edits. It runs the tests, checks the coverage minimums and builds the UI-test target, which a plain test run doesn't:

```bash
git status --short && git rev-parse HEAD   # no edits, and the pinned head
out="$(mktemp -d)"                         # fresh, and outside the source tree
env -u SKIP_XCODE_TESTS -u SKIP_PACKAGE_TESTS \
  -u IOS_APP_FLOOR -u MACOS_APP_FLOOR -u NETMONITORCORE_FLOOR -u NETWORKSCANKIT_FLOOR \
  BUILD_DIR="$out/coverage" DERIVED_DATA_PATH="$out/DerivedData" \
  scripts/coverage/collect-and-gate.sh <area>
```

The lead records the tested commit hash with the result.

**Locally,** the lead runs:

- The unit suite of each affected area, once, on macOS 27 (CI runs macOS 26). For `packages`, that is `swift test --no-parallel` in both packages. Check each log with `scripts/ci/check-test-log.sh <log>`.
- The PR's user-flow tests:
  - iOS: XCUITest with screenshots.
  - macOS: the AX flows in `scripts/ax/`, started with `scripts/ax/run.sh`. A flow whose picture macOS refused is not evidence; the driver ends it with `NOIMAGE`.
  - Look at every screenshot.
- `swiftlint lint --strict` and `swiftformat --lint` clean on **every changed file**, including errors that were already there.

Pick the test host by the Test Execution Policy in `AGENTS.md`: everything that opens windows, the macOS unit suite included, runs on mini-pro-2 under its shared lock. When one of those runs falls back to mini-pro-1, the result says why. On mini-pro-1, run under `lockf -t 7200 /tmp/nm-mini1-test.lock timeout 1200 …`, except an AX flow: `run.sh` takes that lock itself when `NM_HOST_LOCK` names it (see its header). Use private DerivedData outside the source tree, and a throwaway simulator.

Timing failures under a load average above about 100 are not evidence (#524). Rerun when the load is below 40.

A worker's focused rerun after a rebase is not enough: every affected area's full suite must pass on the final code.

Done when: every gate passes on the PR head being merged, in CI (or by the recorded fallback) and locally.

## 5. CI and threads

- **CI:** each failing check fails the same way on `main`, and none of its findings is in a file the PR changes. This doesn't apply to the Tests jobs of Coverage Gates: one that ran and failed blocks the merge, and one that couldn't run for an outside reason is satisfied by the recorded local fallback result on that head (step 4). An infrastructure failure, such as a runner that couldn't reach GitHub, is rerun.
- **Threads:** every review thread is answered and resolved.

Only one writer pushes to a PR branch at a time. Pause the PR comment agent (`launchctl bootout gui/$(id -u)/com.blake.netmonitor-pr-agent`) while a worker owns the branch, and re-enable it afterwards. Workers fetch and rebase on their own remote branch before pushing, and force-push only with `--force-with-lease=<branch>:<sha>` after a rebase.

Done when: no thread is unresolved and no CI failure is new.

## 6. Merge

1. For a PR into `main` (trial, step 1): it is marked ready for review, the GitHub Codex review has finished on this head or the PR records that its time limit (step 1) passed, and its threads are resolved.
2. When `main` has moved since the PR's base, merge it onto current `main` locally and build both app test targets first. If the PRs merged since the base touched the same modules or shared files as this PR, also run the affected test suites on the combined code. Two PRs merged one after the other broke `main` twice in November 2026: once on a protocol requirement, once on a dropped `UITestBootstrap` block.
3. Squash-merge, then confirm each issue the PR closes (`Closes #n`) is closed. An issue the PR only partly delivers (`Part of #n`) stays open.
4. Retire the worker's pane and worktree, and delete the branch. Keep the `pr-evidence/*` branches: the PR bodies link to their screenshots.

Done when: `main` has the merge commit and the issue state is correct.

## Decisions

- **Ask Blake:** new scope, privacy, and anything hard to reverse.
- **Decide yourself:** a small, reversible fork inside a decision he already made. Pick the option closest to his intent, record it on the issue and in the PR, and tell him how to override it.
