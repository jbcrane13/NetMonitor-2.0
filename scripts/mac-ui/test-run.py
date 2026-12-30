"""Exercise run.sh without running Xcode, opening windows, or using the real store."""

import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parent
FIXTURE_SHA = "0123456789abcdef0123456789abcdef01234567"
UI_PASS = "Test Case '-[NetMonitor_macOSUITests.ExampleTests testExample]' passed (0.100 seconds)"
UNIT_PASS = "Test run with 1 test in 1 suite passed after 0.100 seconds."
CRASH = "Restarting after unexpected exit, crash, or test timeout"
# The macOS test-without-building logs from #900 end with these banners.
EXECUTE_SUCCEEDED = "** TEST EXECUTE SUCCEEDED **"
EXECUTE_FAILED = "** TEST EXECUTE FAILED **"
STORE = Path("Library/Containers/com.netmonitor.NetMonitor/Data/Library/Application Support")


class RunTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.home = self.root / "fixture-home"
        self.store = self.home / STORE
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.lock = self.root / "test.lock"
        self.addCleanup(self.release_fixture_supervisor)
        runner = (SCRIPTS / "run.sh").read_text().replace("/tmp/nm-node-test.lock", str(self.lock))
        (self.root / "run.sh").write_text(runner)
        self.products = self.root / "dd/Build/Products"
        self.products.mkdir(parents=True)
        self.ready = self.products / ".isolated-build-ready"
        self.ready.write_text("Xcode 27.3\nBuild version 27C47\n")
        shutil.copyfile(SCRIPTS / "prepare-run-file.py", self.root / "prepare-run-file.py")
        app = "__TESTROOT__/Debug/NetMonitor-macOS.app"
        for name, target, paths in (
            ("no-capture.xctestrun", "NetMonitor-macOSUITests", {
                "TestHostPath": "__TESTROOT__/Debug/NetMonitor-macOSUITests-Runner.app",
                "UITargetAppPath": app,
            }),
            ("no-capture-unit.xctestrun", "NetMonitor-macOSTests", {"TestHostPath": app}),
        ):
            bundle = f"__TESTHOST__/Contents/PlugIns/{target}.xctest"
            host = paths["TestHostPath"].replace("__TESTROOT__", str(self.products))
            bundle_path = Path(bundle.replace("__TESTHOST__", host))
            self.write_fixture_executable(Path(host))
            self.write_fixture_executable(
                bundle_path,
                "@objc NetMonitor_macOSUITests.ExampleTests.testExample() -> ()\n"
                "@objc NetMonitor_macOSUITests.OtherTests.testExample() throws -> ()\n"
                "NetMonitor_macOSUITests.ExampleTests.testSwiftOnly() -> ()\n",
            )
            fixture = {
                target: {
                    **paths,
                    "TestBundlePath": bundle,
                    "CommandLineArguments": ["-DisableDiagnosticScreenshots", "YES", "-DisableDiagnosticScreenRecordings", "YES"],
                    "SystemAttachmentLifetime": "keepNever",
                    "PreferredScreenCaptureFormat": "screenshots",
                },
                "__xctestrun_metadata__": {"FormatVersion": 1},
            }
            (self.products / name).write_bytes(plistlib.dumps(fixture))
        guard_binary = self.root / "window-check"
        guard_binary.touch()
        guard_binary.chmod(0o755)
        # Apple's python3 needs a real DEVELOPER_DIR, and these tests set a made-up one.
        self.stub("python3", f'exec "{sys.executable}" "$@"')
        self.stub("pgrep", "exit 1")
        self.stub("codesign", '''
case "$1" in
    --verify) [[ ! -e bad-signature ]] ;;
    -d) echo '<plist/>' ;;
    -dv) echo 'Identifier=com.netmonitor.NetMonitor.xcuitest'
         echo 'Signature=adhoc'
         echo 'TeamIdentifier=not set' ;;
    *) exit 99 ;;
esac
''')
        self.stub("plutil", '''
if [[ "$2" == CFBundleIdentifier ]]; then echo com.netmonitor.NetMonitor.xcuitest; else echo true; fi
''')

        guard = self.root / "source/scripts/mac-ui"
        guard.mkdir(parents=True)
        (self.root / "source/SOURCE_SHA").write_text(f"{FIXTURE_SHA}\n")
        shutil.copyfile(SCRIPTS / "mac-window-preflight.swift", guard / "mac-window-preflight.swift")
        (guard / "with-unlocked-console.sh").write_text('''
echo "$NM_MAC_HOSTED_UNIT" >> wrapper-calls
[[ ! -e /dev/fd/9 ]] || exit 99
while (($#)); do
    if [[ "$1" == -resultBundlePath ]]; then
        mkdir "$2" || exit 99
        break
    fi
    shift
done
if [[ "${MOCK_HOLD:-}" == 1 ]]; then
    stop() {
        touch cleanup-started
        deadline=$((SECONDS + 10))
        until [[ -e finish-cleanup ]] || ((SECONDS >= deadline)); do sleep 0.02; done
        touch cleanup-finished
        exit 0
    }
    trap stop TERM INT HUP
    touch running
    deadline=$((SECONDS + 10))
    until ((SECONDS >= deadline)); do sleep 0.02; done
fi
printf '%s\\n' "$MOCK_LOG"
exit "$MOCK_EXIT"
''')
        shutil.copyfile(SCRIPTS.parent / "ci/check-test-log.sh", self.root / "check-test-log.sh")
        self.stub("xcode-select", 'echo /Applications/Fixture-Xcode.app/Contents/Developer')
        self.stub("xcodebuild", "exit 99")
        self.stub("nm", '[[ "$1 $2 $3" == "-arch arm64 -Uj" ]] && cat "$4"')
        self.stub("xcrun", "exit 99")

    @staticmethod
    def write_fixture_executable(bundle, contents=""):
        executable = bundle / "Contents/MacOS" / bundle.stem
        executable.parent.mkdir(parents=True, exist_ok=True)
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": bundle.stem}))
        executable.write_text(contents)
        executable.chmod(0o755)

    def stub(self, name, code):
        if name == "xcrun":
            code = 'if [[ "$*" == "swift-demangle --compact" ]]; then exec cat; fi\n' + code
        if name == "xcodebuild":
            code = """
if [[ "$1" == -version ]]; then
    [[ -n "$DEVELOPER_DIR" ]] || exit 99
    printf 'Xcode %s\nBuild version %s\n' "${MOCK_XCODE_VERSION:-27.3}" "${MOCK_XCODE_BUILD:-27C47}"
    exit 0
fi
""" + code
        command = self.bin / name
        command.write_text("#!/bin/bash\n" + code + "\n")
        command.chmod(0o755)

    def mode_command(self, mode, runner=None):
        command = ["/bin/bash", runner or self.root / "run.sh", mode]
        if mode == "test":
            command.append("ExampleTests/testExample")
        return command

    def mode_env(self, log="", status=0, **overrides):
        return {
            **os.environ,
            "HOME": str(self.home),
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "MOCK_LOG": log,
            "MOCK_EXIT": str(status),
            "BASH_ENV": str(self.fast_ui_quiet_clock()),
            **overrides,
        }

    def run_mode(self, mode, log="", status=0, runner=None, **env):
        (self.root / "wrapper-calls").unlink(missing_ok=True)
        return subprocess.run(
            self.mode_command(mode, runner),
            env=self.mode_env(log, status, **env),
            capture_output=True,
            text=True,
            timeout=10,
        )

    def start_mode(self, mode, **env):
        process = subprocess.Popen(
            self.mode_command(mode),
            env=self.mode_env(**env),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        self.addCleanup(self.finish_process, process)
        return process

    def finish_process(self, process):
        if process.poll() is None:
            (self.root / "finish-cleanup").touch()
            process.terminate()
            process.wait(timeout=5)

    def wait_for_file(self, name, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if (self.root / name).exists():
                return
            time.sleep(0.02)
        logs = [path.read_text() for path in self.root.glob("runs/*/logs/*.log")]
        self.fail(f"timed out waiting for {name}: {logs}")

    def release_fixture_supervisor(self):
        holds = list(self.root.glob("runs/*/*.holding-lock"))
        for hold in holds:
            hold.with_suffix(".release-lock").touch()
        if holds:
            subprocess.run(["lockf", "-k", "-t", "5", self.lock, "/usr/bin/true"], check=True, timeout=7)

    def try_lock(self):
        return subprocess.run(
            ["lockf", "-k", "-t", "0", self.lock, "/usr/bin/true"],
            capture_output=True,
            timeout=5,
        ).returncode

    def test_results_append_source_sha_in_both_modes(self):
        for mode, passing_log, columns in (("test", UI_PASS, 7), ("unit", UNIT_PASS, 6)):
            with self.subTest(mode=mode):
                result = self.run_mode(mode, passing_log)
                self.assertEqual(result.returncode, 0, result.stdout)
                run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                fields = (run / "results.tsv").read_text().rstrip("\n").split("\t")
                self.assertEqual(len(fields), columns)
                self.assertEqual(fields[-1], FIXTURE_SHA)

    def test_unit_requires_a_clean_completed_run(self):
        for log, expected in ((UNIT_PASS, 0), ("", 1), (f"{UNIT_PASS}\n{CRASH}", 1)):
            with self.subTest(log=log):
                result = self.run_mode("unit", log)
                self.assertEqual(result.returncode, expected, result.stdout)

    def test_unit_refuses_filtered_run_file_before_the_wrapper(self):
        run_file = self.products / "no-capture-unit.xctestrun"
        contents = plistlib.loads(run_file.read_bytes())
        contents["NetMonitor-macOSTests"]["SkipTestIdentifiers"] = ["ExampleTests/testExample"]
        run_file.write_bytes(plistlib.dumps(contents))
        result = self.run_mode("unit", UNIT_PASS)
        self.assertEqual(result.returncode, 64, result.stdout)
        self.assertIn("nonempty SkipTestIdentifiers", result.stdout)
        self.assertFalse((self.root / "wrapper-calls").exists())
        self.assertFalse(Path(f"{self.lock}.in-flight").exists())
        self.assertEqual(self.try_lock(), 0)

    def test_unit_log_checker_is_staged_outside_the_old_archive(self):
        self.assertFalse((self.root / "source/scripts/ci/check-test-log.sh").exists())
        result = self.run_mode("unit", UNIT_PASS)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("PASSED", result.stdout)

    def test_unverified_xcode_version_or_build_refuses_before_launch(self):
        for mode in ("test", "unit", "build"):
            for version, build in (("27.4", "27C47"), ("27.3", "27C99")):
                with self.subTest(mode=mode, version=version, build=build):
                    result = self.run_mode(
                        mode, DEVELOPER_DIR="/Applications/Fixture-Xcode.app/Contents/Developer",
                        MOCK_XCODE_VERSION=version, MOCK_XCODE_BUILD=build,
                    )
                    self.assertEqual(result.returncode, 64, result.stdout)
                    run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                    log, = run.glob("build.log" if mode == "build" else "logs/*.log")
                    self.assertIn(f"BLOCKED: NOT RUN: unverified Xcode for capture-disabled testing "
                                  f"(Xcode {version}, Build version {build})", log.read_text())
                    self.assertFalse((self.root / "wrapper-calls").exists())
                    self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                    self.assertEqual(self.try_lock(), 0)

    def test_symlinked_build_ancestors_are_refused_before_build_and_test(self):
        for path in (self.products, self.products.parent, self.root / "dd"):
            with self.subTest(path=path.name):
                alternate = path.with_name("Fixture-" + path.name)
                path.rename(alternate)
                path.symlink_to(alternate, target_is_directory=True)
                try:
                    for mode in ("build", "test", "unit"):
                        result = self.run_mode(mode)
                        self.assert_prelaunch_refusal(
                            result, f"build ancestor is a symlink: {path.parent.resolve() / path.name}",
                        )
                finally:
                    path.unlink()
                    alternate.rename(path)

    def test_old_build_without_verified_toolchain_stamp_requires_rebuild(self):
        self.ready.write_text("")
        result = self.run_mode("test", UI_PASS)
        self.assertEqual(result.returncode, 64, result.stdout)
        run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
        log, = (run / "logs").iterdir()
        self.assertIn("rebuild with the verified Xcode", log.read_text())
        self.assertFalse((self.root / "wrapper-calls").exists())
        self.assertEqual(self.try_lock(), 0)

    def test_ui_requires_a_clean_pass_for_the_selected_method(self):
        for log, expected in (
            (UI_PASS, 0),
            (UI_PASS.replace("NetMonitor_macOSUITests.", ""), 0),
            ("", 1),
            (UI_PASS.replace("testExample", "testOther"), 1),
            (UI_PASS.replace("passed", "skipped"), 1),
            (f"{UI_PASS}\n{CRASH}", 1),
        ):
            with self.subTest(log=log):
                result = self.run_mode("test", log)
                self.assertEqual(result.returncode, expected, result.stdout)

    def test_unknown_selectors_reject_whole_batch_before_any_launch(self):
        unknown = ["MissingTests/testExample", "ExampleTests/testSwiftOnly", "ExampleTests/testAbsent"]
        result = subprocess.run(
            self.mode_command("test") + unknown,
            env=self.mode_env(UI_PASS),
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 64, result.stdout)
        for selector in unknown:
            self.assertIn(selector, result.stdout)
        self.assertIn("unknown selectors in the built UI test bundle", result.stdout)
        self.assertFalse((self.root / "wrapper-calls").exists())
        self.assertFalse(Path(f"{self.lock}.in-flight").exists())
        self.assertFalse(Path(f"{self.lock}.blocked").exists())
        self.assertEqual(self.try_lock(), 0)

    def test_duplicate_selectors_are_rejected_before_any_test_starts(self):
        result = subprocess.run(
            self.mode_command("test") + ["ExampleTests/testOther", "ExampleTests/testExample"],
            env=self.mode_env(UI_PASS),
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertEqual(result.returncode, 64, result.stdout)
        self.assertIn("Duplicate test selector: ExampleTests/testExample", result.stderr)
        self.assertFalse((self.root / "wrapper-calls").exists())
        self.assertFalse((self.root / "runs").exists())

    def test_skipped_screenshot_marks_evidence_without_changing_xctest_result(self):
        skip = "Screenshot 'Fixture Window' skipped: screen capture unavailable"
        for log, expected in ((UI_PASS, ""), (f"{UI_PASS}\n{skip}", "EVIDENCE INCOMPLETE")):
            with self.subTest(evidence=expected):
                result = self.run_mode("test", log)
                self.assertEqual(result.returncode, 0, result.stdout)
                run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                row = (run / "results.tsv").read_text().rstrip("\n")
                fields = row.split("\t")
                self.assertEqual(fields[3], "passed (0.100 seconds)")
                self.assertEqual(fields[5], expected)
                self.assertIn(row, result.stdout)

    def test_guard_status_is_preserved_in_both_modes(self):
        for mode, passing_log in (("test", UI_PASS), ("unit", UNIT_PASS)):
            for status in (64, 73, 74, 75, 76, 77, 78, 79, 124, 129, 130, 131, 137, 143):
                with self.subTest(mode=mode, status=status):
                    result = self.run_mode(mode, passing_log, status)
                    self.assertEqual(result.returncode, status, result.stdout)
                    attempts = 2 if status == 78 else 1
                    self.assertEqual(len((self.root / "wrapper-calls").read_text().splitlines()), attempts)
                    verdict = "NOT COUNTED" if status == 78 else "BLOCKED" if status < 80 else "STOPPED"
                    run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                    rows = (run / "results.tsv").read_text().splitlines()
                    self.assertEqual(len(rows), attempts)
                    for row in rows:
                        self.assertEqual(row.split("\t")[3], verdict)

    def test_old_hosted_guard_is_a_blocked_attempt_in_tsv(self):
        (self.root / "source/scripts/mac-ui/mac-window-preflight.swift").write_text("// Old fixture\n")
        result = self.run_mode("unit", UNIT_PASS)
        self.assertEqual(result.returncode, 75, result.stdout)
        run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
        self.assertEqual((run / "results.tsv").read_text().split("\t")[3], "BLOCKED")
        self.assertFalse((self.root / "wrapper-calls").exists())

    def test_hosted_guard_without_single_display_check_is_refused(self):
        guard = self.root / "source/scripts/mac-ui/mac-window-preflight.swift"
        guard.write_text('let hostedUnit = ProcessInfo.processInfo.environment["NM_MAC_HOSTED_UNIT"] == "1"\n')
        refused = self.run_mode("unit", UNIT_PASS)
        self.assertEqual(refused.returncode, 75, refused.stdout)
        run = Path(refused.stdout.splitlines()[0].removeprefix("Artifacts: "))
        self.assertIn("predates the hosted-unit single-display guard", (run / "logs/unit-1.log").read_text())
        self.assertEqual((run / "results.tsv").read_text().split("\t")[3], "BLOCKED")
        self.assertFalse((self.root / "wrapper-calls").exists())
        self.assertEqual(self.run_mode("test", UI_PASS).returncode, 0)

    def test_missing_and_empty_store_folders_allow_the_runner(self):
        self.assertEqual(self.run_mode("unit", UNIT_PASS).returncode, 0)
        self.store.mkdir(parents=True)
        self.assertEqual(self.run_mode("unit", UNIT_PASS).returncode, 0)

    def test_network_identity_metadata_is_checked_without_reading_contents(self):
        identity = self.store / "NetMonitor/network-identity.json"
        identity.parent.mkdir(parents=True)
        identity.write_text("fixture data")
        identity.chmod(0)
        unchanged = self.run_mode("test", UI_PASS)
        self.assertEqual(unchanged.returncode, 0, unchanged.stdout)
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        wrapper.write_text('touch -t 202001020304 "$MOCK_IDENTITY" || exit 99\n' + wrapper.read_text())
        result = self.run_mode("test", UI_PASS, MOCK_IDENTITY=str(identity))
        self.assertEqual(result.returncode, 1, result.stdout)
        run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
        log, = (run / "logs").iterdir()
        self.assertIn("FAILED: real store changed", log.read_text())
        self.assertEqual(self.try_lock(), 0)

    @unittest.skipIf(os.geteuid() == 0, "root can read a mode-000 directory")
    def test_unreadable_store_folder_blocks_before_the_wrapper(self):
        self.store.mkdir(parents=True)
        (self.store / "default.store").touch()
        self.store.chmod(0)
        try:
            result = self.run_mode("unit", UNIT_PASS)
        finally:
            self.store.chmod(0o700)
        self.assertEqual(result.returncode, 76, result.stdout)
        self.assertFalse((self.root / "wrapper-calls").exists())

    def test_signals_keep_the_lock_until_test_cleanup_finishes(self):
        for sig, status in (
            (signal.SIGTERM, 143), (signal.SIGINT, 130), (signal.SIGHUP, 129), (signal.SIGQUIT, 131)
        ):
            with self.subTest(signal=sig):
                for name in ("running", "cleanup-started", "finish-cleanup", "cleanup-finished"):
                    (self.root / name).unlink(missing_ok=True)
                process = self.start_mode("test", MOCK_HOLD="1")
                self.wait_for_file("running")
                self.assertEqual(self.try_lock(), 75)
                process.send_signal(sig)
                self.wait_for_file("cleanup-started")
                self.assertEqual(self.try_lock(), 75)
                (self.root / "finish-cleanup").touch()
                self.assertEqual(process.wait(timeout=5), status)
                self.assertTrue((self.root / "cleanup-finished").exists())
                self.assertEqual(self.try_lock(), 0)

    def test_banner_keeps_xctest_output_without_counting_the_pass(self):
        for mode, passing_log in (("test", UI_PASS), ("unit", UNIT_PASS)):
            with self.subTest(mode=mode):
                result = self.run_mode(mode, passing_log, 78)
                self.assertEqual(result.returncode, 78, result.stdout)
                run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                rows = (run / "results.tsv").read_text().splitlines()
                self.assertEqual(len(rows), 2)
                self.assertTrue(all("NOT COUNTED" in row and "passed" not in row for row in rows))
                for log in (run / "logs").iterdir():
                    self.assertIn(passing_log, log.read_text())

    def test_concurrent_runs_of_one_selector_keep_distinct_evidence(self):
        processes = [self.start_mode("test", log=UI_PASS) for _ in range(2)]
        self.assertEqual([process.wait(timeout=10) for process in processes], [0, 0])
        folders = sorted((self.root / "runs").iterdir())
        self.assertEqual(len(folders), 2)
        for run in folders:
            log, = (run / "logs").iterdir()
            bundle, = (run / "results").iterdir()
            self.assertIn(UI_PASS, log.read_text())
            self.assertEqual(bundle.suffix, ".xcresult")
            self.assertTrue((run / "results.tsv").is_file())

    def test_cleanup_escalates_only_for_the_same_test_process(self):
        self.stub("pgrep", """
case "$MOCK_CLEANUP" in
    exits) grep -q -- '-TERM' signals || echo 900001 ;;
    killed) grep -q -- '-KILL' signals || echo 900001 ;;
    slow) (($(grep -c -- '-KILL' signals) >= 2)) || echo 900001 ;;
    *) echo 900001 ;;
esac
echo 900002
""")
        self.stub("ps", """
if [[ "$2" == 900002 ]]; then
    echo 'Mon Jan 1 00:00:00 2024 /Applications/Fixture.app/Contents/MacOS/NetMonitor-macOS'
    exit 0
fi
started='Mon Jan 1 00:00:00 2024'
if grep -q -- '-TERM' signals; then
    case "$MOCK_CLEANUP" in
        exits) exit 1 ;;
        replaced)
            echo 'Mon Jan 1 00:00:01 2024 /Applications/OtherFixture.app/Contents/MacOS/NetMonitor-macOS'
            exit 0 ;;
    esac
fi
if [[ "$MOCK_CLEANUP" == killed ]] && grep -q -- '-KILL' signals; then exit 1; fi
if [[ "$MOCK_CLEANUP" == slow ]] && (($(grep -c -- '-KILL' signals) >= 2)); then exit 1; fi
echo "$started $MOCK_APP_ROOT/dd/Build/Products/Debug/NetMonitor-macOS.app/Contents/MacOS/NetMonitor-macOS"
""")
        mocks = self.root / "cleanup-mocks.sh"
        mocks.write_text("""
kill() {
    case "${@: -1}" in
        900001|900002) echo "$*" >> signals ;;
        *) builtin kill "$@" ;;
    esac
}
# Advance the fixture clock only; the production poll count is bounded by elapsed seconds.
sleep() { SECONDS=$((SECONDS + 1)); }
""")
        signals = self.root / "signals"
        alias = self.root / "symlinked-build"
        alias.symlink_to(self.root, target_is_directory=True)
        term, kill = "-TERM 900001", "-KILL 900001"
        for scenario, expected, calls in (
            ("exits", 0, [term]), ("replaced", 0, [term]), ("killed", 0, [term, kill]),
            ("slow", 0, [term, kill] * 2), ("stuck", 76, None),
        ):
            with self.subTest(scenario=scenario):
                signals.write_text("")
                result = self.run_mode(
                    "test", UI_PASS, runner=alias / "run.sh",
                    BASH_ENV=str(mocks), MOCK_CLEANUP=scenario, MOCK_APP_ROOT=str(self.root.resolve()),
                )
                self.assertEqual(result.returncode, expected, result.stdout)
                sent = signals.read_text().splitlines()
                self.assertEqual(sent, calls or [term, kill] * (len(sent) // 2))
                if expected != 0:
                    self.assertGreater(len(sent), 4)
                    run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                    self.assertIn("BLOCKED", (run / "results.tsv").read_text())
                    log, = (run / "logs").iterdir()
                    self.assertIn("cleanup could not verify", log.read_text())
                    self.assertIn("BLOCKED: test cleanup did not reach", log.read_text())
                    self.assertEqual(self.try_lock(), 75)
                    self.release_fixture_supervisor()
                self.assertEqual(self.try_lock(), 0)

    def test_interrupted_open_waits_for_the_app_or_blocks_with_the_lock(self):
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        wrapper.write_text("""
export MOCK_LAUNCH_RECEIPT="$5/open-requested"
open -g -a "$NM_MAC_UI_APP" --args --uitesting
exit $?
""")
        self.stub("open", self.interrupt_after_launch_request())
        self.check_pending_launch("test")

    def mock_xctest_launcher(self):
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        wrapper.write_text("""
# NM_MAC_HOSTED_UNIT is accepted by this fixture in either mode.
export MOCK_LAUNCH_RECEIPT="$5/test-requested"
set -m
"$@" &
wait "$!"
""")
        self.stub("xcodebuild", """
if [[ -n "$MOCK_LOG" ]]; then
    [[ -f "$MOCK_LAUNCH_RECEIPT" ]] || exit 99
    printf '%s\n' "$MOCK_LOG"
    exit "$MOCK_EXIT"
fi
""" + self.interrupt_after_launch_request())

    def test_missing_test_bundle_is_refused_before_any_launch(self):
        for mode, host, target in (
            ("test", "NetMonitor-macOSUITests-Runner", "NetMonitor-macOSUITests"),
            ("unit", "NetMonitor-macOS", "NetMonitor-macOSTests"),
        ):
            with self.subTest(mode=mode):
                bundle = self.products / f"Debug/{host}.app/Contents/PlugIns/{target}.xctest"
                shutil.rmtree(bundle)
                result = self.run_mode(mode)
                self.assertEqual(result.returncode, 76, result.stdout)
                self.assertFalse((self.root / "wrapper-calls").exists())
                run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                log, = (run / "logs").iterdir()
                self.assertIn("test host or bundle is missing", log.read_text())
                self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                self.assertFalse(Path(f"{self.lock}.blocked").exists())
                self.assertEqual(self.try_lock(), 0)

    def test_missing_bundle_executables_are_refused_before_the_wrapper(self):
        debug = self.products / "Debug"
        app = debug / "NetMonitor-macOS.app"
        runner = debug / "NetMonitor-macOSUITests-Runner.app"
        unit_bundle = app / "Contents/PlugIns/NetMonitor-macOSTests.xctest"
        ui_bundle = runner / "Contents/PlugIns/NetMonitor-macOSUITests.xctest"
        for mode, bundle in (("test", app), ("test", runner), ("test", ui_bundle), ("unit", unit_bundle)):
            with self.subTest(mode=mode, bundle=bundle.name):
                executable = bundle / "Contents/MacOS" / bundle.stem
                hidden = executable.with_suffix(".hidden")
                executable.rename(hidden)
                try:
                    result = self.run_mode(mode)
                    self.assertEqual(result.returncode, 76, result.stdout)
                    self.assertFalse((self.root / "wrapper-calls").exists())
                    run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                    log, = (run / "logs").iterdir()
                    self.assertIn(f"missing or non-executable bundle executable: {executable.resolve()}", log.read_text())
                    self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                    self.assertFalse(Path(f"{self.lock}.blocked").exists())
                    self.assertEqual(self.try_lock(), 0)
                finally:
                    hidden.rename(executable)

    def test_refuses_a_different_bundle_in_the_verified_host(self):
        for mode, run_name, host, target in (
            ("test", "no-capture.xctestrun", "NetMonitor-macOSUITests-Runner", "NetMonitor-macOSUITests"),
            ("unit", "no-capture-unit.xctestrun", "NetMonitor-macOS", "NetMonitor-macOSTests"),
        ):
            with self.subTest(mode=mode):
                plugins = self.products / f"Debug/{host}.app/Contents/PlugIns"
                expected = plugins / f"{target}.xctest"
                other = plugins / "OtherTests.xctest"
                shutil.copytree(expected, other)
                run_file = self.products / run_name
                contents = plistlib.loads(run_file.read_bytes())
                contents[target]["TestBundlePath"] = "__TESTHOST__/Contents/PlugIns/OtherTests.xctest"
                run_file.write_bytes(plistlib.dumps(contents))
                result = self.run_mode(mode)
                self.assert_prelaunch_refusal(result, f"resolves to {other.resolve()}; expected {expected.resolve()}")

    def test_cleanup_refuses_symlinked_app_runner_and_debug_paths(self):
        debug = self.products / "Debug"
        for path in (debug / "NetMonitor-macOS.app", debug / "NetMonitor-macOSUITests-Runner.app", debug):
            with self.subTest(path=path.name):
                alternate = path.with_name("Fixture-" + path.name)
                path.rename(alternate)
                path.symlink_to(alternate, target_is_directory=True)
                try:
                    result = self.run_mode("test")
                    self.assert_prelaunch_refusal(result, "cleanup path")
                    self.assertIn("is a symlink" if path != debug else "resolves to", result.stdout)
                finally:
                    path.unlink()
                    alternate.rename(path)

    def test_app_and_runner_executable_names_must_match_cleanup(self):
        for mode, name in (
            ("test", "NetMonitor-macOS"),
            ("unit", "NetMonitor-macOS"),
            ("test", "NetMonitor-macOSUITests-Runner"),
        ):
            with self.subTest(mode=mode, executable=name):
                contents = self.products / f"Debug/{name}.app/Contents"
                plist = contents / "Info.plist"
                original = plist.read_bytes()
                binary = contents / "MacOS" / name
                renamed = binary.with_name("FixtureRunner")
                binary.rename(renamed)
                plist.write_bytes(plistlib.dumps({"CFBundleExecutable": renamed.name}))
                try:
                    result = self.run_mode(mode)
                    self.assert_prelaunch_refusal(
                        result, f"CFBundleExecutable {renamed.name!r} does not match cleanup name {name!r}",
                    )
                finally:
                    plist.write_bytes(original)
                    renamed.rename(binary)

    def assert_prelaunch_refusal(self, result, diagnostic):
        self.assertEqual(result.returncode, 64, result.stdout)
        self.assertIn(diagnostic, result.stdout)
        self.assertFalse((self.root / "wrapper-calls").exists())
        self.assertFalse(Path(f"{self.lock}.in-flight").exists())
        self.assertEqual(self.try_lock(), 0)

    def test_mixed_build_bundles_are_refused_before_launch_and_publication(self):
        for mode, run_name, host, target in (
            ("test", "no-capture.xctestrun", "NetMonitor-macOSUITests-Runner", "NetMonitor-macOSUITests"),
            ("unit", "no-capture-unit.xctestrun", "NetMonitor-macOS", "NetMonitor-macOSTests"),
        ):
            plugins = self.products / f"Debug/{host}.app/Contents/PlugIns"
            foreign_root = self.products.with_name("Products-other") if mode == "test" else self.products / "OtherHost"
            foreign = foreign_root / f"{target}.xctest"
            shutil.copytree(plugins / foreign.name, foreign)
            (plugins / "Linked.xctest").symlink_to(foreign, target_is_directory=True)
            allowed = self.products if mode == "test" else plugins
            run_file = self.products / run_name
            contents = plistlib.loads(run_file.read_bytes())
            for bundle_path in (str(foreign), "__TESTHOST__/Contents/PlugIns/Linked.xctest"):
                with self.subTest(mode=mode, bundle_path=bundle_path):
                    contents[target]["TestBundlePath"] = bundle_path
                    run_file.write_bytes(plistlib.dumps(contents))
                    result = self.run_mode(mode)
                    self.assertEqual(result.returncode, 64, result.stdout)
                    self.assertIn(str(foreign.resolve()), result.stdout)
                    self.assertIn(f"outside the verified build path {allowed.resolve()}", result.stdout)
                    self.assertFalse((self.root / "wrapper-calls").exists())
                    self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                    self.assertFalse(Path(f"{self.lock}.blocked").exists())
                    self.assertEqual(self.try_lock(), 0)

        self.mock_rebuild()
        (self.root / "finish-publication").touch()
        result = self.run_mode("build")
        self.assertEqual(result.returncode, 64, result.stdout)
        self.assertIn("outside the verified build path", result.stdout)
        self.assertNotIn("BUILD OK", result.stdout)
        self.assertFalse(self.ready.exists())
        self.assertEqual(self.try_lock(), 0)

    def test_normal_xcodebuild_error_does_not_settle_unobserved_launches(self):
        self.mock_xctest_launcher()
        interruption = self.interrupt_after_launch_request()
        self.stub("xcodebuild", interruption.replace("exit 143", "exit 65"))
        self.check_pending_launch("test", needs_runner=True, exit_code=65)

    def test_definite_open_rejection_releases_the_lock_after_cleanup(self):
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        wrapper.write_text("""
open -g -a "$NM_MAC_UI_APP" --args --uitesting
exit $?
""")
        self.stub("open", """
printf "Unable to find application named \047%s\047\n" "$NM_MAC_UI_APP" >&2
exit 1
""")
        self.stub("pgrep", "echo poll >> launch-polls; exit 1")
        mocks = self.root / "fast-poll.sh"
        mocks.write_text("sleep() { SECONDS=$((SECONDS + 1)); }\n")
        result = self.run_mode("test", BASH_ENV=str(mocks))
        self.assertEqual(result.returncode, 1, result.stdout)
        run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
        log, = (run / "logs").iterdir()
        self.assertIn("Verified a 20-second quiet window", log.read_text())
        self.assertGreaterEqual(len((self.root / "launch-polls").read_text().splitlines()), 4)
        self.assertFalse(Path(f"{self.lock}.in-flight").exists())
        self.assertFalse(Path(f"{self.lock}.blocked").exists())
        self.assertEqual(self.try_lock(), 0)

    def test_interrupted_hosted_unit_waits_for_the_host_or_blocks_with_the_lock(self):
        self.mock_xctest_launcher()
        result = self.run_mode("unit", f"{UNIT_PASS}\n{EXECUTE_SUCCEEDED}")
        self.assertEqual(result.returncode, 0, result.stdout)
        known_issue = UNIT_PASS.removesuffix(".") + " with 1 known issue."
        result = self.run_mode("unit", f"{known_issue}\n{EXECUTE_SUCCEEDED}")
        self.assertEqual(result.returncode, 0, result.stdout)
        failed_log = UNIT_PASS.replace("passed", "failed")
        result = self.run_mode("unit", f"{failed_log}\n{EXECUTE_FAILED}", status=65)
        self.assertEqual(result.returncode, 65, result.stdout)
        self.assertEqual(self.try_lock(), 0)
        self.check_pending_launch("unit")

    def test_interrupted_ui_restarts_quiet_window_after_a_late_relaunch(self):
        self.mock_xctest_launcher()
        for status in (0, 78):
            result = self.run_mode("test", f"{UI_PASS}\n{EXECUTE_SUCCEEDED}", status=status)
            self.assertEqual(result.returncode, status, result.stdout)
            self.assertEqual(self.try_lock(), 0)
        self.check_pending_launch("test", needs_runner=True, relaunch_poll=10)

    def test_interrupted_ui_restarts_quiet_window_after_an_early_relaunch(self):
        self.mock_xctest_launcher()
        self.check_pending_launch("test", needs_runner=True, relaunch_poll=5)

    def test_interrupted_xcode_banner_waits_even_with_an_ordinary_exit_code(self):
        self.mock_xctest_launcher()
        self.stub("xcodebuild", self.interrupt_after_launch_request().replace(
            "exit 143", "echo '** TEST EXECUTE INTERRUPTED **'; exit 65",
        ))
        self.check_pending_launch("test", needs_runner=True, exit_code=65, relaunch_poll=10)

    def test_apps_that_keep_opening_hold_the_lock(self):
        self.mock_xctest_launcher()
        self.stub("pgrep", "[[ -e launch-submitted ]] || exit 1\nset -- stopped-*; echo $((900200 + $#))")
        self.stub("ps", """
[[ "$2" == 9002* ]] || exec /bin/ps "$@"
[[ ! -e "stopped-$2" ]] || exit 1
echo "Mon Jan 1 00:00:00 2024 $NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS"
""")
        mocks = self.root / "endless-mocks.sh"
        mocks.write_text("""
kill() { if [[ "$*" == "-TERM 9002"* ]]; then touch "stopped-$2"; else builtin kill "$@"; fi; }
sleep() { SECONDS=$((SECONDS + 10)); }
""")
        (self.root / "stopped-0").touch()
        result = self.run_mode("test", BASH_ENV=str(mocks))
        self.assertEqual(result.returncode, 76, result.stdout)
        log, = self.root.glob("runs/*/logs/*.log")
        self.assertIn("did not reach a 20-second quiet window", log.read_text())
        self.assertGreater(len(list(self.root.glob("stopped-9002*"))), 5)
        self.assertEqual(self.try_lock(), 75)

    def test_completed_ui_outcomes_release_lock_without_promoting_skips(self):
        self.mock_xctest_launcher()
        for case, banner, command_status, expected_status, verdict in (
            (UI_PASS, "** TEST SUCCEEDED **", 0, 0, "passed"),
            (UI_PASS.replace("passed", "failed"), "** TEST FAILED **", 65, 65, "failed"),
            (UI_PASS.replace("passed", "failed"), EXECUTE_FAILED, 65, 65, "failed"),
            (UI_PASS.replace("passed", "skipped"), EXECUTE_SUCCEEDED, 0, 1, "skipped"),
            (f"Expected failure in Fixture: fixture issue\n{UI_PASS}", EXECUTE_SUCCEEDED, 0, 0, "passed"),
        ):
            with self.subTest(banner=banner, verdict=verdict):
                result = self.run_mode("test", f"{case}\n{banner}", command_status)
                self.assertEqual(result.returncode, expected_status, result.stdout)
                run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
                fields = (run / "results.tsv").read_text().split("\t")
                self.assertEqual(fields[3], f"{verdict} (0.100 seconds)")
                self.assertFalse(Path(f"{self.lock}.blocked").exists())
                self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                self.assertEqual(self.try_lock(), 0)

    def test_interrupted_execution_waits_for_quiet_despite_completion_text(self):
        self.mock_xctest_launcher()
        mocks = self.fast_ui_quiet_clock()
        result = self.run_mode("test", f"{UI_PASS}\n{EXECUTE_SUCCEEDED}", 143, BASH_ENV=str(mocks))
        self.assertEqual(result.returncode, 143, result.stdout)
        run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
        log, = (run / "logs").iterdir()
        self.assertIn("Verified a 20-second quiet window", log.read_text())
        self.assertFalse(Path(f"{self.lock}.blocked").exists())
        self.assertEqual(self.try_lock(), 0)

    def fast_ui_quiet_clock(self):
        mocks = self.root / "fast-ui-quiet-clock.sh"
        mocks.write_text("""
sleep() {
    if [[ "$1" == 0.5 ]]; then SECONDS=$((SECONDS + 1)); else /bin/sleep "$@"; fi
}
""")
        return mocks

    @staticmethod
    def interrupt_after_launch_request():
        return """
[[ -f "$MOCK_LAUNCH_RECEIPT" ]] || exit 99
touch launch-submitted
exit 143
"""

    def check_pending_launch(self, mode, needs_runner=False, exit_code=143, relaunch_poll=0):
        self.stub("pgrep", """
[[ -e launch-submitted ]] || exit 1
echo poll >> launch-polls
polls=$(wc -l < launch-polls)
if [[ "$MOCK_APP_APPEARS" == 1 && ! -e app-stopped ]] && ((polls >= 2)); then echo 900005; fi
if [[ "$MOCK_RUNNER_APPEARS" == 1 && ! -e runner-stopped ]] && ((polls >= 4)); then echo 900006; fi
if ((MOCK_RELAUNCH_POLL > 0 && polls >= MOCK_RELAUNCH_POLL)) && [[ ! -e replacement-stopped ]]; then
    echo 900007
fi
""")
        self.stub("ps", """
case "$2" in
    900005)
        [[ ! -e app-stopped ]] || exit 1
        executable="$NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS" ;;
    900006)
        [[ ! -e runner-stopped ]] || exit 1
        runner=NetMonitor-macOSUITests-Runner
        executable="${NM_MAC_UI_APP%/*}/$runner.app/Contents/MacOS/$runner" ;;
    900007)
        [[ ! -e replacement-stopped ]] || exit 1
        executable="$NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS" ;;
    *) exec /bin/ps "$@" ;;
esac
echo "Mon Jan 1 00:00:00 2024 $executable"
""")
        mocks = self.root / "launch-mocks.sh"
        mocks.write_text("""
kill() {
    case "$*" in
        "-TERM 900005") touch app-stopped ;;
        "-TERM 900006") touch runner-stopped ;;
        "-TERM 900007")
            local contender=0
            lockf -k -t 0 "$MOCK_PRIVATE_LOCK" /usr/bin/true 9>&- || contender=$?
            echo "$contender" > replacement-contender
            touch replacement-stopped ;;
        *) builtin kill "$@" ;;
    esac
}
sleep() { SECONDS=$((SECONDS + 1)); }
""")
        if relaunch_poll:
            scenarios = ((True, True, exit_code),)
        else:
            scenarios = ((True, needs_runner, exit_code), (needs_runner, False, exit_code))
        for app, runner, expected in scenarios:
            with self.subTest(app=app, runner=runner):
                for name in ("launch-submitted", "launch-polls", "app-stopped", "runner-stopped"):
                    (self.root / name).unlink(missing_ok=True)
                result = self.run_mode(
                    mode, MOCK_APP_APPEARS=str(int(app)), MOCK_RUNNER_APPEARS=str(int(runner)),
                    BASH_ENV=str(mocks), MOCK_RELAUNCH_POLL=str(relaunch_poll), MOCK_PRIVATE_LOCK=str(self.lock),
                )
                self.assertEqual(result.returncode, expected, result.stdout)
                scans = len((self.root / "launch-polls").read_text().splitlines())
                self.assertGreaterEqual(scans, 4)
                if relaunch_poll:
                    self.assertTrue((self.root / "replacement-stopped").exists())
                    self.assertEqual((self.root / "replacement-contender").read_text().strip(), "75")
                    self.assertGreaterEqual(scans, relaunch_poll + 20)
                self.assertEqual((self.root / "app-stopped").exists(), app)
                self.assertEqual((self.root / "runner-stopped").exists(), runner)
                self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                self.assertEqual(self.try_lock(), 0)

    def test_replacement_during_app_exit_wait_is_stopped_before_quiet(self):
        self.mock_xctest_launcher()
        self.stub("pgrep", """
[[ -e launch-submitted ]] || exit 1
if [[ -e replacement-appeared ]]; then
    [[ -e replacement-stopped ]] || echo 900008
else
    echo 900007
fi
""")
        self.stub("ps", """
case "$2" in
    900007)
        [[ ! -e replacement-appeared ]] || exit 1
        started='Mon Jan 1 00:00:00 2024' ;;
    900008)
        [[ ! -e replacement-stopped ]] || exit 1
        started='Mon Jan 1 00:00:01 2024' ;;
    *) exec /bin/ps "$@" ;;
esac
echo "$started $NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS"
""")
        mocks = self.root / "relaunch-mocks.sh"
        mocks.write_text("""
kill() {
    case "$*" in
        "-TERM 900007") touch first-signalled ;;
        "-TERM 900008") touch replacement-stopped ;;
        *) builtin kill "$@" ;;
    esac
}
sleep() {
    if [[ -e first-signalled && ! -e replacement-appeared ]]; then
        touch replacement-appeared
        SECONDS=$((SECONDS + 3))
    else
        SECONDS=$((SECONDS + 1))
    fi
}
""")
        result = self.run_mode("unit", BASH_ENV=str(mocks))
        self.assertEqual(result.returncode, 143, result.stdout)
        run = Path(result.stdout.splitlines()[0].removeprefix("Artifacts: "))
        log = (run / "logs/unit-1.log").read_text()
        self.assertTrue((self.root / "replacement-appeared").exists())
        self.assertIn("Closed the leftover test app (900007)", log)
        self.assertIn("Closed the leftover test app (900008)", log)
        self.assertIn("Verified a 20-second quiet window", log)
        self.assertFalse(Path(f"{self.lock}.in-flight").exists())
        self.assertFalse(Path(f"{self.lock}.blocked").exists())
        self.assertEqual(self.try_lock(), 0)

    def test_cleanup_stops_only_the_ui_runner_from_this_build(self):
        self.stub("pgrep", """
[[ "$1" == -f && "$2" == *UITests-Runner* ]] || exit 2
grep -q -- '-KILL' runner-signals || echo 900003
echo 900004
""")
        self.stub("ps", """
runner=NetMonitor-macOSUITests-Runner
if [[ "$2" == 900003 ]]; then
    grep -q -- '-KILL' runner-signals && exit 1
    echo "Mon Jan 1 00:00:00 2024 $MOCK_PRODUCTS/Debug/$runner.app/Contents/MacOS/$runner"
else
    echo "Mon Jan 1 00:00:00 2024 /tmp/other-build/$runner.app/Contents/MacOS/$runner"
fi
""")
        mocks = self.root / "runner-cleanup.sh"
        mocks.write_text("""
kill() {
    case "${@: -1}" in
        900003|900004) echo "$*" >> runner-signals ;;
        *) builtin kill "$@" ;;
    esac
}
sleep() { SECONDS=$((SECONDS + 1)); /bin/sleep 0.02; }
""")
        signals = self.root / "runner-signals"
        signals.touch()
        result = self.run_mode("test", status=137, BASH_ENV=str(mocks), MOCK_PRODUCTS=str(self.products.resolve()))
        self.assertEqual(result.returncode, 137, result.stdout)
        self.assertEqual(signals.read_text().splitlines(), ["-TERM 900003", "-KILL 900003"])
        self.assertFalse(Path(f"{self.lock}.blocked").exists())
        self.assertFalse(Path(f"{self.lock}.in-flight").exists())

    def test_missing_capture_switch_refuses_to_start_the_wrapper(self):
        run_file = self.products / "no-capture.xctestrun"
        contents = plistlib.loads(run_file.read_bytes())
        contents["NetMonitor-macOSUITests"]["CommandLineArguments"] = []
        run_file.write_bytes(plistlib.dumps(contents))
        result = self.run_mode("test", UI_PASS)
        self.assertEqual(result.returncode, 76, result.stdout)
        self.assertFalse((self.root / "wrapper-calls").exists())

    def test_failed_tsv_write_fails_the_invocation_in_both_modes(self):
        self.stub("tee", """
if [[ "$2" == */results.tsv ]]; then
    cat
    exit 1
fi
exec /usr/bin/tee "$@"
""")
        for mode, passing_log in (("test", UI_PASS), ("unit", UNIT_PASS)):
            for status in (0, 78):
                with self.subTest(mode=mode, status=status):
                    result = self.run_mode(mode, passing_log, status)
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn("ARTIFACT FAILURE: could not write", result.stderr)
                    self.assertEqual(len((self.root / "wrapper-calls").read_text().splitlines()), 1)

    def mock_rebuild(self):
        self.stub("xcrun", '[[ "$*" == *" -o window-check" ]]')
        self.stub("xcodebuild", 'touch ../dd/Build/Products/NetMonitor-macOS_Mock.xctestrun')
        (self.root / "source/scripts/mac-ui/check-internal-space.sh").write_text("exit 0\n")
        shutil.copyfile(self.root / "prepare-run-file.py", self.root / "verify-run-file.py")
        for run_file in self.products.glob("no-capture*.xctestrun"):
            shutil.copyfile(run_file, self.root / f"fixture-{run_file.name}")
        (self.root / "prepare-run-file.py").write_text("""
from pathlib import Path
import os
import runpy
import sys
import time

if sys.argv[1] == "--verify":
    runpy.run_path("verify-run-file.py", run_name="__main__")
    sys.exit(0)

if sys.argv[3] == "NetMonitor-macOSTests":
    Path("unit-publication-started").touch()
    deadline = time.monotonic() + 5
    while not Path("finish-publication").exists():
        if time.monotonic() > deadline:
            sys.exit(99)
        time.sleep(0.02)
    if os.environ.get("MOCK_INVALID_PUBLICATION") == "1":
        sys.exit(1)
output = Path(sys.argv[2])
output.write_bytes(Path(f"fixture-{output.name}").read_bytes())
""")

    def test_term_resistant_build_stages_release_the_lock(self):
        self.mock_rebuild()
        self.stub("timeout", """
[[ "$1" == -k && "$2" == 15 ]] || exit 99
exec /usr/bin/timeout -k 0.25 0.25 "${@:4}"
""")
        resistant = 'trap "" TERM; touch "$MOCK_STARTED"; exec /bin/sleep 30'
        for command in ("xcrun", "xcodebuild"):
            with self.subTest(command=command):
                self.mock_rebuild()
                self.stub(command, resistant)
                marker = self.root / f"{command}-started"
                build = self.start_mode("build", MOCK_STARTED=str(marker))
                self.assertIn(build.wait(timeout=5), (124, 137))
                self.assertTrue(marker.exists())
                self.assertFalse(self.ready.exists())
                self.assertEqual(self.try_lock(), 0)

    def test_build_lock_outlives_timeout_parent_with_term_resistant_child(self):
        self.mock_rebuild()
        self.stub("timeout", """
if [[ "$3" == 1500 ]]; then
    echo "$$" > "$MOCK_TIMEOUT_PID"
    exec /usr/bin/timeout -k 5 0.5 "${@:4}"
fi
exec /usr/bin/timeout "$@"
""")
        self.stub("xcodebuild", """
trap 'exit 0' TERM
/bin/bash -c 'trap "" TERM; echo "$$" > "$MOCK_COMPILER_PID.tmp"; mv "$MOCK_COMPILER_PID.tmp" "$MOCK_COMPILER_PID"; exec /bin/sleep 30' &
wait "$!"
""")
        timeout_pid = self.root / "timeout.pid"
        compiler_pid = self.root / "compiler.pid"
        build = self.start_mode(
            "build", MOCK_TIMEOUT_PID=str(timeout_pid), MOCK_COMPILER_PID=str(compiler_pid)
        )
        self.wait_for_file("compiler.pid")
        compiler = int(compiler_pid.read_text())
        supervisor = int(timeout_pid.read_text())
        # Wait for the timeout program itself to exit, before attempting to take the lock.
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            try:
                os.kill(supervisor, 0)
            except ProcessLookupError:
                break
            time.sleep(0.02)
        else:
            self.fail("timeout did not exit when its direct child exited on TERM")
        os.kill(compiler, 0)
        self.assertEqual(self.try_lock(), 75)
        self.assertEqual(build.wait(timeout=6), 124)
        with self.assertRaises(ProcessLookupError):
            os.kill(compiler, 0)
        self.assertFalse(self.ready.exists())
        self.assertEqual(self.try_lock(), 0)

    def test_test_stages_allow_graceful_timeout_before_escalating(self):
        self.stub("timeout", """
if [[ "$3" == 15 ]]; then exec /usr/bin/timeout "$@"; fi
[[ "$1" == -k && "$2" == 25 && ( "$3" == 420 || "$3" == 1800 ) ]] || exit 99
exec /usr/bin/timeout "$@"
""")
        self.assertEqual(self.run_mode("test", UI_PASS).returncode, 0)
        self.assertEqual(self.run_mode("unit", UNIT_PASS).returncode, 0)

    def test_hung_window_probe_stops_active_xctest(self):
        self.check_hung_probe("window")

    def test_hung_foreground_probe_stops_active_xctest(self):
        self.check_hung_probe("foreground")

    def check_hung_probe(self, probe):
        guards = self.root / "source/scripts/mac-ui"
        shutil.copyfile(SCRIPTS / "with-unlocked-console.sh", guards / "with-unlocked-console.sh")
        (guards / "check-internal-space.sh").write_text("exit 0\n")
        self.stub("ioreg", "echo fixture")
        self.stub("plutil", """
if [[ "$1" == -p ]]; then
    cat >/dev/null
    echo '"kCGSSessionOnConsoleKey" => true'
elif [[ "$2" == CFBundleIdentifier ]]; then
    echo com.netmonitor.NetMonitor.xcuitest
else
    echo true
fi
""")
        hang = """
while [[ ! -e xctest.pid ]]; do sleep 0.02; done
echo "$$" > probe.pid
exec /bin/sleep 30
"""
        self.stub("lsappinfo", """
if [[ "$1" == info ]]; then
    echo probe >> front-probes
    if [[ "$MOCK_HANG" == foreground ]] && (($(wc -l < front-probes) >= 3)); then
""" + hang + """
    fi
fi
echo com.example.fixture
""")
        (self.root / "window-check").write_text("""
#!/bin/bash
if [[ "$MOCK_HANG" == window && "$*" == *--xcodebuild-active* ]]; then
""" + hang + """
fi
exit 0
""".lstrip())
        self.stub("xcodebuild", """
echo "$$" > xctest.pid.tmp
mv xctest.pid.tmp xctest.pid
exec /bin/sleep 30
""")
        process = self.start_mode("unit", MOCK_HANG=probe)
        self.wait_for_file("probe.pid")
        self.assertEqual(self.try_lock(), 75)
        self.assertEqual(process.wait(timeout=15), 76)
        log, = self.root.glob("runs/*/logs/unit-1.log")
        self.assertIn("BLOCKED: console or window probe timed out", log.read_text())
        self.assertIn("STOPPED: the command was running", log.read_text())
        for name in ("probe.pid", "xctest.pid"):
            with self.assertRaises(ProcessLookupError):
                os.kill(int((self.root / name).read_text()), 0)
        self.assertIn("Verified a 20-second quiet window", log.read_text())
        self.assertEqual(self.try_lock(), 0)

    def test_timeout_kills_unresponsive_wrapper_and_separate_xctest_group(self):
        self.stub("timeout", """
if [[ "$3" == 15 ]]; then exec /usr/bin/timeout "$@"; fi
[[ "$1" == -k && "$2" == 25 ]] || exit 99
echo "$$" > test-supervisor.pid
exec /usr/bin/timeout -k 0.25 2 "${@:4}"
""")
        self.stub("xcodebuild", """
trap "" TERM
echo "$$" > xctest.pid.tmp
mv xctest.pid.tmp xctest.pid
exec /bin/sleep 20
""")
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        wrapper.write_text("""
trap "" TERM
set -m
"$@" &
wait "$!"
""")
        run = self.start_mode("test", BASH_ENV=str(self.fast_ui_quiet_clock()))
        self.wait_for_file("xctest.pid")
        xctest = int((self.root / "xctest.pid").read_text())
        supervisor = int((self.root / "test-supervisor.pid").read_text())
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            try:
                os.kill(supervisor, 0)
            except ProcessLookupError:
                break
            time.sleep(0.02)
        else:
            self.fail("timeout did not force-stop the unresponsive wrapper")
        os.kill(xctest, 0)
        self.assertEqual(self.try_lock(), 75)
        self.assertIn(run.wait(timeout=12), (124, 137))
        with self.assertRaises(ProcessLookupError):
            os.kill(xctest, 0)
        log, = (self.root / "runs").glob("*/logs/*.log")
        self.assertIn("XCTest process group", log.read_text())
        self.assertIn("Verified a 20-second quiet window", log.read_text())
        self.assertEqual(self.try_lock(), 0)

    def test_detached_supervisor_keeps_lock_after_runner_is_force_killed(self):
        self.stub("xcodebuild", """
echo "$$" > xctest.pid.tmp
mv xctest.pid.tmp xctest.pid
exec /bin/sleep 20
""")
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        wrapper.write_text("""
set -m
"$@" &
wait "$!"
""")
        run = self.start_mode("test", BASH_ENV=str(self.fast_ui_quiet_clock()))
        self.wait_for_file("xctest.pid")
        xctest = int((self.root / "xctest.pid").read_text())
        marker = Path(f"{self.lock}.in-flight")
        try:
            self.assertTrue(marker.is_dir())
            self.assertEqual(self.try_lock(), 75)
            run.kill()
            self.assertEqual(run.wait(timeout=5), -signal.SIGKILL)
            os.kill(xctest, 0)
            contender = subprocess.run(
                ["lockf", "-k", "-t", "1", self.lock, "/usr/bin/true"], capture_output=True, timeout=3
            )
            self.assertEqual(contender.returncode, 75)
            self.assertTrue(marker.is_dir())
        finally:
            try:
                os.killpg(os.getpgid(xctest), signal.SIGKILL)
            except ProcessLookupError:
                pass
        subprocess.run(["lockf", "-k", "-t", "5", self.lock, "/usr/bin/true"], check=True)
        self.assertFalse(marker.exists())
        self.assertFalse(Path(f"{self.lock}.blocked").exists())

    def test_pgrep_error_leaves_markers_but_no_match_clears_in_flight(self):
        marker = Path(f"{self.lock}.in-flight")
        blocked = Path(f"{self.lock}.blocked")
        self.stub("pgrep", "exit 2")
        failed = self.run_mode("test", UI_PASS)
        self.assertEqual(failed.returncode, 76, failed.stdout)
        run = Path(failed.stdout.splitlines()[0].removeprefix("Artifacts: "))
        log, = (run / "logs").iterdir()
        self.assertIn("pgrep could not check for leftover test apps (exit 2)", log.read_text())
        self.assertTrue(marker.is_dir())
        self.assertTrue(blocked.is_dir())
        self.assertEqual(self.try_lock(), 75)
        self.release_fixture_supervisor()
        subprocess.run(["lockf", "-k", "-t", "0", self.lock, "/bin/rmdir", marker, blocked], check=True)
        for checks in ("exit 1", "[[ -e failed-once ]] && exit 1; touch failed-once; exit 2"):
            self.stub("pgrep", checks)
            self.assertEqual(self.run_mode("test", UI_PASS).returncode, 0)
            self.assertFalse(marker.exists())
            self.assertFalse(blocked.exists())

    def test_unverified_candidate_pid_blocks_the_host(self):
        self.stub("pgrep", "echo 900001")
        self.stub("ps", "exit 2")
        failed = self.run_mode("test", UI_PASS)
        self.assertEqual(failed.returncode, 76, failed.stdout)
        run = Path(failed.stdout.splitlines()[0].removeprefix("Artifacts: "))
        log, = (run / "logs").iterdir()
        self.assertIn("could not verify candidate test app", log.read_text())
        self.assertTrue(Path(f"{self.lock}.in-flight").is_dir())
        self.assertTrue(Path(f"{self.lock}.blocked").is_dir())
        self.assertEqual(self.try_lock(), 75)

    def test_pid_that_exits_between_pgrep_and_ps_is_clean(self):
        self.stub("pgrep", """
if [[ -e pgrep-called ]]; then exit 1; fi
touch pgrep-called
echo 900001
""")
        self.stub("ps", "exit 2")
        result = self.run_mode("test", UI_PASS)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse(Path(f"{self.lock}.blocked").exists())
        self.assertFalse(Path(f"{self.lock}.in-flight").exists())

    def test_app_that_starts_during_the_store_check_is_closed_and_restarts_the_quiet_window(self):
        self.mock_xctest_launcher()
        self.stub("python3", """
if [[ "$2" == - && "$3" == */"Application Support" ]]; then echo snapshot >> snapshots; fi
exec "$MOCK_PYTHON" "$@"
""")
        # 900007 is gone before ps can look at it. 900008 stays until it is stopped.
        self.stub("pgrep", """
echo scan >> scans
[[ $(wc -l < snapshots) -ge 2 && ! -e replacement-stopped ]] || exit 1
[[ -e late-scan ]] || wc -l < scans > late-scan
if [[ -e replacement-appeared || "$MOCK_VANISHES" == 0 ]]; then echo 900008; else echo 900007; fi
""")
        self.stub("ps", """
case "$2" in
    900007) touch replacement-appeared; exit 1 ;;
    900008)
        [[ ! -e replacement-stopped ]] || exit 1
        echo "Mon Jan 1 00:00:01 2024 $NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS" ;;
    *) exec /bin/ps "$@" ;;
esac
""")
        mocks = self.root / "late-mocks.sh"
        mocks.write_text("""
kill() { if [[ "$*" == "-TERM 900008" ]]; then touch replacement-stopped; else builtin kill "$@"; fi; }
sleep() { if [[ "$1" == 0.5 ]]; then SECONDS=$((SECONDS + 1)); else /bin/sleep "$@"; fi; }
""")
        for mode, passed, vanishes in (("test", UI_PASS, 0), ("unit", UNIT_PASS, 1)):
            with self.subTest(mode=mode):
                for name in ("snapshots", "scans", "late-scan", "replacement-appeared", "replacement-stopped"):
                    (self.root / name).unlink(missing_ok=True)
                (self.root / "snapshots").touch()
                result = self.run_mode(
                    mode, f"{passed}\n{EXECUTE_SUCCEEDED}", MOCK_PYTHON=sys.executable,
                    MOCK_VANISHES=str(vanishes), BASH_ENV=str(mocks),
                )
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertTrue((self.root / "replacement-stopped").exists())
                self.assertEqual(len((self.root / "snapshots").read_text().splitlines()), 3)
                scans = len((self.root / "scans").read_text().splitlines())
                self.assertGreaterEqual(scans, int((self.root / "late-scan").read_text()) + 20)
                self.assertFalse(Path(f"{self.lock}.blocked").exists())
                self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                self.assertEqual(self.try_lock(), 0)

    def test_undrained_supervisor_group_still_closes_the_app_and_compares_the_store(self):
        self.stub("pgrep", "[[ -e wrapper-calls && ! -e app-stopped ]] || exit 1; echo 900001")
        self.stub("ps", """
[[ "$2" == 900001 ]] || exec /bin/ps "$@"
[[ ! -e app-stopped ]] || exit 1
echo "Mon Jan 1 00:00:00 2024 $NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS"
""")
        mocks = self.root / "stuck-supervisor.sh"
        mocks.write_text("""
kill() {
    case "$*" in
        "-TERM 900001") touch app-stopped ;;
        "-0 -- -"*) [[ -e wrapper-calls && ! -e supervisor-gone ]] ;;
        "-TERM -- -"*|"-KILL -- -"*) return 1 ;;
        *) builtin kill "$@" ;;
    esac
}
sleep() { SECONDS=$((SECONDS + 1)); /bin/sleep 0.02; }
""")
        result = self.run_mode("test", UI_PASS, BASH_ENV=str(mocks))
        (self.root / "supervisor-gone").touch()
        self.assertEqual(result.returncode, 76, result.stdout)
        log, = self.root.glob("runs/*/logs/*.log")
        self.assertIn("BLOCKED: Test supervisor process group", log.read_text())
        self.assertIn("Closed the leftover test app (900001)", log.read_text())
        self.assertNotIn("real store changed", log.read_text())
        self.assertEqual(self.try_lock(), 75)

    def test_drained_xctest_group_requires_quiet_for_pass_and_exit_65(self):
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        wrapper.write_text("""
printf '900009\n' > "$5/group"
printf '%s\n' "$MOCK_LOG"
exit "$MOCK_EXIT"
""")
        mocks = self.root / "drained-group.sh"
        mocks.write_text("""
kill() {
    if [[ "${@: -1}" != -900009 ]]; then builtin kill "$@"; return; fi
    case "$1" in
        -0) [[ ! -e group-drained ]] ;;
        -TERM) touch group-drained ;;
        *) return 1 ;;
    esac
}
sleep() {
    if [[ "$1" == 0.5 ]]; then
        local contender=0
        lockf -k -t 0 "$MOCK_PRIVATE_LOCK" /usr/bin/true 9>&- || contender=$?
        echo "$contender" >> quiet-contenders
        SECONDS=$((SECONDS + 1))
    else
        /bin/sleep "$@"
    fi
}
""")
        for status, expected in ((0, 76), (65, 65)):
            with self.subTest(status=status):
                for name in ("group-drained", "quiet-contenders"):
                    (self.root / name).unlink(missing_ok=True)
                result = self.run_mode(
                    "test", UI_PASS, status=status, BASH_ENV=str(mocks), MOCK_PRIVATE_LOCK=str(self.lock),
                )
                self.assertEqual(result.returncode, expected, result.stdout)
                self.assertTrue((self.root / "group-drained").exists())
                self.assertFalse(Path(f"{self.lock}.in-flight").exists())
                self.assertFalse(Path(f"{self.lock}.blocked").exists())
                contenders = (self.root / "quiet-contenders").read_text().splitlines()
                self.assertGreaterEqual(len(contenders), 20)
                self.assertEqual(set(contenders), {"75"})
                self.assertEqual(self.try_lock(), 0)

    def test_unclean_xctest_group_blocks_later_builds_and_tests(self):
        wrapper = self.root / "source/scripts/mac-ui/with-unlocked-console.sh"
        normal_wrapper = wrapper.read_text()
        wrapper.write_text("""
printf '900009\n' > "$5/group"
exit 0
""")
        mocks = self.root / "stuck-group.sh"
        mocks.write_text("""
kill() {
    if [[ "${@: -1}" != -900009 ]]; then builtin kill "$@"; return; fi
    case "$1" in
        -0) [[ ! -e fixture-group-gone ]] ;;
        *) printf '%s\n' "$*" >> group-signals; return 1 ;;
    esac
}
sleep() { SECONDS=$((SECONDS + 1)); /bin/sleep 0.02; }
""")
        self.stub("mkdir", """
if [[ "$1" == "$MOCK_FIXTURE_LOCK.blocked" ]]; then
    /usr/bin/lockf -k -t 0 "$MOCK_FIXTURE_LOCK" /usr/bin/true
    [[ $? == 75 ]] || exit 99
    touch marker-written-under-lock
fi
exec /bin/mkdir "$@"
""")
        try:
            failed = self.run_mode("test", BASH_ENV=str(mocks), MOCK_FIXTURE_LOCK=str(self.lock))
            marker = Path(f"{self.lock}.blocked")
            self.assertEqual(failed.returncode, 76, failed.stdout)
            self.assertEqual((self.root / "group-signals").read_text().splitlines(), ["-TERM -- -900009", "-KILL -- -900009"])
            self.assertTrue(marker.is_dir())
            self.assertTrue((self.root / "marker-written-under-lock").exists())
            self.assertEqual(self.try_lock(), 75)
            hold, = self.root.glob("runs/*/*.holding-lock")
            hold.with_suffix(".release-lock").touch()
            self.assertEqual(self.try_lock(), 75)  # The known group still prevents release.
        finally:
            (self.root / "fixture-group-gone").touch()
        self.release_fixture_supervisor()

        wrapper.write_text(normal_wrapper)
        for mode in ("build", "test", "unit"):
            with self.subTest(mode=mode):
                refused = self.run_mode(mode)
                self.assertEqual(refused.returncode, 76, refused.stdout)
                self.assertFalse((self.root / "wrapper-calls").exists())
                self.assertTrue(marker.is_dir())

        # Clearing only the cleanup-failed marker still leaves the unfinished run blocked.
        subprocess.run(["lockf", "-k", "-t", "0", self.lock, "/bin/rmdir", marker], check=True)
        self.assertEqual(self.run_mode("test", UI_PASS).returncode, 76)
        in_flight = Path(f"{self.lock}.in-flight")
        subprocess.run(["lockf", "-k", "-t", "0", self.lock, "/bin/rmdir", in_flight], check=True)
        self.assertEqual(self.run_mode("test", UI_PASS).returncode, 0)

    def test_lock_retries_when_a_path_form_owner_replaces_the_inode(self):
        self.stub("lockf", """
if mkdir first-lock-attempt 2>/dev/null; then
    touch opened-old-inode
    /usr/bin/lockf "$@" || exit $?
    deadline=$((SECONDS + 5))
    until [[ -e replacement-held ]] || ((SECONDS >= deadline)); do sleep 0.02; done
    [[ -e replacement-held ]]
else
    touch opened-new-inode
    exec /usr/bin/lockf "$@"
fi
""")
        holder = 'touch "$1"; until [[ -e "$2" ]] || ((SECONDS >= 5)); do sleep 0.02; done'
        with subprocess.Popen(
            ["/usr/bin/lockf", "-t", "0", self.lock, "/bin/bash", "-c", holder, "_",
             self.root / "original-held", self.root / "release-original"]
        ) as original:
            self.wait_for_file("original-held")
            waiting_test = self.start_mode("test", log=UI_PASS)
            self.wait_for_file("opened-old-inode")
            (self.root / "release-original").touch()
            self.assertEqual(original.wait(timeout=5), 0)
        self.assertFalse(self.lock.exists())
        with subprocess.Popen(
            ["/usr/bin/lockf", "-k", "-t", "0", self.lock, "/bin/bash", "-c", holder, "_",
             self.root / "replacement-held", self.root / "release-replacement"]
        ) as replacement:
            try:
                self.wait_for_file("replacement-held")
                self.wait_for_file("opened-new-inode")
                self.assertFalse((self.root / "wrapper-calls").exists())
            finally:
                (self.root / "release-replacement").touch()
        self.assertEqual(waiting_test.wait(timeout=5), 0)
        self.assertTrue((self.root / "wrapper-calls").exists())

    def test_build_pins_xcodebuild_from_relative_path_before_changing_directory(self):
        self.mock_rebuild()
        (self.root / "finish-publication").touch()
        result = self.run_mode("build", PATH=f"bin:{os.environ['PATH']}")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("BUILD OK", result.stdout)
        self.assertTrue(self.ready.exists())

    def test_rebuild_replaces_the_previous_sdk_run_file(self):
        self.mock_rebuild()
        stale = self.products / "NetMonitor-macOS_OldSDK.xctestrun"
        unrelated = self.products / "OtherScheme_OldSDK.xctestrun"
        stale.touch()
        unrelated.touch()
        (self.root / "finish-publication").touch()
        build = self.start_mode("build")
        self.assertEqual(build.wait(timeout=5), 0)
        self.assertFalse(stale.exists())
        self.assertTrue(unrelated.exists())
        self.assertTrue((self.products / "NetMonitor-macOS_Mock.xctestrun").exists())
        self.assertTrue(self.ready.exists())
        self.assertEqual(self.run_mode("unit", UNIT_PASS).returncode, 0)

    def test_rebuild_holds_lock_until_both_run_files_are_published(self):
        self.mock_rebuild()
        build = self.start_mode("build")
        self.wait_for_file("unit-publication-started")
        self.assertEqual(self.try_lock(), 75)
        self.assertFalse(self.ready.exists())
        queued_test = self.start_mode("unit", log=UNIT_PASS)
        self.assertFalse((self.root / "wrapper-calls").exists())
        (self.root / "finish-publication").touch()
        self.assertEqual(build.wait(timeout=5), 0)
        self.assertEqual(queued_test.wait(timeout=5), 0)
        self.assertTrue(self.ready.exists())

    def test_build_refuses_publication_if_either_test_product_is_missing(self):
        self.mock_rebuild()
        (self.root / "finish-publication").touch()
        for host, target in (
            ("NetMonitor-macOSUITests-Runner", "NetMonitor-macOSUITests"),
            ("NetMonitor-macOS", "NetMonitor-macOSTests"),
        ):
            with self.subTest(target=target):
                bundle = self.products / f"Debug/{host}.app/Contents/PlugIns/{target}.xctest"
                hidden_bundle = bundle.with_suffix(".hidden")
                bundle.rename(hidden_bundle)
                try:
                    result = self.run_mode("build")
                    self.assertEqual(result.returncode, 76, result.stdout)
                    self.assertIn("test host or bundle is missing", result.stdout)
                    self.assertNotIn("BUILD OK", result.stdout)
                    self.assertFalse(self.ready.exists())
                    self.assertEqual(self.try_lock(), 0)
                finally:
                    hidden_bundle.rename(bundle)

    def test_failed_publication_leaves_stale_run_files_unusable(self):
        self.mock_rebuild()
        (self.root / "finish-publication").touch()
        build = self.start_mode("build", MOCK_INVALID_PUBLICATION="1")
        self.assertEqual(build.wait(timeout=5), 76)
        self.assertFalse(self.ready.exists())
        self.assertEqual(self.run_mode("test", UI_PASS).returncode, 76)
        self.assertFalse((self.root / "wrapper-calls").exists())

    def test_detached_supervisor_keeps_build_lock_after_runner_is_force_killed(self):
        self.mock_rebuild()
        self.stub("xcodebuild", """
touch ../build-running
deadline=$((SECONDS + 10))
until [[ -f ../finish-build ]]; do
    ((SECONDS < deadline)) || exit 99
    sleep 0.02
done
touch ../dd/Build/Products/NetMonitor-macOS_Mock.xctestrun
""")
        (self.root / "finish-publication").touch()
        build = self.start_mode("build")
        try:
            self.wait_for_file("build-running")
            build.kill()
            self.assertEqual(build.wait(timeout=5), -signal.SIGKILL)
            contender = subprocess.run(
                ["lockf", "-k", "-t", "1", self.lock, "/usr/bin/true"], capture_output=True, timeout=3
            )
            self.assertEqual(contender.returncode, 75)
            self.assertFalse(self.ready.exists())
        finally:
            (self.root / "finish-build").touch()
        subprocess.run(["lockf", "-k", "-t", "5", self.lock, "/usr/bin/true"], check=True, timeout=7)
        self.assertTrue(self.ready.exists())
        self.assertTrue((self.products / "NetMonitor-macOS_Mock.xctestrun").exists())

    def test_waiting_test_checks_build_signature_after_acquiring_lock(self):
        self.mock_rebuild()
        build = self.start_mode("build")
        self.wait_for_file("unit-publication-started")
        queued_test = self.start_mode("test", log=UI_PASS)
        # Change the fixture state after build validation, while the second run file is pending.
        (self.root / "bad-signature").touch()
        (self.root / "finish-publication").touch()
        self.assertEqual(build.wait(timeout=5), 0)
        self.assertEqual(queued_test.wait(timeout=5), 76)
        self.assertFalse((self.root / "wrapper-calls").exists())


if __name__ == "__main__":
    unittest.main()
