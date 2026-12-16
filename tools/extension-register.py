#!/usr/bin/env python3
"""Every extension key a pack writes has a row in docs/extension-register.md
(spec 0.62, ADR 0007 decision 7).

    python3 -I tools/extension-register.py [<root>]

Reads every packs/*/pack.def outside packs/conformance*, takes the key of each
`extend` line, and refuses a (key, format) pair that has no row in the
register table (columns Key, Producer, First seen, Outcome; Producer is the
pack's format name). Also refuses a register row whose outcome is empty, or a
key that is not `[a-z][a-z0-9_]*` of at most 48 bytes.

Exit status: 0 ok, 1 a rule is broken (each on its own line).
Standard library only; run with -I.
"""
import glob
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "gen"))
import gtcheck  # noqa: E402

KEY = re.compile(r"[a-z][a-z0-9_]*\Z")
REGISTER = os.path.join("docs", "extension-register.md")


def strip_code(cell):
    cell = cell.strip()
    if len(cell) >= 2 and cell[0] == "`" and cell[-1] == "`":
        return cell[1:-1]
    return cell


def read_register(text):
    """{(key, producer): outcome} and the broken rules of the table."""
    rows, errors, seen_header = {}, [], False
    for no, line in enumerate(text.split("\n"), 1):
        if not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if not seen_header:
            seen_header = True
            if cells != ["Key", "Producer", "First seen", "Outcome"]:
                errors.append("%s:%d: the table's columns are not Key | Producer | First seen | Outcome" % (REGISTER, no))
            continue
        if set("".join(cells)) <= set("-: "):
            continue
        if len(cells) != 4:
            errors.append("%s:%d: a row has %d cells, not 4" % (REGISTER, no, len(cells)))
            continue
        key, producer, outcome = strip_code(cells[0]), strip_code(cells[1]), cells[3]
        if not KEY.match(key) or len(key) > 48:
            errors.append("%s:%d: key %r is not [a-z][a-z0-9_]* of at most 48 bytes" % (REGISTER, no, key))
        if not outcome:
            errors.append("%s:%d: key %s has no outcome (write `open` until it is reviewed)" % (REGISTER, no, key))
        rows[(key, producer)] = outcome
    return rows, errors


def extend_keys(text, label):
    """[(line number, ext_key)] of the `extend` lines of one pack, and its format."""
    fmt, out = None, []
    for no, toks in gtcheck.directive_lines(text, label):
        if toks[0] == "format" and len(toks) > 1:
            fmt = toks[1]
        elif toks[0] == "extend" and len(toks) > 1:
            out.append((no, toks[1]))
    return fmt, out


def check(root):
    errors = []
    path = os.path.join(root, REGISTER)
    if not os.path.exists(path):
        return ["%s: missing" % REGISTER]
    with open(path, encoding="utf-8") as f:
        rows, errors = read_register(f.read())
    for pack in sorted(glob.glob(os.path.join(root, "packs", "*", "pack.def"))):
        name = os.path.basename(os.path.dirname(pack))
        if name.startswith("conformance"):
            continue
        label = os.path.relpath(pack, root)
        with open(pack, encoding="utf-8") as f:
            fmt, keys = extend_keys(f.read(), label)
        for no, key in keys:
            if (key, fmt) not in rows:
                errors.append("%s:%d: extension key %s of %s has no row in %s" % (label, no, key, fmt, REGISTER))
    return errors


def main(argv):
    root = argv[1] if len(argv) > 1 else os.path.dirname(HERE)
    errors = check(root)
    for e in errors:
        print(e)
    if errors:
        return 1
    print("extension-register: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
