"""Keep one isolated Mac test target and disable automatic screen capture."""

import argparse
import os
import plistlib
import re
import subprocess
from pathlib import Path

UI_TARGET = "NetMonitor-macOSUITests"
UNIT_TARGET = "NetMonitor-macOSTests"
APP_PATH = "__TESTROOT__/Debug/NetMonitor-macOS.app"
APP_ID = "com.netmonitor.NetMonitor.xcuitest"
UI_RUNNER_PATH = "__TESTROOT__/Debug/NetMonitor-macOSUITests-Runner.app"
# Xcode 27.3 XCUIAutomation's XCUIDiagnosticScreenCapturePolicy reads these from NSUserDefaults.
# xcodebuild.xctestrun(5) passes CommandLineArguments to that test host, not to the app under test.
CAPTURE_OFF = ["-DisableDiagnosticScreenshots", "YES", "-DisableDiagnosticScreenRecordings", "YES"]


def select_target(contents, name):
    if "TestConfigurations" not in contents:
        target = contents[name]
        return {name: target, "__xctestrun_metadata__": contents["__xctestrun_metadata__"]}, target

    configurations = []
    for config in contents["TestConfigurations"]:
        targets = [target for target in config["TestTargets"] if target["BlueprintName"] == name]
        if targets:
            configurations.append({**config, "TestTargets": targets})
    matches = [target for config in configurations for target in config["TestTargets"]]
    if len(matches) != 1:
        raise ValueError(f"expected one {name} target, found {len(matches)}")
    return {**contents, "TestConfigurations": configurations}, matches[0]


def verify_app(target, name):
    if name == UI_TARGET:
        if target["UITargetAppPath"] != APP_PATH or target["TestHostPath"] != UI_RUNNER_PATH:
            raise ValueError("UI target does not point to the isolated build's app")
        bundle_id = target.get("UITargetAppBundleIdentifier", APP_ID)
    else:
        if target.get("IsUITestBundle") or target["TestHostPath"] not in {
            APP_PATH,
            f"{APP_PATH}/Contents/MacOS/NetMonitor-macOS",
        }:
            raise ValueError("unit test host does not point to the isolated build's app")
        bundle_id = target.get("TestHostBundleIdentifier", APP_ID)
    if bundle_id != APP_ID:
        raise ValueError("unexpected app bundle identifier in run file")


class RunFileRefusal(ValueError):
    pass


def require_inside(path, parent):
    resolved = path.resolve()
    if parent not in resolved.parents:
        raise RunFileRefusal(f"{resolved} is outside the verified build path {parent}")
    return resolved


def require_cleanup_path(path, parent):
    if path.is_symlink():
        raise RunFileRefusal(f"cleanup path is a symlink: {path}")
    resolved = require_inside(path, parent)
    if resolved != path:
        raise RunFileRefusal(f"cleanup path {path} resolves to {resolved}")
    return resolved


def bundle_executable(bundle, expected_name=None):
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    name = info["CFBundleExecutable"]
    if not isinstance(name, str) or not name or Path(name).name != name:
        raise ValueError(f"invalid CFBundleExecutable in {bundle}")
    if expected_name is not None and name != expected_name:
        raise RunFileRefusal(f"{bundle}: CFBundleExecutable {name!r} does not match cleanup name {expected_name!r}")
    executable = bundle / "Contents/MacOS" / name
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise ValueError(f"missing or non-executable bundle executable: {executable}")
    if expected_name is not None:
        return require_cleanup_path(executable, bundle)
    return require_inside(executable, bundle)


def verify_test_products(target, root, name):
    # Expand the placeholders documented by xcodebuild.xctestrun(5).
    host_path = target["TestHostPath"].replace("__TESTROOT__", str(root))
    host_bundle = host_path.removesuffix("/Contents/MacOS/NetMonitor-macOS")
    host = require_cleanup_path(Path(host_bundle), root)
    bundle_path = target["TestBundlePath"].replace("__TESTROOT__", str(root)).replace("__TESTHOST__", str(host))
    plugins = host / "Contents/PlugIns"
    bundle = require_inside(Path(bundle_path), root if name == UI_TARGET else plugins)
    expected_bundle = plugins / f"{name}.xctest"
    if bundle != expected_bundle:
        raise RunFileRefusal(f"TestBundlePath resolves to {bundle}; expected {expected_bundle}")
    if not host.is_dir() or not bundle.is_dir():
        raise ValueError(f"test host or bundle is missing: {host}, {bundle}")
    host_name = "NetMonitor-macOSUITests-Runner" if name == UI_TARGET else "NetMonitor-macOS"
    host_executable = bundle_executable(host, host_name)
    if host_path != host_bundle and Path(host_path).resolve() != host_executable:
        raise ValueError(f"test host executable does not match CFBundleExecutable: {host_path}")
    if name == UI_TARGET:
        app = Path(target["UITargetAppPath"].replace("__TESTROOT__", str(root)))
        bundle_executable(require_cleanup_path(app, root), "NetMonitor-macOS")
    return bundle_executable(bundle)


def verify_ui_selectors(executable, requested):
    # Read the Objective-C entry points XCTest discovers, without loading the test bundle.
    names = subprocess.check_output(["nm", "-arch", "arm64", "-Uj", executable], timeout=15)
    demangled = subprocess.check_output(["xcrun", "swift-demangle", "--compact"], input=names, timeout=15)
    methods = re.findall(
        rb"^@objc NetMonitor_macOSUITests\.([A-Za-z0-9_]+)\.(test[A-Za-z0-9_]+)\(\)(?: async)?(?: throws)? -> \(\)$",
        demangled, re.MULTILINE,
    )
    available = {f"{suite.decode()}/{method.decode()}" for suite, method in methods}
    unknown = [selector for selector in requested if selector not in available]
    if unknown:
        raise ValueError(f"unknown selectors in the built UI test bundle: {', '.join(unknown)}")


def refuse_unit_filters(contents):
    # The documented identifier lists and equivalent test-selection keys may
    # appear in a target or in a test-plan configuration.
    filter_key = re.compile(
        r"(?:only|skip|includ|exclud|select|filter).*test|test.*(?:only|skip|includ|exclud|select|filter)"
    )

    def check(value):
        if isinstance(value, dict):
            for key, item in value.items():
                normalized = re.sub(r"[^a-z0-9]", "", key.lower())
                if item and filter_key.search(normalized):
                    raise RunFileRefusal(f"hosted unit run requires the full suite; nonempty {key}")
                check(item)
        elif isinstance(value, list):
            for item in value:
                check(item)

    check(contents)


def verify_capture(target):
    arguments = target.get("CommandLineArguments", [])
    if arguments[-len(CAPTURE_OFF):] != CAPTURE_OFF or any(
        key in arguments[:-len(CAPTURE_OFF)] for key in CAPTURE_OFF[::2]
    ):
        raise ValueError("automatic screenshots and recordings must both be disabled in the test host")
    if target.get("SystemAttachmentLifetime") != "keepNever":
        raise ValueError("automatic attachments must be discarded as a fallback")
    if target.get("PreferredScreenCaptureFormat") != "screenshots":
        raise ValueError("screen recording must not be the preferred format")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("raw", type=Path)
    parser.add_argument("--verify", action="store_true")
    parser.add_argument("--selectors", nargs="+")
    parser.add_argument("output", type=Path, nargs="?")
    parser.add_argument("target", choices=(UI_TARGET, UNIT_TARGET))
    args = parser.parse_args()

    if args.selectors and (not args.verify or args.target != UI_TARGET):
        parser.error("--selectors requires --verify with the Mac UI target")
    if args.verify == (args.output is not None):
        parser.error("supply an output to prepare a run file, or use --verify without an output")

    try:
        original = plistlib.loads(args.raw.read_bytes())
        contents, target = select_target(original, args.target)
        verify_app(target, args.target)
        if args.target == UNIT_TARGET:
            refuse_unit_filters(contents)
        if args.verify:
            if original != contents:
                raise ValueError("run file includes targets other than the selected test target")
            verify_capture(target)
            products = args.raw.parent.resolve()
            require_inside(args.raw, products)
            executable = verify_test_products(target, products, args.target)
            if args.selectors:
                try:
                    verify_ui_selectors(executable, args.selectors)
                except (KeyError, OSError, ValueError, subprocess.SubprocessError, plistlib.InvalidFileException) as error:
                    parser.exit(64, f"BLOCKED: NOT RUN: {error}\n")
            return
        arguments = target.get("CommandLineArguments", [])
        if any(key in arguments for key in CAPTURE_OFF[::2]):
            raise ValueError("source already supplies diagnostic capture arguments")
        target["CommandLineArguments"] = arguments + CAPTURE_OFF
        target["SystemAttachmentLifetime"] = "keepNever"
        target["PreferredScreenCaptureFormat"] = "screenshots"
        verify_capture(target)
        args.output.write_bytes(plistlib.dumps(contents))
    except RunFileRefusal as error:
        parser.exit(64, f"BLOCKED: NOT RUN: {error}\n")
    except (KeyError, OSError, ValueError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"REFUSED: {error}\n")

    print(f"Prepared {args.target}: automatic screenshots and recordings disabled in the test host")


if __name__ == "__main__":
    main()
