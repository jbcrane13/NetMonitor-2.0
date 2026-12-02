#!/usr/bin/env python3
"""Static audit of accessibility-identifier coverage (#263).

Reports, for NetMonitor-macOS and NetMonitor-iOS:
  UNIDENTIFIED  an interactive control with no .accessibilityIdentifier in its modifier chain
  (alert actions `Button("OK")` / `Button("Cancel")` are system-drawn and skipped)
  CONTAINER     (macOS only) an identifier on a stack/ForEach over identified children
                without .accessibilityElement(children: .contain) before it
                (Group is skipped: it hands its identifier to each child, it doesn't replace theirs)

Usage:
  audit-identifiers.py                 print findings and per-file counts
  audit-identifiers.py --check         exit 1 if a finding is not in the allowlist
  audit-identifiers.py --counts        print only the totals

Exceptions live in scripts/accessibility/allowlist.txt, one `path::Kind::snippet` per line
(snippet = first 60 chars of the control, whitespace collapsed). `# ...` lines are comments.
A source line may also carry `// a11y-exempt: reason` on the control's first line.
"""
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TARGETS = ["NetMonitor-macOS", "NetMonitor-iOS"]
ALLOWLIST = Path(__file__).with_name("allowlist.txt")
CONTROLS = ("Button", "Toggle", "Picker", "TextField", "SecureField", "Slider", "Stepper", "Menu", "NavigationLink", "DatePicker", "ColorPicker", "TextEditor", "Link", "ShareLink")
CONTAINERS = ("VStack", "HStack", "ZStack", "LazyVStack", "LazyHStack", "ForEach", "LazyVGrid", "LazyHGrid", "Grid")
CTRL_RE = re.compile(r"(?<![\w.])(" + "|".join(c for c in CONTROLS if c != "Link") + r")\s*[({]|(?<![\w.])(Link)\s*\(\s*(?:\"|destination)")
CONT_RE = re.compile(r"(?<![\w.])(" + "|".join(CONTAINERS) + r")\s*[({]")
NAMED_CLOSURE = re.compile(r"\w+\s*:\s*\{")
TAP_RE = re.compile(r"\.onTapGesture\b")
ID_RE = re.compile(r"\.accessibilityIdentifier\(")


def skip_balanced(s, i, open_c, close_c):
    """s[i] == open_c; return index after matching close, honouring strings."""
    depth = 0
    n = len(s)
    while i < n:
        c = s[i]
        if c == '"':
            i += 1
            while i < n and s[i] != '"':
                if s[i] == "\\":
                    i += 1
                i += 1
        elif c == open_c:
            depth += 1
        elif c == close_c:
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return n


def chain_end(s, i):
    """From the index of the control's name, return the end of its statement chain
    (arguments, trailing closures, and .modifier(...) / .modifier { } continuations)."""
    n = len(s)
    while i < n and (s[i].isalnum() or s[i] == "_"):
        i += 1
    global MOD_START
    MOD_START = None
    while True:
        j = i
        while j < n and s[j] in " \t\n":
            j += 1
        if j < n and s[j] == "(":
            i = skip_balanced(s, j, "(", ")")
        elif j < n and s[j] == "{":
            i = skip_balanced(s, j, "{", "}")
        elif NAMED_CLOSURE.match(s, j):
            i = NAMED_CLOSURE.match(s, j).end() - 1
            i = skip_balanced(s, i, "{", "}")
        elif j < n and s[j] == "." and j + 1 < n and (s[j + 1].isalpha()):
            if MOD_START is None:
                MOD_START = j
            k = j + 1
            while k < n and (s[k].isalnum() or s[k] == "_"):
                k += 1
            i = k
        else:
            return i


def line_of(s, idx):
    return s.count("\n", 0, idx) + 1


def snippet(s, idx):
    return re.sub(r"\s+", " ", s[idx:idx + 90]).strip()[:60].strip()


def strip_comments(s):
    # keep offsets: blank out // comments (but not inside strings crudely) and /* */
    out = []
    for line in s.split("\n"):
        k = line.find("//")
        if k >= 0 and line.count('"', 0, k) % 2 == 0:
            out.append(line[:k] + " " * (len(line) - k))
        else:
            out.append(line)
    return "\n".join(out)


def audit_file(path):
    raw = path.read_text()
    s = strip_comments(raw)
    rawlines = raw.split("\n")
    findings = []
    for m in CTRL_RE.finditer(s):
        end = chain_end(s, m.start())
        chain = s[m.start():end]
        ln = line_of(s, m.start())
        if "a11y-exempt" in rawlines[ln - 1]:
            continue
        # skip declarations like `struct Button`/`func Button` and enum cases
        prefix = s[max(0, m.start() - 12):m.start()]
        if re.search(r"(struct|func|class|enum|case|typealias)\s+$", prefix):
            continue
        # Alert / dialog actions ("OK", role: .cancel) are drawn by the system.
        if m.group(1) == "Button" and re.match(r'Button\(\s*"(?:OK|Cancel)"\s*(?:,\s*role:\s*\.cancel\s*)?\)', chain):
            continue
        # Only modifiers on the control count, not identifiers on views inside its label.
        mods = s[MOD_START:end] if MOD_START is not None else ""
        if not ID_RE.search(mods):
            findings.append(("UNIDENTIFIED", ln, m.group(1) or m.group(2), snippet(s, m.start())))
    # Tappable rows: .onTapGesture needs an identifier on the same modifier chain,
    # after it or in the contiguous modifier lines above it.
    lines = s.split("\n")
    for m in TAP_RE.finditer(s):
        ln = line_of(s, m.start())
        if "a11y-exempt" in rawlines[ln - 1]:
            continue
        end = chain_end(s, m.start() + 1)
        if ID_RE.search(s[m.start():end]):
            continue
        indent = len(lines[ln - 1]) - len(lines[ln - 1].lstrip())
        k, found = ln - 2, False
        while k >= 0 and lines[k].lstrip().startswith(".") and len(lines[k]) - len(lines[k].lstrip()) == indent:
            found = found or bool(ID_RE.search(lines[k]))
            k -= 1
        if not found:
            findings.append(("UNIDENTIFIED", ln, "onTapGesture", snippet(s, m.start())))
    # macOS 27 only: on iOS an identifier on a container sits beside its children's, and adding .contain there
    # changes how UI tests resolve elements (tools_card_* matched twice).
    for m in (CONT_RE.finditer(s) if "NetMonitor-macOS" in path.as_posix() else ()):
        end = chain_end(s, m.start())
        chain = s[m.start():end]
        im = ID_RE.search(chain)
        if not im:
            continue
        # only the id applied directly to the container: take modifier chain after the body
        body_end = m.start()
        # find the body end: first balanced (...) then {...}
        i = m.end() - 1
        if s[i] == "(":
            i = skip_balanced(s, i, "(", ")")
            while i < len(s) and s[i] in " \t\n":
                i += 1
        if i < len(s) and s[i] == "{":
            i = skip_balanced(s, i, "{", "}")
        body = s[m.start():i]
        mods = s[i:end]
        if not ID_RE.search(mods):
            continue
        if ID_RE.search(body) and "accessibilityElement(children: .contain)" not in mods.split(".accessibilityIdentifier")[0]:
            if "accessibilityElement(children:" not in mods.split(".accessibilityIdentifier")[0]:
                findings.append(("CONTAINER", line_of(s, m.start()), m.group(1), snippet(s, m.start())))
    return findings


def load_allowlist():
    if not ALLOWLIST.exists():
        return set()
    return {l.strip() for l in ALLOWLIST.read_text().splitlines() if l.strip() and not l.startswith("#")}


def main():
    args = set(sys.argv[1:])
    allow = load_allowlist()
    rows = []
    for t in TARGETS:
        for p in sorted((ROOT / t).rglob("*.swift")):
            rel = p.relative_to(ROOT).as_posix()
            if "/Widget/" in rel:  # widgets have no UI-test or AX surface
                continue
            for kind, ln, name, snip in audit_file(p):
                key = f"{rel}::{kind}::{snip}"
                rows.append((rel, ln, kind, name, snip, key in allow))
    open_rows = [r for r in rows if not r[5]]
    if "--counts" in args or "--check" not in args:
        per = Counter((r[0].split("/")[0], r[2]) for r in open_rows)
        for (t, k), c in sorted(per.items()):
            print(f"{t} {k}: {c}")
        print(f"total: {len(open_rows)} (allowlisted: {len(rows) - len(open_rows)})")
    if "--counts" not in args and "--check" not in args:
        per_file = Counter(r[0] for r in open_rows)
        for f, c in per_file.most_common():
            print(f"{c:4d} {f}")
        for r in open_rows:
            print(f"{r[0]}:{r[1]}: {r[2]} {r[3]}: {r[4]}")
    if "--check" in args:
        for r in open_rows:
            print(f"{r[0]}:{r[1]}: {r[2]} {r[3]} lacks an accessibility identifier: {r[4]}")
        if open_rows:
            print(f"\n{len(open_rows)} control(s) without an identifier. Add .accessibilityIdentifier(\"{{screen}}_{{element}}_{{descriptor}}\"), "
                  "or list a system-drawn exception in scripts/accessibility/allowlist.txt.")
            sys.exit(1)
        print("accessibility identifier audit: ok")
    if "--emit-key" in args:
        pass


if __name__ == "__main__":
    main()
