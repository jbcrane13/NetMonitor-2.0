"""Verify automatic capture is disabled without changing explicit attachments."""

from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("prepare-run-file.py")
UI_TARGET = "NetMonitor-macOSUITests"
UNIT_TARGET = "NetMonitor-macOSTests"
APP_PATH = "__TESTROOT__/Debug/NetMonitor-macOS.app"


class RunFileTests(unittest.TestCase):
    def test_capture_flags_reach_the_test_host_and_preserve_explicit_attachments(self):
        targets = [
            {
                "BlueprintName": name,
                "TestHostPath": host_path,
                "TestBundlePath": f"__TESTHOST__/Contents/PlugIns/{name}.xctest",
                "UITargetAppPath": APP_PATH,
                "CommandLineArguments": ["--fixture"],
                "UITargetAppCommandLineArguments": ["--uitesting"],
                "UserAttachmentLifetime": "keepAlways",
                "SystemAttachmentLifetime": "keepAlways",
                "PreferredScreenCaptureFormat": "screenRecording",
            }
            for name, host_path in (
                (UI_TARGET, "__TESTROOT__/Debug/NetMonitor-macOSUITests-Runner.app"),
                (UNIT_TARGET, APP_PATH),
            )
        ]
        for contents in (
            {target["BlueprintName"]: target for target in targets} | {"__xctestrun_metadata__": {"FormatVersion": 1}},
            {"TestConfigurations": [{"Name": "Fixture", "TestTargets": targets}]},
        ):
            for name in (UI_TARGET, UNIT_TARGET):
                with self.subTest(name=name, format=tuple(contents)), tempfile.TemporaryDirectory() as tmp:
                    for target in targets:
                        host = target["TestHostPath"].replace("__TESTROOT__", tmp)
                        for bundle in (Path(host), Path(target["TestBundlePath"].replace("__TESTHOST__", host))):
                            executable = bundle / "Contents/MacOS" / bundle.stem
                            executable.parent.mkdir(parents=True, exist_ok=True)
                            executable.touch()
                            executable.chmod(0o755)
                            (bundle / "Contents/Info.plist").write_bytes(
                                plistlib.dumps({"CFBundleExecutable": bundle.stem})
                            )
                    raw = Path(tmp) / "raw.xctestrun"
                    cooked = Path(tmp) / "no-capture.xctestrun"
                    raw.write_bytes(plistlib.dumps(contents))
                    subprocess.run([sys.executable, "-I", SCRIPT, raw, cooked, name], check=True)
                    subprocess.run([sys.executable, "-I", SCRIPT, "--verify", cooked, name], check=True)
                    data = plistlib.loads(cooked.read_bytes())
                    if "TestConfigurations" in data:
                        config, = data["TestConfigurations"]
                        target, = config["TestTargets"]
                    else:
                        self.assertEqual(set(data), {name, "__xctestrun_metadata__"})
                        target = data[name]
                    self.assertEqual(target["BlueprintName"], name)
                    self.assertEqual(target["UITargetAppCommandLineArguments"], ["--uitesting"])
                    self.assertEqual(target["UserAttachmentLifetime"], "keepAlways")
                    self.assertEqual(target["SystemAttachmentLifetime"], "keepNever")
                    # A mock test host reads defaults from argv and keeps explicit window-only evidence.
                    extra = target["CommandLineArguments"][1:]
                    defaults = dict(zip(extra[::2], extra[1::2]))
                    captured = ["explicit window attachment"]
                    if defaults.get("-DisableDiagnosticScreenshots") != "YES":
                        captured.append("automatic screenshot")
                    if defaults.get("-DisableDiagnosticScreenRecordings") != "YES":
                        captured.append("automatic recording")
                    self.assertEqual(captured, ["explicit window attachment"])
                    self.assertEqual(target["CommandLineArguments"][0], "--fixture")


if __name__ == "__main__":
    unittest.main()
