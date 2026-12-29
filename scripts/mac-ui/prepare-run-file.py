"""Keep one isolated Mac test target and disable retained automatic captures."""

import argparse
import plistlib
from pathlib import Path

UI_TARGET = "NetMonitor-macOSUITests"
UNIT_TARGET = "NetMonitor-macOSTests"
APP_PATH = "__TESTROOT__/Debug/NetMonitor-macOS.app"
APP_ID = "com.netmonitor.NetMonitor.xcuitest"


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
        if target["UITargetAppPath"] != APP_PATH:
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("raw", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("target", choices=(UI_TARGET, UNIT_TARGET))
    args = parser.parse_args()

    try:
        contents, target = select_target(plistlib.loads(args.raw.read_bytes()), args.target)
        verify_app(target, args.target)
        target["SystemAttachmentLifetime"] = "keepNever"
        target["PreferredScreenCaptureFormat"] = "screenshots"
        args.output.write_bytes(plistlib.dumps(contents))
    except (KeyError, OSError, ValueError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"REFUSED: {error}\n")

    print(f"Prepared {args.target}: automatic screenshots are not retained and video is disabled")


if __name__ == "__main__":
    main()
