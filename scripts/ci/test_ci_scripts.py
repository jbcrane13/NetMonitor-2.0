"""Tests for the CI scripts, on real git repos and files. Run: python3 -m unittest scripts/ci/test_ci_scripts.py"""
import io
import json
import os
import re
import runpy
import shutil
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

CI = Path(__file__).resolve().parent
GATE = CI.parent / "coverage" / "collect-and-gate.sh"
NONE, ALL = set(), {"ios", "macos", "packages"}
# Denies every file write, so a here-string can't make its temporary file.
NO_WRITES = ["sandbox-exec", "-p", '(version 1)(allow default)(deny file-write*)(allow file-write* (literal "/dev/null"))']
needs_sandbox = unittest.skipUnless(shutil.which("sandbox-exec"), "needs macOS sandbox-exec")


class TempDir(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)

    def stub(self, name, body):
        """Puts a fake command first on PATH; returns the environment to run with."""
        bin_dir = self.dir / "bin"
        bin_dir.mkdir(exist_ok=True)
        (bin_dir / name).write_text("#!/bin/bash\n" + body)
        (bin_dir / name).chmod(0o755)
        return {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"}


class AffectedAreas(TempDir):
    def setUp(self):
        super().setUp()
        self.git("init", "-q", "-b", "main")
        self.base = self.commit("seed.txt")

    def git(self, *args):
        identity = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                    "-c", "core.hooksPath=/dev/null"]
        return subprocess.run(["git", *identity, *args], cwd=self.dir, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, *paths):
        for path in paths:
            file = self.dir / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(file.read_text() + "more\n" if file.exists() else f"{path}\n" * 5)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "change")
        return self.git("rev-parse", "HEAD")

    def run_script(self, *args):
        return subprocess.run([CI / "affected-areas.sh", *args], cwd=self.dir, capture_output=True, text=True)

    def areas(self, base, head="HEAD"):
        result = self.run_script(base, head)
        self.assertEqual(result.returncode, 0, result.stderr)
        values = dict(line.split("=") for line in result.stdout.splitlines())
        self.assertEqual(set(values), ALL)
        self.assertLessEqual(set(values.values()), {"true", "false"})
        return {area for area, value in values.items() if value == "true"}

    def test_each_path_rule(self):
        rules = {
            "NetMonitor-iOS/Views/A.swift": {"ios"},
            "NetMonitor-iOS/Platform/AppSettings.swift": {"ios"},
            "Tests/NetMonitor-iOSTests/A.swift": {"ios"},
            "Tests/NetMonitor-iOSUITests/A.swift": {"ios"},
            "NetMonitor-macOS/Views/A.swift": {"macos"},
            "Tests/NetMonitor-macOSTests/A.swift": {"macos"},
            "Tests/NetMonitor-macOSUITests/A.swift": {"macos"},
            "Packages/NetworkScanKit/Sources/NetworkScanKit/A.swift": ALL,
            "Packages/NetMonitorCore/Tests/NetMonitorCoreTests/Helpers/MockInsightService.swift": ALL,
            "Packages/NetMonitorCore/Package.resolved": ALL,
            "Shared/UITest/A.swift": ALL,
            "Tests/Shared/A.swift": ALL,
            "project.yml": ALL,
            "NetMonitor-2.0.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved": ALL,
            ".github/workflows/lint.yml": ALL,
            "scripts/coverage/collect-and-gate.sh": ALL,
            "scripts/ci/affected-areas.sh": ALL,
            "README.md": NONE,
            "scripts/coverage/AGENTS.md": NONE,
            ".github/workflows/AGENTS.md": NONE,
            "NetMonitor-iOS/Views/AGENTS.md": {"ios"},
            "NetMonitor-macOS/Views/AGENTS.md": {"macos"},
            "Packages/NetMonitorCore/AGENTS.md": ALL,
            "Shared/A.md": ALL,
            "Tests/A.md": ALL,
            "NetMonitor-2.0.xcodeproj/project.pbxproj": ALL,
            "docs/mockups/a.html": NONE,
            "scripts/ax/driver.swift": NONE,
            "scripts/setup-worktree.sh": NONE,
            ".factory/init.sh": NONE,
            ".githooks/pre-commit": NONE,
            "Tests/Fixtures-source/V23.swift.txt": NONE,
            ".swiftlint.yml": ALL,
            "NewFolder/A.swift": ALL,
            "Tests/NewTests/A.swift": ALL,
        }
        for path, expected in rules.items():
            before = self.git("rev-parse", "HEAD")
            self.commit(path)
            self.assertEqual(self.areas(before), expected, path)

    def test_areas_add_up_over_every_commit(self):
        self.commit("NetMonitor-iOS/A.swift")
        self.commit("NetMonitor-macOS/B.swift", "README.md")
        self.assertEqual(self.areas(self.base), {"ios", "macos"})

    def test_a_deleted_file_counts(self):
        before = self.commit("NetMonitor-macOS/A.swift")
        self.git("rm", "-q", "NetMonitor-macOS/A.swift")
        self.git("commit", "-q", "-m", "delete")
        self.assertEqual(self.areas(before), {"macos"})

    def test_deleting_the_markdown_the_widget_bundles_needs_ios(self):
        before = self.commit("NetMonitor-iOS/Widget/AGENTS.md")
        self.git("rm", "-q", "NetMonitor-iOS/Widget/AGENTS.md")
        self.git("commit", "-q", "-m", "delete")
        self.assertEqual(self.areas(before), {"ios"})

    def test_a_move_counts_both_ends(self):
        before = self.commit("NetMonitor-iOS/A.swift")
        (self.dir / "docs").mkdir()
        self.git("mv", "NetMonitor-iOS/A.swift", "docs/A.swift")
        self.git("commit", "-q", "-m", "move")
        self.assertEqual(self.areas(before), {"ios"})

    def test_commits_only_on_the_base_do_not_count(self):
        self.git("checkout", "-q", "-b", "pr")
        head = self.commit("NetMonitor-iOS/A.swift")
        self.git("checkout", "-q", "main")
        moved_main = self.commit("Packages/A.swift")
        self.assertEqual(self.areas(moved_main, head), {"ios"})

    def test_names_with_spaces_and_accents(self):
        before = self.commit("docs/PR notes é.txt")
        self.assertEqual(self.areas(self.base), NONE)
        self.commit("NetMonitor-iOS/Vué A.swift")
        self.assertEqual(self.areas(before), {"ios"})

    def test_an_empty_diff_needs_nothing(self):
        self.assertEqual(self.areas("HEAD"), NONE)

    def test_a_bad_commit_fails_and_prints_no_areas(self):
        result = self.run_script("0" * 40, "HEAD")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_a_diff_that_stops_partway_fails_and_prints_no_areas(self):
        env = self.stub("git", "echo README.md; exit 1\n")
        result = subprocess.run([CI / "affected-areas.sh", "a", "b"], cwd=self.dir, env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    @needs_sandbox
    def test_no_temporary_files_are_needed(self):
        self.commit("NetMonitor-iOS/A.swift")
        result = subprocess.run([*NO_WRITES, CI / "affected-areas.sh", self.base, "HEAD"], cwd=self.dir, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout), (0, "ios=true\nmacos=false\npackages=false\n"), result.stderr)


class TestLog(TempDir):
    PASSED = "✔ Test run with 1426 tests in 195 suites passed after 470.326 seconds.\n"

    def check(self, text):
        log = self.dir / "a.log"
        log.write_text(text)
        return subprocess.run([CI / "check-test-log.sh", log], capture_output=True, text=True)

    def test_a_clean_log_passes(self):
        self.assertEqual(self.check(self.PASSED).returncode, 0)

    def test_a_restarted_suite_fails(self):
        result = self.check("Restarting after unexpected exit, crash, or test timeout\n" + self.PASSED)
        self.assertEqual(result.returncode, 1)
        self.assertIn("a suite crashed", result.stdout)

    def test_each_swift_trap_fails(self):
        # As Swift prints them: with a message, and without one (a bare fatalError(), precondition or assert).
        for trap in ("Fatal error: Index out of range", "Fatal error", "Precondition failed: count", "Precondition failed",
                     "Assertion failed: count", "Assertion failed"):
            result = self.check(f"A/B.swift:12: {trap}\n" + self.PASSED)
            self.assertEqual(result.returncode, 1, trap)
            self.assertIn("a suite crashed", result.stdout, trap)

    def test_no_test_run_line_fails(self):
        self.assertEqual(self.check("** TEST SUCCEEDED **\n").returncode, 1)
        self.assertEqual(self.check("").returncode, 1)

    def test_a_crash_after_an_invalid_byte_fails(self):
        log = self.dir / "a.log"
        log.write_bytes(b"x\xff\nA.swift:1: Fatal error: nil\n" + self.PASSED.encode())
        for locale in ("en_US.UTF-8", "C"):
            result = subprocess.run([CI / "check-test-log.sh", log], env={**os.environ, "LC_ALL": locale}, capture_output=True)
            self.assertEqual(result.returncode, 1, locale)
            self.assertIn(b"a suite crashed", result.stdout, locale)

    def test_a_run_of_no_tests_fails(self):
        result = self.check("✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("no finished", result.stdout)

    def test_a_line_that_only_mentions_a_test_run_does_not_count(self):
        for line in ("Test run with coverage enabled\n", "◇ Test run with 5 tests started.\n"):
            self.assertEqual(self.check(line).returncode, 1, line)
            self.assertEqual(self.check(line + self.PASSED).returncode, 0, line)

    def test_a_run_of_one_test_passes(self):
        self.assertEqual(self.check("✔ Test run with 1 test in 1 suite passed after 0.001 seconds.\n").returncode, 0)

    def test_core_data_reporting_a_corrupt_store_passes(self):
        core_data = "CoreData: error: (26) Fatal error.  The database at /tmp/devices.store is corrupted.  SQLite error code:26\n"
        self.assertEqual(self.check(core_data + self.PASSED).returncode, 0)
        self.assertEqual(self.check(core_data.strip() + " A.swift:1: Fatal error: nil\n" + self.PASSED).returncode, 1)

    def test_a_failed_run_fails(self):
        for line in ("✘ Test run with 1659 tests in 249 suites failed after 292.865 seconds with 1 issue.\n",
                     self.PASSED + "** TEST FAILED **\n"):
            result = self.check(line)
            self.assertEqual(result.returncode, 1, line)
            self.assertIn("the test run failed", result.stdout)

    def test_a_known_issue_passes(self):
        line = "━ Test run with 3117 tests in 373 suites passed after 158.038 seconds with 1 known issue.\n"
        self.assertEqual(self.check(line).returncode, 0)

    def test_an_unreadable_log_fails(self):
        self.assertNotEqual(subprocess.run([CI / "check-test-log.sh", self.dir / "none.log"], capture_output=True).returncode, 0)

    def test_a_scan_that_errors_fails(self):
        log = self.dir / "a.log"
        log.write_text(self.PASSED)
        # Only the crash scan errors, after the run line was found.
        env = self.stub("grep", 'case "$*" in *Restarting*) exit 2 ;; esac\nexec /usr/bin/grep "$@"\n')
        result = subprocess.run([CI / "check-test-log.sh", log], env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)

    @needs_sandbox
    def test_no_temporary_files_are_needed(self):
        for text, expected in ((self.PASSED, 0), ("A.swift:1: Fatal error: nil\n" + self.PASSED, 1)):
            log = self.dir / "a.log"
            log.write_text(text)
            result = subprocess.run([*NO_WRITES, CI / "check-test-log.sh", log], capture_output=True, text=True)
            self.assertEqual(result.returncode, expected, result.stderr)


class CoverageGate(TempDir):
    """The gate on coverage files that already exist; no test command runs."""

    def gate(self, *areas):
        env = {**os.environ, "BUILD_DIR": str(self.dir), "SKIP_XCODE_TESTS": "1", "SKIP_PACKAGE_TESTS": "1"}
        return subprocess.run([GATE, *areas], env=env, capture_output=True, text=True)

    def app(self, platform, percent):
        target = {"name": f"NetMonitor-{platform}.app", "coveredLines": percent, "executableLines": 100}
        (self.dir / f"NetMonitor-{platform}-coverage.json").write_text(json.dumps({"targets": [target]}))

    def package(self, name, percent):
        data = {"data": [{"totals": {"lines": {"percent": percent}}}]}
        (self.dir / f"{name}-coverage.json").write_text(json.dumps(data))

    def summary(self):
        return {t["name"]: t["status"] for t in json.loads((self.dir / "coverage-summary.json").read_text())["targets"]}

    def test_one_area_needs_only_its_own_coverage(self):
        self.app("iOS", 90)
        self.assertEqual(self.gate("ios").returncode, 0)
        self.assertEqual(self.summary(), {"NetMonitor-iOS.app": "PASS"})

    def test_each_area_fails_below_its_minimum(self):
        self.app("iOS", 1)
        self.app("macOS", 1)
        self.package("NetMonitorCore", 90)
        self.package("NetworkScanKit", 0)
        for area in ("ios", "macos", "packages"):
            self.assertEqual(self.gate(area).returncode, 1, area)
        self.assertEqual(self.summary(), {"NetMonitorCore": "PASS", "NetworkScanKit": "FAIL"})

    def test_no_area_checks_all_three(self):
        self.app("iOS", 90)
        self.app("macOS", 90)
        self.package("NetMonitorCore", 90)
        self.assertEqual(self.gate().returncode, 1)
        self.package("NetworkScanKit", 90)
        self.assertEqual(self.gate().returncode, 0)
        self.assertEqual(len(self.summary()), 4)

    def test_missing_coverage_and_unknown_areas_fail(self):
        self.assertEqual(self.gate("macos").returncode, 1)
        self.assertEqual(self.gate("watch").returncode, 2)


class CoverageGateRuns(TempDir):
    """The gate with stub test commands. Coverage is always high, so only the run can fail it."""

    AREAS = {"NetMonitor-iOS": "ios", "NetMonitor-macOS": "macos", "NetMonitorCore": "packages", "NetworkScanKit": "packages"}
    APPS = ("NetMonitor-iOS", "NetMonitor-macOS")

    def setUp(self):
        super().setUp()
        apps = [{"name": f"{app}.app", "coveredLines": 90, "executableLines": 100} for app in self.APPS]
        (self.dir / "xccov.json").write_text(json.dumps({"targets": apps}))
        (self.dir / "llvm.json").write_text(json.dumps({"data": [{"totals": {"lines": {"percent": 90}}}]}))
        for name in self.AREAS:
            self.run_of(name)
        finish = f'cat "{self.dir}/$name.txt"; exit "$(cat "{self.dir}/$name.exit")"\n'
        self.stub("xcodebuild", f'printf "%s\\n" "$@" > "{self.dir}/xcodebuild.args"\n' 'while [[ "$1" != -scheme ]]; do shift; done\nname="$2"\n' + finish)
        self.stub("xcrun", f'cat "{self.dir}/xccov.json"\n')
        self.env = self.stub("swift", f'if [[ "$*" == *--show-codecov-path* ]]; then echo "{self.dir}/llvm.json"; exit; fi\n'
                                      'name="$(basename "$PWD")"\n' + finish)

    def run_of(self, name, log=TestLog.PASSED, status=0):
        (self.dir / f"{name}.txt").write_text(log)
        (self.dir / f"{name}.exit").write_text(str(status))

    def gate(self, area, **extra):
        env = {k: v for k, v in self.env.items() if not k.startswith("SKIP_") and k != "DERIVED_DATA_PATH"}
        return subprocess.run([GATE, area], env={**env, "BUILD_DIR": str(self.dir / "out"), **extra}, capture_output=True, text=True)

    def assert_fails(self, names, log, status, message=""):
        for name in names:
            self.run_of(name, log, status)
            result = self.gate(self.AREAS[name])
            self.assertNotEqual(result.returncode, 0, name)
            self.assertIn(message, result.stdout, name)
            self.run_of(name)

    def test_clean_runs_pass(self):
        for area in ALL:
            result = self.gate(area)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_private_derived_data_path_reaches_both_app_runs(self):
        for area in ("ios", "macos"):
            self.assertEqual(self.gate(area, DERIVED_DATA_PATH="/tmp/private dd").returncode, 0, area)
            self.assertIn("-derivedDataPath\n/tmp/private dd\n", (self.dir / "xcodebuild.args").read_text(), area)
            self.assertEqual(self.gate(area).returncode, 0, area)
            self.assertNotIn("-derivedDataPath", (self.dir / "xcodebuild.args").read_text(), area)

    def test_a_failing_test_command_fails(self):
        self.assert_fails(self.AREAS, TestLog.PASSED, 1)

    def test_a_hidden_restart_fails(self):
        self.assert_fails(self.AREAS, "Restarting after unexpected exit, crash, or test timeout\n" + TestLog.PASSED, 0, "a suite crashed")

    def test_a_hidden_trap_fails(self):
        self.assert_fails(self.AREAS, "A.swift:1: Fatal error: nil\n" + TestLog.PASSED, 0, "a suite crashed")

    def test_a_run_that_never_finished_fails(self):
        self.assert_fails(self.AREAS, "** TEST SUCCEEDED **\n", 0, "no finished 'Test run with")


class IOSSimulatorWait(unittest.TestCase):
    DESTINATION = "platform=iOS Simulator,id=00000000-0000-4000-8000-000000000265"

    @staticmethod
    def inventory(version, udid, *, model="iPhone-17", runtime_available=True, device_available=True):
        runtime_id = "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-")
        return json.dumps({
            "runtimes": [{"identifier": runtime_id, "version": version, "isAvailable": runtime_available}],
            "devices": {runtime_id: [{
                "name": model.replace("-", " "),
                "deviceTypeIdentifier": f"com.apple.CoreSimulator.SimDeviceType.{model}",
                "udid": udid,
                "isAvailable": device_available,
            }]},
        })

    def run_preflight(self, probes):
        # Scripted command durations exercise the real deadline without a two-minute test.
        seconds = 0
        polls = iter(probes)
        timeouts = []
        stdout, stderr = io.StringIO(), io.StringIO()

        def advance(duration):
            nonlocal seconds
            seconds += duration

        def run(command, *, timeout, **kwargs):
            if command == ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"]:
                return subprocess.CompletedProcess(command, 0, "26.5.1\n", "")
            self.assertEqual(command, ["xcrun", "simctl", "list", "-j"])
            timeouts.append(timeout)
            duration, inventory, error = next(polls)
            advance(min(duration, timeout))
            if duration > timeout:
                raise subprocess.TimeoutExpired(command, timeout, stderr=error.encode())
            return subprocess.CompletedProcess(command, 0, inventory, error)

        with (
            mock.patch("subprocess.run", side_effect=run),
            mock.patch("time.monotonic", side_effect=lambda: seconds),
            mock.patch("time.sleep", side_effect=advance),
            redirect_stdout(stdout),
            redirect_stderr(stderr),
            self.assertRaises(SystemExit) as exit_status,
        ):
            runpy.run_path(str(CI / "wait-for-ios-simulator.py"), run_name="__main__")
        return exit_status.exception.code, stdout.getvalue().strip(), stderr.getvalue(), seconds, timeouts

    def test_a_slow_inventory_probe_can_answer(self):
        inventory = self.inventory("26.5", "00000000-0000-4000-8000-000000000265")
        code, destination, log, seconds, timeouts = self.run_preflight([(25, inventory, "")] * 13)
        self.assertEqual((code, destination, seconds, timeouts), (0, self.DESTINATION, 25, [60]))
        self.assertIn("iOS 26.5", log)

    def test_an_older_ready_iphone_does_not_end_the_wait(self):
        old_id = "00000000-0000-4000-8000-000000000262"
        old = self.inventory("26.2", old_id)
        unavailable = self.inventory("26.5", "00000000-0000-4000-8000-000000000263", runtime_available=False)
        wrong_model = self.inventory("26.5", "00000000-0000-4000-8000-000000000264", model="iPhone-17-Pro")
        current = self.inventory("26.5", "00000000-0000-4000-8000-000000000265")
        probes = [(0, inventory, "") for inventory in (old, unavailable, wrong_model, current)]
        code, destination, _, seconds, _ = self.run_preflight(probes)
        self.assertEqual((code, destination, seconds), (0, self.DESTINATION, 15))

    def test_matching_display_name_does_not_select_the_wrong_device_type(self):
        inventory = json.loads(self.inventory("26.5", "00000000-0000-4000-8000-000000000265"))
        devices = next(iter(inventory["devices"].values()))
        devices.insert(0, {
            "name": "iPhone 17",
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M4",
            "udid": "00000000-0000-4000-8000-000000000266",
            "isAvailable": True,
        })
        code, destination, log, _, _ = self.run_preflight([(0, json.dumps(inventory), "")])
        self.assertEqual((code, destination), (0, self.DESTINATION))
        self.assertIn("com.apple.CoreSimulator.SimDeviceType.iPhone-17", log)

    def test_incomplete_inventory_is_printed_before_retrying(self):
        current = self.inventory("26.5", "00000000-0000-4000-8000-000000000265")
        no_runtimes = '{"devices": {}}'
        incomplete_runtime = json.loads(current)
        del incomplete_runtime["runtimes"][0]["version"]
        no_version = json.dumps(incomplete_runtime)
        probes = [(0, inventory, "") for inventory in (no_runtimes, no_version, current)]
        code, destination, log, _, _ = self.run_preflight(probes)
        self.assertEqual((code, destination), (0, self.DESTINATION))
        self.assertIn(f"invalid inventory: 'runtimes'\n{no_runtimes}", log)
        self.assertIn(f"invalid inventory: 'version'\n{no_version}", log)

    def test_expiry_caps_the_last_probe_and_prints_the_full_inventory_and_errors(self):
        unavailable = self.inventory("26.5", "00000000-0000-4000-8000-000000000265", device_available=False)
        probes = [(1, unavailable, ""), (80, "", "simctl stalled"), (80, "", "simctl still stalled")]
        code, destination, log, seconds, timeouts = self.run_preflight(probes)
        self.assertEqual((code, destination, seconds, timeouts), (1, "", 120, [60, 60, 49]))
        self.assertIn(unavailable, log)
        self.assertIn("simctl stalled", log)
        self.assertIn("simctl still stalled", log)


class UITestLaunches(unittest.TestCase):
    # Strings and comments, which may mention launch() without calling it.
    PROSE = r'''"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|/\*[\s\S]*?\*/|//.*'''

    def test_ios_ui_tests_launch_only_inside_the_guard(self):
        """#1076. Not seen: activate() on a terminated app, which starts it too, or a launch through another name."""
        hits = []
        for path in sorted((CI.parents[1] / "Tests" / "NetMonitor-iOSUITests").rglob("*.swift")):
            code = re.sub(self.PROSE, lambda prose: "\n" * prose[0].count("\n"), path.read_text())
            for hit in re.finditer(r"(?<!\w)launch\s*\(\s*\)", code):
                before = code[:hit.start()]
                inside = (re.findall(r"func (\w+)", before) or ["no function"])[-1]
                hits.append((path.name, inside, before.count("\n") + 1))
        self.assertEqual([hit[:2] for hit in hits], [("IOSUITestCase.swift", "launchWithFixtureDevices")],
                         f"UI tests start the app with launchWithFixtureDevices(); launch() is at {hits}")


if __name__ == "__main__":
    unittest.main()
