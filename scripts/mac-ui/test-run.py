"""Exercise run.sh without running Xcode, opening windows, or using the real store."""

import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parent
UI_PASS = "Test Case '-[NetMonitor_macOSUITests.ExampleTests testExample]' passed (0.100 seconds)"
UNIT_PASS = "Test run with 1 test in 1 suite passed after 0.100 seconds."
CRASH = "Restarting after unexpected exit, crash, or test timeout"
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
        runner = (SCRIPTS / "run.sh").read_text().replace("/tmp/nm-node-test.lock", str(self.lock))
        (self.root / "run.sh").write_text(runner)
        self.stub("pgrep", "exit 1")
        self.stub("codesign", '''
case "$1" in
    --verify) exit 0 ;;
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
        (guard / "mac-window-preflight.swift").write_text("// NM_MAC_HOSTED_UNIT\n")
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
    trap stop TERM INT
    touch running
    deadline=$((SECONDS + 10))
    until ((SECONDS >= deadline)); do sleep 0.02; done
fi
printf '%s\\n' "$MOCK_LOG"
exit "$MOCK_EXIT"
''')
        ci = guard.parent / "ci"
        ci.mkdir()
        shutil.copyfile(SCRIPTS.parent / "ci/check-test-log.sh", ci / "check-test-log.sh")

    def stub(self, name, code):
        command = self.bin / name
        command.write_text("#!/bin/bash\n" + code + "\n")
        command.chmod(0o755)

    def mode_command(self, mode):
        command = ["/bin/bash", self.root / "run.sh", mode]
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
            **overrides,
        }

    def run_mode(self, mode, log="", status=0):
        (self.root / "wrapper-calls").unlink(missing_ok=True)
        return subprocess.run(
            self.mode_command(mode),
            env=self.mode_env(log, status),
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

    def wait_for_file(self, name):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if (self.root / name).exists():
                return
            time.sleep(0.02)
        self.fail(f"timed out waiting for {name}")

    def try_lock(self):
        return subprocess.run(
            ["lockf", "-k", "-t", "0", self.lock, "/usr/bin/true"],
            capture_output=True,
            timeout=5,
        ).returncode

    def test_unit_requires_a_clean_completed_run(self):
        for log, expected in ((UNIT_PASS, 0), ("", 1), (f"{UNIT_PASS}\n{CRASH}", 1)):
            with self.subTest(log=log):
                result = self.run_mode("unit", log)
                self.assertEqual(result.returncode, expected, result.stdout)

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

    def test_guard_status_is_preserved_in_both_modes(self):
        for mode in ("unit", "test"):
            for status, attempts in ((75, 1), (78, 2), (79, 1)):
                with self.subTest(mode=mode, status=status):
                    result = self.run_mode(mode, status=status)
                    self.assertEqual(result.returncode, status, result.stdout)
                    self.assertEqual(len((self.root / "wrapper-calls").read_text().splitlines()), attempts)

    def test_missing_and_empty_store_folders_allow_the_runner(self):
        self.assertEqual(self.run_mode("unit", UNIT_PASS).returncode, 0)
        self.store.mkdir(parents=True)
        self.assertEqual(self.run_mode("unit", UNIT_PASS).returncode, 0)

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

    def test_term_and_int_keep_the_lock_until_test_cleanup_finishes(self):
        for sig, status in ((signal.SIGTERM, 143), (signal.SIGINT, 130)):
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


if __name__ == "__main__":
    unittest.main()
