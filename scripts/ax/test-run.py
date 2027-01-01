"""Exercise run.sh with the Geo Trace flow and the real console guard, without an app, a window or an input event.

    python3 scripts/ax/test-run.py
"""

import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
FLOW = "1083-geo-trace-hidden.sh"
# The flows that refuse to start without run.sh.
GUARDED = sorted(flow.name for flow in (SCRIPTS / "ax").glob("*.sh")
                 if flow.name != "run.sh" and "NM_MAC_WINDOW_GUARD" in flow.read_text())
DRIVER = """#!/bin/bash
echo "$1" >> "$DRIVER_CALLS"
case "$1" in
    select) [[ "$MOCK" != unselectable ]] || { echo "NOTSELECTED $2"; exit 1; }; echo "selected $2" ;;
    wait) [[ "$MOCK $2" != "paneless contentView_nav_tools" ]] || { echo "TIMEOUT $2"; exit 0; }; echo "found $2" ;;
    gone) echo "gone $2" ;;
    notext) echo "no text $2" ;;
    text | textin) echo "found text" ;;
    value) echo 127.0.0.1 ;;
    pressonly) [[ "$MOCK" != unpressable ]] || { echo "NOTPRESSED $2"; exit 1; }; echo "pressed $2" ;;
    capture-union) echo picture > "$2" ;;
esac
"""
# The first look at the screen while the flow runs finds a notification banner.
WINDOW_CHECK = """#!/bin/bash
if [[ "$MOCK" == banner && "$*" == *--xcodebuild-active* && ! -e "$DRIVER_CALLS.banner" ]]; then
    touch "$DRIVER_CALLS.banner"
    exit 78
fi
"""


class RunTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        ax, guard, self.bin = (self.root / name for name in ("scripts/ax", "scripts/mac-ui", "bin"))
        for folder in (ax, guard, self.bin):
            folder.mkdir(parents=True)
        runner = (SCRIPTS / "ax/run.sh").read_text()
        self.assertIn("/tmp/nm-node-test.lock", runner)
        (ax / "run.sh").write_text(runner.replace("/tmp/nm-node-test.lock", str(self.root / "test.lock")))
        for flow in GUARDED:
            shutil.copy(SCRIPTS / "ax" / flow, ax)
        shutil.copy(SCRIPTS / "mac-ui/with-unlocked-console.sh", guard)
        (guard / "check-internal-space.sh").write_text("exit 0\n")
        self.app = self.root / "NetMonitor-macOS.app"
        self.executable(self.app / "Contents/MacOS/NetMonitor-macOS", "#!/bin/bash\nexec sleep 30\n")
        (self.app / "Contents/Info.plist").write_bytes(
            plistlib.dumps({"CFBundleIdentifier": "com.netmonitor.NetMonitor.xcuitest"}))
        (self.root / "driver").write_text(DRIVER)
        (self.root / "window-check").write_text(WINDOW_CHECK)
        build = 'while [[ "$1" != -o ]]; do shift; done\ncp "{}" "$2"\nchmod +x "$2"\n'
        for name, code in {
            "swiftc": build.format(self.root / "driver"),
            "xcrun": build.format(self.root / "window-check"),
            "ioreg": "echo fixture\n",
            "plutil": "cat > /dev/null\necho '\"kCGSSessionOnConsoleKey\" => true'\n",
            "lsappinfo": "echo com.example.fixture\n",
            "hostname": "echo fixture-mac\n",
            "pgrep": "exit 1\n",
            "open": "exit 99\n",
        }.items():
            self.executable(self.bin / name, "#!/bin/bash\n" + code)

    @staticmethod
    def executable(path, code):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(code)
        path.chmod(0o755)

    def run_flow(self, mock="", flow=FLOW):
        """The exit status, the output's lines and the driver's commands."""
        calls = self.root / "driver-calls"
        env = {key: value for key, value in os.environ.items() if not key.startswith("NM_")}
        env |= {"PATH": f"{self.bin}:{env['PATH']}", "DRIVER_CALLS": str(calls), "MOCK": mock,
                "TMPDIR": str(self.root)}
        result = subprocess.run(["bash", self.root / "scripts/ax/run.sh", flow, self.app, self.root / "out"],
                                env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
        return result.returncode, result.stdout.splitlines(), calls.read_text().split()

    def assert_no_pass(self, lines):
        self.assertFalse([line for line in lines if line.startswith("PASS")], lines)

    def test_no_flow_prints_the_runner_verdict(self):
        verdict = re.compile(r"""^\s*(?:echo(?:\s+-[neE]+)?\s+|printf\s+|print\(\s*f?)['"]?PASS""")
        offenders = [
            f"{flow.name}:{number}"
            for flow in sorted((SCRIPTS / "ax").glob("*.sh"))
            if flow.name != "run.sh"
            for number, line in enumerate(flow.read_text().splitlines(), 1)
            if verdict.match(line)
        ]
        self.assertEqual(offenders, [], "\n".join(offenders))

    def test_failed_tracking_removal_is_not_counted(self):
        self.executable(self.bin / "rm", """#!/bin/bash
if [[ $# -eq 3 && "$1" == -rf && "$2" == -- && "$3" == "${AX_CAPTURE_TMP:-}" ]]; then
    echo "Fixture refused tracking removal"
    exit 1
fi
exec /bin/rm "$@"
""")
        for mock, expected, before_removal in (
            ("", 72, "All checks held"),
            ("unpressable", 1, "FAIL: couldn't open Traceroute (got: NOTPRESSED tools_card_traceroute)"),
            ("banner", 78, "NOT COUNTED: the screen was not clear during the command, which exited with 0"),
        ):
            with self.subTest(mock=mock):
                status, lines, _ = self.run_flow(mock)
                self.assertLess(lines.index(before_removal), lines.index("Fixture refused tracking removal"))
                passes = [line for line in lines if line.startswith("PASS")]
                self.assertEqual((status, passes), (expected, []), lines[-3:])
                self.assertTrue(lines[-1].startswith("NOT COUNTED"), lines)

    def test_pass_is_the_last_line_of_a_clear_run_that_sent_no_input(self):
        status, lines, calls = self.run_flow()
        self.assertEqual((status, lines[-1]), (0, "PASS"), lines)
        self.assertEqual(lines.count("PASS"), 1)
        # These post mouse or key events to the whole Mac; press and pressin do when AXPress fails.
        self.assertFalse(set(calls) & {"click", "clickat", "press", "pressin", "type", "typefield", "key", "scroll", "menutitles"})
        self.assertEqual(len(list((self.root / "out").glob("1083-*.png"))), 2)

    def test_a_banner_during_the_flow_exits_78_without_pass(self):
        status, lines, _ = self.run_flow("banner")
        self.assertEqual(status, 78, lines)
        self.assertIn("All checks held", lines)
        self.assertTrue(lines[-1].startswith("NOT COUNTED"), lines)
        self.assert_no_pass(lines)

    def test_tools_that_do_not_open_are_blocked(self):
        for mock in ("unselectable", "paneless"): # the row can't be selected; it can, but the pane never appears
            with self.subTest(mock):
                (self.root / "driver-calls").unlink(missing_ok=True)
                status, lines, calls = self.run_flow(mock)
                self.assertEqual(status, 72, lines)
                self.assertEqual(lines[-1], "NOT COUNTED: Tools could not be selected through Accessibility")
                self.assertIn("select", calls)
                self.assertNotIn("pressonly", calls)
                self.assert_no_pass(lines)

    def test_a_failed_step_fails_without_pass(self):
        status, lines, calls = self.run_flow("unpressable")
        self.assertEqual(status, 1, lines)
        self.assertEqual(lines[-1], "FAIL: couldn't open Traceroute (got: NOTPRESSED tools_card_traceroute)")
        self.assertEqual(calls[-1], "pressonly", "nothing runs after the step that failed")
        self.assert_no_pass(lines)

    def test_run_sh_starts_every_guarded_flow(self):
        self.assertEqual(GUARDED, [FLOW, "811-ask-before-remote.sh"])
        for flow in GUARDED:
            with self.subTest(flow):
                status, lines, _ = self.run_flow(flow=flow)
                self.assertEqual((status, lines[-1]), (0, "PASS"), lines)

    def test_a_guarded_flow_refuses_a_direct_run(self):
        launched, calls, out, other = (self.root / name for name in ("launched", "driver-calls", "out", "other-run"))
        self.executable(self.app / "Contents/MacOS/NetMonitor-macOS", f'#!/bin/bash\ntouch "{launched}"\nexec sleep 30\n')
        self.executable(self.root / "guard", "#!/bin/bash\n")
        for folder in (out, other):
            folder.mkdir()
        (other / "group").write_text(f"{os.getpid()}\n") # a run in progress, whose flow is another process
        clean = {key: value for key, value in os.environ.items() if not key.startswith("NM_") and key != "track"}
        clean |= {"PATH": f"{self.bin}:{clean['PATH']}", "DRIVER_CALLS": str(calls), "MOCK": ""}
        guard = {"NM_MAC_WINDOW_GUARD": str(self.root / "guard")}
        for flow in GUARDED:
            picture = out / f"{flow.split('-')[0]}-earlier.png"
            picture.write_text("earlier evidence")
            for case, extra in {"no guard": {}, "guard set by hand": guard,
                                "beside another run": guard | {"track": str(other)}}.items():
                with self.subTest(flow=flow, case=case):
                    result = subprocess.run(["zsh", self.root / "scripts/ax" / flow, self.app, out],
                                            env=clean | extra, capture_output=True, text=True, timeout=60)
                    self.assertEqual(result.returncode, 64, result.stdout)
                    self.assertTrue(result.stdout.startswith("NOT RUN"), result.stdout)
                    self.assertEqual(list(out.iterdir()), [picture])
                    self.assertFalse(launched.exists() or calls.exists())
            picture.unlink(missing_ok=True)

    def crop_fixture(self):
        # Compile the real crop path with a synthetic capture and rectangle, omitting all AX startup code.
        source = (SCRIPTS / "ax/axdrive.swift").read_text()
        _, signature, helper = source.partition("\nfunc captureCrop(")
        case = source.split('case "capture-union":\n', 1)[1].split('\ncase "ids":', 1)[0]
        body = case.split("\n    }\n", 1)[1]
        swift = self.root / "crop.swift"
        swift.write_text(r"""
import Foundation
import CoreGraphics
import ImageIO
let args = CommandLine.arguments
let wid: CGWindowID = 1
let union = CGRect(x: args[3] == "invalid" ? 20 : 1, y: 1, width: 2, height: 2)
let frames = [union]
let bounds: [String: CGFloat] = ["Width": 4]
func context(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 4 * size,
              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
func png(_ path: String) -> CGImage {
    let image = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)!
    return CGImageSourceCreateImageAtIndex(image, 0, nil)!
}
func screencapture(_ options: [String], to path: String, requestedPath: String? = nil, onFailure: () -> Void = {}) throws -> CGImage {
    let canvas = context(4)
    canvas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    canvas.fill(CGRect(x: 1, y: 1, width: 2, height: 2))
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, canvas.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest))
    precondition(FileManager.default.fileExists(atPath: path))
    print("raw \(path)")
    if args[3] == "stop" {
        try "\(getpid())\n\(path)".write(toFile: args[4], atomically: true, encoding: .utf8)
        sleep(60)
    }
    return png(path)
}
""" + signature + helper.split("\ncheckSingleInstance()", 1)[0] + "\n" + body + r"""
let published = png(args[2])
let pixel = context(1)
pixel.draw(published, in: CGRect(x: 0, y: 0, width: 1, height: 1))
print("crop \(published.width)x\(published.height) red=\(pixel.data!.load(as: UInt8.self))")
""")
        driver, scratch = self.root / "crop-driver", self.root / "crop-scratch"
        subprocess.run(["/usr/bin/swiftc", swift, "-o", driver], check=True, timeout=45)
        scratch.mkdir()
        return driver, scratch, {"PATH": f"{self.bin}:{os.environ['PATH']}", "TMPDIR": str(scratch)}

    def test_crop_publishes_only_a_complete_picture(self):
        driver, scratch, env = self.crop_fixture()
        env["AX_CAPTURE_TMP"] = str(scratch)
        for mode in ("valid", "invalid", "unwritable"):
            with self.subTest(mode=mode):
                output = self.root / f"{mode}.png"
                if mode == "invalid":
                    output.write_bytes(b"previous evidence")
                if mode == "unwritable":
                    output.mkdir()
                    (output / "previous").write_bytes(b"previous evidence")
                result = subprocess.run([driver, "capture-union", output, mode],
                                        env=env, capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, int(mode != "valid"), result.stdout + result.stderr)
                self.assertEqual(list(self.root.glob(f"{output.name}*")), [output], mode)
                raw = Path(next(line[4:] for line in result.stdout.splitlines() if line.startswith("raw "))).resolve()
                self.assertEqual(raw.parent.parent, scratch.resolve())
                self.assertFalse(raw.parent.exists())
                self.assertEqual(list(scratch.iterdir()), [], mode)
                if mode == "valid":
                    self.assertIn("crop 2x2 red=255", result.stdout)
                if mode == "invalid":
                    self.assertEqual(output.read_bytes(), b"previous evidence")
                if mode == "unwritable":
                    self.assertEqual((output / "previous").read_bytes(), b"previous evidence")

    def test_stopping_a_crop_leaves_no_whole_window_picture(self):
        self.check_crop_stop(kill_capture=False)

    def test_killing_the_crop_leaves_no_whole_window_picture(self):
        self.check_crop_stop(kill_capture=True)

    def check_crop_stop(self, *, kill_capture):
        driver, scratch, env = self.crop_fixture()
        runner, out, ready = self.root / "scripts/ax/run.sh", self.root / "out", self.root / "ready"
        self.executable(runner.with_name("crop.sh"), '#!/bin/bash\nexec "$3" capture-union "$2/crop.png" stop "$4"\n')
        with subprocess.Popen(["bash", runner, "crop.sh", self.app, out, driver, ready],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as run:
            try:
                deadline = time.monotonic() + 10
                while not ready.exists() and run.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue(ready.exists(), "the capture did not write its raw fixture")
                pid_text, raw_path = ready.read_text().splitlines()
                pid = int(pid_text)
                raw = Path(raw_path).resolve()
                self.assertTrue(raw.is_file(), raw)
                self.assertIn(scratch.resolve(), raw.parents)
                if kill_capture:
                    os.kill(pid, signal.SIGKILL)
                else:
                    run.terminate()
                log, _ = run.communicate(timeout=75)
            finally:
                if run.poll() is None:
                    run.terminate()
                    run.communicate(timeout=75)
        expected_exit = 128 + signal.SIGKILL if kill_capture else 143
        self.assertEqual(run.returncode, expected_exit, log)
        self.assert_no_pass(log.splitlines())
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        self.assertFalse(raw.exists())
        self.assertEqual(list(out.glob("*.png")), [])
        self.assertEqual(list(scratch.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
