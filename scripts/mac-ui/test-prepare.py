"""Check selected capture code and folder reservation against a mock remote filesystem."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent


class PrepareTests(unittest.TestCase):
    def test_archived_safety_checks_and_concurrent_folder_reservation(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            archive = root / "archive"
            archive.mkdir()
            (archive / "project.yml").write_text(
                '  NetMonitor-macOS:\n    type: application\n    platform: macOS\n    deploymentTarget: "15.0"\n'
                '        PRODUCT_BUNDLE_IDENTIFIER: com.netmonitor.NetMonitor\n'
                '        keychain-access-groups:\n          - $(AppIdentifierPrefix)com.netmonitor.NetMonitor\n'
                '  NetMonitor-macOSUITests:\n    type: bundle.ui-testing\n'
                '    sources:\n      - path: Tests/NetMonitor-macOSUITests\n'
            )
            helper = archive / "Tests/NetMonitor-macOSUITests/MacOSUITestCase.swift"
            helper.parent.mkdir(parents=True)
            guard_dir = archive / "scripts/mac-ui"
            guard_dir.mkdir(parents=True)
            reverted_guards = {
                "mac-window-preflight.swift": "// Reverted Notification Center guard\n",
                "with-unlocked-console.sh": "# Reverted console wrapper\n",
            }
            for name, contents in reverted_guards.items():
                (guard_dir / name).write_text(contents)
            window_only = r'''
// Documentation can mention app.screenshot().
let capture = Process()
capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
capture.arguments = ["-x", "-o", "-l\(windowID)", file.path]
try capture.run()
'''
            local_home = root / "local"
            local_home.mkdir()
            remote_home = root / "remote"
            remote_home.mkdir()
            stubs = {
                "git": '''
case "$3" in
    rev-parse)
        if [[ "$4" == --verify ]]; then echo "${5%%^*}"; else echo mock-repo; fi ;;
    branch) echo origin/main ;;
    archive) exec tar -cf - -C "$FIXTURE_ARCHIVE" project.yml Tests scripts ;;
    fetch) ;;
    *) exit 99 ;;
esac
''',
                "xcodegen": '''
project=NetMonitor-2.0.xcodeproj
mkdir -p "$project/xcshareddata/xcschemes" NetMonitor-macOS/Resources
printf '%s\\n' 'PRODUCT_BUNDLE_IDENTIFIER = com.netmonitor.NetMonitor.xcuitest;' \
    'PRODUCT_BUNDLE_IDENTIFIER = com.netmonitor.NetMonitor.xcuitest;' > "$project/project.pbxproj"
touch "$project/xcshareddata/xcschemes/NetMonitor-macOS.xcscheme" NetMonitor-macOS/Resources/NetMonitor-macOS.entitlements
''',
                "ssh": 'HOME="$FIXTURE_REMOTE" exec /bin/bash -c "${@: -1}"',
                "rsync": '''
set -e
source="${@: -2:1}"
dest="${@: -1}"
dest="$FIXTURE_REMOTE/${dest#*:}"
if [[ "$source" == */ ]]; then
    cp -R "$source." "$dest"
else
    if [[ "$source" == */run.sh ]]; then
        [[ -f "$dest/source/SOURCE_SHA" && -f "$dest/prepare-run-file.py" && -f "$dest/check-test-log.sh" ]]
    fi
    cp "$source" "$dest"
fi
''',
            }
            for command, code in stubs.items():
                stub = bin_dir / command
                stub.write_text("#!/bin/bash\n" + code + "\n")
                stub.chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "HOME": str(local_home),
                "FIXTURE_ARCHIVE": str(archive),
                "FIXTURE_REMOTE": str(remote_home),
            }
            command = ["/bin/bash", SCRIPTS / "prepare.sh", "deadbeef", "same-name"]
            for contents in (
                "let screenshot = app.screenshot()\n",
                window_only + "let screenshot = XCUIScreen.main.screenshot()\n",
                window_only.replace(r'"-l\(windowID)", ', ""),
            ):
                with self.subTest(helper=contents):
                    helper.write_text(contents)
                    refused = subprocess.run(
                        [*command[:2], "badc0ffee", command[3]], env=env, capture_output=True, timeout=10
                    )
                    self.assertNotEqual(refused.returncode, 0)
                    self.assertIn(b"selected source lacks a safe window-only capture helper", refused.stderr)
                    self.assertFalse((remote_home / "Builds").exists())
                    self.assertEqual(list((local_home / "Builds/NetMonitor").iterdir()), [])
            helper.write_text(window_only)
            second = helper.with_name("SecondUITests.swift")
            second.write_text("let evidence = XCUIScreen.main.screenshot()\n")
            refused = subprocess.run(command, env=env, capture_output=True, timeout=10)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn(b"direct capture outside the window-only helper", refused.stderr)
            self.assertIn(b"SecondUITests.swift", refused.stderr)
            self.assertFalse((remote_home / "Builds").exists())
            second.write_text('captureScreenshot(named: "Example Window")\n')
            with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as first:
                with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as second:
                    outputs = [process.communicate(timeout=10)[0] for process in (first, second)]
            self.assertEqual(sorted((first.returncode, second.returncode)), [0, 73], outputs)
            self.assertEqual(sum(b"READY" in output for output in outputs), 1)
            self.assertEqual(sum(b"COULD NOT RESERVE" in output for output in outputs), 1)
            self.assertEqual(list((local_home / "Builds/NetMonitor").iterdir()), [])
            prepared = remote_home / "Builds/NetMonitor/same-name"
            self.assertTrue((prepared / "run.sh").is_file())
            self.assertFalse((prepared / "source/scripts/ci/check-test-log.sh").exists())
            self.assertEqual(
                (prepared / "check-test-log.sh").read_bytes(),
                (SCRIPTS.parent / "ci/check-test-log.sh").read_bytes(),
            )
            for name, reverted in reverted_guards.items():
                staged = prepared / "source/scripts/mac-ui" / name
                self.assertNotEqual(staged.read_text(), reverted)
                self.assertEqual(staged.read_bytes(), (SCRIPTS / name).read_bytes())


if __name__ == "__main__":
    unittest.main()
