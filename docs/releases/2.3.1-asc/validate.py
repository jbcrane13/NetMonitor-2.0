#!/usr/bin/env python3
"""Checks the 2.3.1 listing copy against the live App Store snapshot. Stdlib only.

Usage: python3 validate.py [snapshot-dir]
The snapshot dir holds {ios,macos}-live-version-localizations.json and defaults to
~/Builds/NetMonitor/release-2.3.1/asc.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
LIMITS = {"whatsNew": 4000, "description": 4000}
# These don't change in 2.3.1; an update that carried them could clear or overwrite the live fields.
UNCHANGED = {"promotionalText", "keywords"}
REQUIRED = ("whatsNew", "description")
# English variants may match en-US (Canadian spelling is the same for this copy).
ENGLISH = {"en-US", "en-AU", "en-CA", "en-GB"}


def main():
    snapshot = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/Builds/NetMonitor/release-2.3.1/asc")
    errors = []
    for app in ("ios", "macos"):
        with open(os.path.join(HERE, app + ".json"), encoding="utf-8") as handle:
            new = json.load(handle)
        with open(os.path.join(snapshot, app + "-live-version-localizations.json"), encoding="utf-8") as handle:
            live = {d["attributes"]["locale"]: d["attributes"] for d in json.load(handle)["data"]}
        if len(live) != 39:
            errors.append(f"{app}: snapshot has {len(live)} locales, expected 39")
        if set(new) != set(live):
            errors.append(f"{app}: locales differ: missing {set(live) - set(new)}, extra {set(new) - set(live)}")
        for locale, fields in sorted(new.items()):
            where = f"{app} {locale}"
            for name in REQUIRED:
                value = fields.get(name)
                if not isinstance(value, str) or not value.strip():
                    errors.append(f"{where}: {name} is missing, blank or not a string")
            for name, value in fields.items():
                if name in UNCHANGED:
                    errors.append(f"{where}: {name} must not be in the update")
                elif name not in LIMITS:
                    errors.append(f"{where}: unknown field {name}")
                elif not isinstance(value, str):
                    errors.append(f"{where}: {name} is not a string")
                elif len(value) > LIMITS[name]:
                    errors.append(f"{where}: {name} is {len(value)} characters, limit {LIMITS[name]}")
            if fields.get("whatsNew") == live.get(locale, {}).get("whatsNew"):
                errors.append(f"{where}: whatsNew equals the live text")
            if locale not in ENGLISH:
                for name, value in fields.items():
                    if value == new.get("en-US", {}).get(name):
                        errors.append(f"{where}: {name} equals en-US")
        longest = {name: max((len(f[name]) for f in new.values() if isinstance(f.get(name), str)), default=0) for name in LIMITS}
        print(f"{app}: {len(new)} locales, longest: " + ", ".join(f"{k} {v}" for k, v in longest.items() if v))
    for error in errors:
        print("FAIL", error)
    print("FAILED" if errors else "OK")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
