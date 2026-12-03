#!/usr/bin/env python3
"""Static audit of accessibility-identifier coverage (#263).

Findings, for NetMonitor-macOS and NetMonitor-iOS (the widget is skipped):
  UNIDENTIFIED  an interactive control, or a tappable row (.onTapGesture / .gesture), that doesn't carry its OWN
                .accessibilityIdentifier. An id inside a closure attached to it (.toolbar, .sheet, .popover,
                .contextMenu, .alert, ...) belongs to other views and doesn't count.
  CONTAINER     (macOS only) a container (stack, ForEach, ScrollView, List, Form, Section, DisclosureGroup) with its own
                identifier over identified children that doesn't use .accessibilityElement(children: .contain) before
                the identifier. macOS 27 lets a container's identifier replace its children's. .combine and .ignore
                hide the children too, so they are reported.
                On iOS 27 the same is true: a container's identifier replaces those of identified controls inside it
                unless it uses .contain, and children with no identifier get the container's stamped on them (read
                their texts by it). The rule isn't enforced on iOS because .contain there isn't always safe: on the
                Tools grid's section (tools_section_grid, around the ToolCard NavigationLinks) it made tools_card_*
                match twice, and on the Settings high-latency row (an HStack in a Form around a Stepper with its own
                id) it hid the stepper's id (#676). Use it on an iOS stack or section whose identified
                controls a UI test needs, and run that test (#689).

Usage:
  audit-identifiers.py                print counts, per-file counts and every finding
  audit-identifiers.py --counts       print only the counts
  audit-identifiers.py --check        exit 1 on a finding that isn't allowlisted, a duplicate allowlist key, or a stale one
  audit-identifiers.py --check --staged   the same, on the staged (index) content of staged app files only (pre-commit)

Allowlist: scripts/accessibility/allowlist.txt, one key per line, a `# reason` line above each group:
  path::KIND::enclosing symbol::first 60 chars of the control#occurrence
The enclosing symbol and occurrence index keep two look-alike controls distinct. A key that matches nothing is stale
and fails the check. A source line may carry `// a11y-exempt: reason` on the control's first line.
Tests: python3 -m unittest scripts/accessibility/test_audit.py
"""
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TARGETS = ["NetMonitor-macOS", "NetMonitor-iOS"]
ALLOWLIST = Path(__file__).with_name("allowlist.txt")
CONTROLS = ("Button", "Toggle", "Picker", "TextField", "SecureField", "Slider", "Stepper", "Menu", "NavigationLink",
            "DatePicker", "ColorPicker", "TextEditor", "ShareLink", "PhotosPicker", "DisclosureGroup")
CONTAINERS = ("VStack", "HStack", "ZStack", "LazyVStack", "LazyHStack", "ForEach", "LazyVGrid", "LazyHGrid", "Grid",
              "ScrollView", "List", "Form", "Section")
GESTURES = ("onTapGesture", "gesture")
CTRL_RE = re.compile(r"(?<![\w.])(" + "|".join(CONTROLS) + r")\s*[({]|(?<![\w.])(Link)\s*\(\s*(?:\"|destination)")
CONT_RE = re.compile(r"(?<![\w.])(" + "|".join(CONTAINERS) + r")\s*[({]")
GESTURE_RE = re.compile(r"\.(?:" + "|".join(GESTURES) + r")\b")
NAMED_CLOSURE = re.compile(r"\w+\s*:\s*\{")
ID_RE = re.compile(r"\.accessibilityIdentifier\(")
ALERT_ACTION_RE = re.compile(r'Button\(\s*"(?:OK|Cancel)"\s*(?:,\s*role:\s*\.cancel\s*)?\)')
SYMBOL_RE = re.compile(r"^(\s*)(?:@\w+\s+)*(?:(?:private|fileprivate|static|final|override)\s+)*(?:func|var|let|struct|extension)\s+(\w+)")


def skip_balanced(s, i, open_c, close_c):
    """s[i] == open_c; return the index after its match, honouring strings."""
    depth, n = 0, len(s)
    while i < n:
        c = s[i]
        if c == '"':
            i += 1
            while i < n and s[i] != '"':
                i += 2 if s[i] == "\\" else 1
        elif c == open_c:
            depth += 1
        elif c == close_c:
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return n


def parse_chain(s, i):
    """From a view's name at s[i]: (head_end, end, mods). head_end is where the arguments and trailing closures stop;
    mods is a list of (name, start, end) for the top-level `.modifier(...)` / `.modifier { }` that follow."""
    n = len(s)
    while i < n and (s[i].isalnum() or s[i] == "_"):
        i += 1
    head_end, mods = None, []
    while True:
        j = i
        while j < n and s[j] in " \t\n":
            j += 1
        if j < n and s[j] == "(":
            i = skip_balanced(s, j, "(", ")")
        elif j < n and s[j] == "{":
            i = skip_balanced(s, j, "{", "}")
        elif NAMED_CLOSURE.match(s, j):
            i = skip_balanced(s, NAMED_CLOSURE.match(s, j).end() - 1, "{", "}")
        elif j < n and s[j] == "." and j + 1 < n and s[j + 1].isalpha():
            if head_end is None:
                head_end = i
            k = j + 1
            while k < n and (s[k].isalnum() or s[k] == "_"):
                k += 1
            name = s[j + 1:k]
            m = re.compile(r"\s*").match(s, k).end()
            if m < n and s[m] == "(":
                k = skip_balanced(s, m, "(", ")")
                m = re.compile(r"[ \t]*").match(s, k).end()
            if m < n and s[m] == "{":  # a trailing closure on the modifier
                k = skip_balanced(s, m, "{", "}")
            i = k
            mods.append((name, j, i))
        else:
            return (i if head_end is None else head_end), i, mods


def line_of(s, idx):
    return s.count("\n", 0, idx) + 1


def snippet(s, start, end):
    """The view's own head (name, arguments, closures), whitespace collapsed, cut at 60 characters."""
    return re.sub(r"\s+", " ", s[start:end]).strip()[:60].strip()


def strip_comments(s):
    out = []
    for line in s.split("\n"):
        k = line.find("//")
        out.append(line[:k] + " " * (len(line) - k) if k >= 0 and line.count('"', 0, k) % 2 == 0 else line)
    return "\n".join(out)


def enclosing(lines, ln):
    """Name of the nearest enclosing func/var/struct that is indented less than line `ln` (1-based)."""
    indent = len(lines[ln - 1]) - len(lines[ln - 1].lstrip())
    for k in range(ln - 2, -1, -1):
        m = SYMBOL_RE.match(lines[k])
        if m and len(m.group(1)) < indent:
            return m.group(2)
    return "-"


def own(s, mods, name):
    return [m for m in mods if m[0] == name]


def contain_state(s, mods):
    """'ok' if the container's own id has .contain before it, 'hides' for .combine/.ignore, 'missing' otherwise."""
    ids = [k for k, m in enumerate(mods) if m[0] == "accessibilityIdentifier"]
    if not ids:
        return None
    before = [s[m[1]:m[2]] for m in mods[:ids[0]] if m[0] == "accessibilityElement"]
    if any(".contain" in t for t in before):
        return "ok"
    return "hides" if before else "missing"


def audit_source(raw, macos):
    """Findings for one file's text: a list of (kind, line, view name, snippet, enclosing)."""
    s = strip_comments(raw)
    rawlines, lines = raw.split("\n"), s.split("\n")
    out = []

    def exempt(ln):
        return "a11y-exempt" in rawlines[ln - 1]

    for m in CTRL_RE.finditer(s):
        ln = line_of(s, m.start())
        if exempt(ln) or re.search(r"(struct|func|class|enum|case|typealias)\s+$", s[max(0, m.start() - 12):m.start()]):
            continue
        head_end, end, mods = parse_chain(s, m.start())
        if m.group(1) == "Button" and ALERT_ACTION_RE.match(s[m.start():head_end]):
            continue  # a system alert action
        if not own(s, mods, "accessibilityIdentifier"):
            out.append(("UNIDENTIFIED", ln, m.group(1) or m.group(2), snippet(s, m.start(), head_end), enclosing(lines, ln)))
    # Tappable rows: the gesture's own chain (modifiers after it, and contiguous modifier lines above it) needs an id.
    for m in GESTURE_RE.finditer(s):
        ln = line_of(s, m.start())
        if exempt(ln):
            continue
        head_end, end, mods = parse_chain(s, m.start() + 1)
        if own(s, mods, "accessibilityIdentifier"):
            continue
        indent = len(lines[ln - 1]) - len(lines[ln - 1].lstrip())
        k, found = ln - 2, False
        while k >= 0 and lines[k].lstrip().startswith(".") and len(lines[k]) - len(lines[k].lstrip()) == indent:
            found = found or bool(re.match(r"\s*\.accessibilityIdentifier\(", lines[k]))
            k -= 1
        if not found:
            out.append(("UNIDENTIFIED", ln, s[m.start() + 1:m.end()], snippet(s, m.start(), head_end), enclosing(lines, ln)))
    if macos:
        for m in CONT_RE.finditer(s):
            ln = line_of(s, m.start())
            if exempt(ln):
                continue
            head_end, end, mods = parse_chain(s, m.start())
            state = contain_state(s, mods)
            if state in ("missing", "hides") and ID_RE.search(s[m.start():head_end]):
                out.append(("CONTAINER", ln, m.group(1), snippet(s, m.start(), head_end), enclosing(lines, ln)))
    return out


def keyed(rel, findings):
    """(key, finding) pairs; the key is unique within a file through an occurrence index."""
    seen, rows = Counter(), []
    for f in sorted(findings, key=lambda f: f[1]):
        base = f"{rel}::{f[0]}::{f[4]}::{f[3]}"
        seen[base] += 1
        rows.append((f"{base}#{seen[base]}", f))
    return rows


def load_allowlist():
    keys = [l.strip() for l in ALLOWLIST.read_text().splitlines() if l.strip() and not l.startswith("#")] if ALLOWLIST.exists() else []
    return keys


def staged_files():
    names = subprocess.run(["git", "diff", "--cached", "--name-only", "--diff-filter=ACM"], cwd=ROOT, capture_output=True, text=True).stdout
    return [n for n in names.split("\n") if n.endswith(".swift") and n.split("/")[0] in TARGETS]


def collect(staged):
    rows = []
    if staged:
        sources = [(n, subprocess.run(["git", "show", f":{n}"], cwd=ROOT, capture_output=True, text=True).stdout) for n in staged_files()]
    else:
        sources = [(p.relative_to(ROOT).as_posix(), p.read_text()) for t in TARGETS for p in sorted((ROOT / t).rglob("*.swift"))]
    for rel, text in sources:
        if "/Widget/" in rel:  # widgets have no UI-test or AX surface
            continue
        rows += [(rel, key, f) for key, f in keyed(rel, audit_source(text, rel.startswith("NetMonitor-macOS")))]
    return rows


def compare(rows, allow, staged=False):
    """(open findings, duplicate allowlist keys, stale allowlist keys). `rows` are (path, key, finding)."""
    allowed = set(allow)
    dupes = sorted(k for k, c in Counter(allow).items() if c > 1)
    open_rows = [r for r in rows if r[1] not in allowed]
    stale = [] if staged else sorted(allowed - {r[1] for r in rows})
    return open_rows, dupes, stale


def main():
    args = set(sys.argv[1:])
    staged = "--staged" in args
    open_rows, dupes, stale = compare(collect(staged), load_allowlist(), staged)
    total_rows = len(collect(staged)) if "--check" not in args or "--counts" in args else 0
    if "--check" not in args or "--counts" in args:
        per = Counter((r[0].split("/")[0], r[2][0]) for r in open_rows)
        for (t, k), c in sorted(per.items()):
            print(f"{t} {k}: {c}")
        print(f"total: {len(open_rows)} (allowlisted: {total_rows - len(open_rows)})")
    if "--check" not in args and "--counts" not in args:
        for f, c in Counter(r[0] for r in open_rows).most_common():
            print(f"{c:4d} {f}")
        for rel, key, f in open_rows:
            print(f"{rel}:{f[1]}: {f[0]} {f[2]}: {f[3]}")
    if "--check" in args:
        for rel, key, f in open_rows:
            if f[0] == "CONTAINER":
                print(f"{rel}:{f[1]}: {f[2]} container hides its children's identifiers: add .accessibilityElement(children: .contain) "
                      f"(then an .accessibilityLabel) before its .accessibilityIdentifier: {f[3]}")
            else:
                print(f"{rel}:{f[1]}: {f[2]} lacks its own accessibility identifier "
                      f"(.accessibilityIdentifier(\"{{screen}}_{{element}}_{{descriptor}}\")): {f[3]}")
        for k in dupes:
            print(f"allowlist.txt: duplicate key: {k}")
        for k in stale:
            print(f"allowlist.txt: stale key (matches nothing; remove it): {k}")
        if open_rows or dupes or stale:
            print(f"\n{len(open_rows)} finding(s), {len(dupes)} duplicate and {len(stale)} stale allowlist key(s). "
                  "Fix the code before adding to scripts/accessibility/allowlist.txt (a reason line above each entry).")
            sys.exit(1)
        print("accessibility identifier audit: ok")


if __name__ == "__main__":
    main()
