"""Tests for the CI scripts, on real git repos and files. Run: python3 -m unittest scripts/ci/test_ci_scripts.py"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parent
GATE = CI.parent / "coverage" / "collect-and-gate.sh"
NONE, ALL = set(), {"ios", "macos", "packages"}


class TempDir(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)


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
            "Packages/NetMonitorCore/Sources/NetMonitorCore/Resources/Licenses/A.md": ALL,
            "Packages/NetMonitorCore/Tests/NetMonitorCoreTests/TestFixtures/A.md": ALL,
            "Shared/UITest/A.swift": ALL,
            "Tests/Shared/A.swift": ALL,
            "project.yml": ALL,
            "NetMonitor-2.0.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved": ALL,
            ".github/workflows/lint.yml": ALL,
            "scripts/coverage/collect-and-gate.sh": ALL,
            "scripts/ci/affected-areas.sh": ALL,
            "README.md": NONE,
            "NetMonitor-iOS/Views/AGENTS.md": NONE,
            "Packages/NetMonitorCore/AGENTS.md": NONE,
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

    def test_a_swift_trap_fails_with_or_without_a_message(self):
        for trap in ("A/B.swift:12: Fatal error: Index out of range\n", "A/B.swift:12: Fatal error\n"):
            self.assertEqual(self.check(trap + self.PASSED).returncode, 1, trap)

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

    def test_core_data_reporting_a_corrupt_store_passes(self):
        core_data = "CoreData: error: (26) Fatal error.  The database at /tmp/devices.store is corrupted.  SQLite error code:26\n"
        self.assertEqual(self.check(core_data + self.PASSED).returncode, 0)
        self.assertEqual(self.check(core_data.strip() + " A.swift:1: Fatal error: nil\n" + self.PASSED).returncode, 1)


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


if __name__ == "__main__":
    unittest.main()
