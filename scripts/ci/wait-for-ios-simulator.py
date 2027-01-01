#!/usr/bin/env python3
"""Print the xcodebuild destination once the selected Xcode's iPhone is available."""

from __future__ import annotations

import json
import re
import subprocess
import sys
import time
from uuid import UUID

TOTAL_WAIT = 120
PROBE_LIMIT = 60
POLL_INTERVAL = 5
DEVICE_NAME = "iPhone 17"
DEVICE_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"


def major_minor(version: str) -> str | None:
    match = re.fullmatch(r"([0-9]+\.[0-9]+)(?:\.[0-9]+)*", version)
    return match[1] if match else None


def find_device(inventory: dict, sdk_version: str) -> tuple[str, str] | None:
    devices_by_runtime = inventory["devices"]
    for runtime in inventory["runtimes"]:
        identifier = runtime["identifier"]
        version = runtime["version"]
        if (
            not identifier.startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
            or runtime.get("isAvailable") is not True
            or major_minor(version) != sdk_version
        ):
            continue
        for device in devices_by_runtime.get(identifier, []):
            if device.get("deviceTypeIdentifier") != DEVICE_TYPE or device.get("isAvailable") is not True:
                continue
            try:
                return str(UUID(device.get("udid", ""))).upper(), version
            except ValueError:
                continue
    return None


def main() -> int:
    start = time.monotonic()
    deadline = start + TOTAL_WAIT
    try:
        sdk = subprocess.run(
            ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"],
            timeout=PROBE_LIMIT, capture_output=True, text=True, check=True,
        )
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Could not read the selected Xcode's iOS Simulator SDK: {error}", file=sys.stderr)
        if getattr(error, "stderr", None):
            print(error.stderr, file=sys.stderr)
        return 1
    sdk_version = major_minor(sdk.stdout.strip())
    if sdk_version is None:
        print(f"Unexpected iOS Simulator SDK version: {sdk.stdout.strip()!r}", file=sys.stderr)
        return 1

    probes = 0
    last_inventory = None
    print(f"Waiting for {DEVICE_NAME} on iOS {sdk_version}.", file=sys.stderr, flush=True)
    while (remaining := deadline - time.monotonic()) > 0:
        probes += 1
        timeout = min(PROBE_LIMIT, remaining)
        try:
            probe = subprocess.run(
                ["xcrun", "simctl", "list", "-j"],
                timeout=timeout, capture_output=True, text=True,
            )
        except subprocess.TimeoutExpired as error:
            print(f"simctl probe {probes} timed out after {timeout:.1f}s.", file=sys.stderr)
            if error.stderr:
                print(error.stderr.decode(errors="replace").rstrip(), file=sys.stderr)
        except OSError as error:
            print(f"simctl probe {probes} could not start: {error}", file=sys.stderr)
        else:
            if probe.stderr:
                print(probe.stderr.rstrip(), file=sys.stderr)
            if probe.returncode:
                print(f"simctl probe {probes} exited {probe.returncode}.", file=sys.stderr)
            else:
                try:
                    inventory = json.loads(probe.stdout)
                    match = find_device(inventory, sdk_version)
                except (ValueError, KeyError, TypeError, AttributeError) as error:
                    print(f"simctl probe {probes} returned an invalid inventory: {error}\n{probe.stdout.rstrip()}",
                          file=sys.stderr)
                else:
                    last_inventory = probe.stdout
                    elapsed = time.monotonic() - start
                    if match and elapsed <= TOTAL_WAIT:
                        device, version = match
                        print(f"Found {DEVICE_NAME} on iOS {version} after {elapsed:.1f}s "
                              f"({probes} probe(s), type={DEVICE_TYPE}).", file=sys.stderr)
                        print(f"platform=iOS Simulator,id={device}")
                        return 0
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(POLL_INTERVAL, remaining))

    print(f"No available {DEVICE_NAME} on iOS {sdk_version} after {TOTAL_WAIT}s "
          f"({probes} probe(s)).", file=sys.stderr)
    if last_inventory is None:
        print("simctl did not return a complete inventory.", file=sys.stderr)
    else:
        print(f"Last complete simctl inventory:\n{last_inventory.rstrip()}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
