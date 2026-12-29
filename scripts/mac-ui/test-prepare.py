"""Check same-name reservation against a mock remote filesystem."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent


class PrepareTests(unittest.TestCase):
    def test_concurrent_preparations_cannot_claim_the_same_folder(self):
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
            )
            local_home = root / "local"
            local_home.mkdir()
            remote_home = root / "remote"
            remote_home.mkdir()
            stubs = {
                "git": '''
case "$3" in
    rev-parse) echo deadbeef ;;
    branch) echo origin/main ;;
    merge-base) [[ "$4" == --is-ancestor && "$5" == c15aa8132bb5a539802d55c0638a5270b3148738 &&
                   "${FIXTURE_OLD_SOURCE:-0}" == 0 ]] ;;
    archive) exec tar -cf - -C "$FIXTURE_ARCHIVE" project.yml ;;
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
        [[ -f "$dest/source/SOURCE_SHA" && -f "$dest/prepare-run-file.py" ]]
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
            old = subprocess.run(
                command, env={**env, "FIXTURE_OLD_SOURCE": "1"}, capture_output=True, timeout=10
            )
            self.assertEqual(old.returncode, 65, old.stderr)
            self.assertIn(b"does not contain the notification guard fix", old.stderr)
            self.assertFalse((remote_home / "Builds").exists())
            self.assertFalse((local_home / "Builds").exists())
            with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as first:
                with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as second:
                    outputs = [process.communicate(timeout=10)[0] for process in (first, second)]
            self.assertEqual(sorted((first.returncode, second.returncode)), [0, 73], outputs)
            self.assertEqual(sum(b"READY" in output for output in outputs), 1)
            self.assertEqual(sum(b"COULD NOT RESERVE" in output for output in outputs), 1)
            self.assertEqual(list((local_home / "Builds/NetMonitor").iterdir()), [])
            self.assertTrue((remote_home / "Builds/NetMonitor/same-name/run.sh").is_file())


if __name__ == "__main__":
    unittest.main()
