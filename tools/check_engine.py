#!/usr/bin/env python3
"""Check that the engine files match another copy once comments, blank lines
and line endings are ignored.

    python tools/check_engine.py <other plugin dir>
    python tools/check_engine.py --self-test

Prints "engine unchanged" and exits 0, or names the differing files and
exits 1.
"""
import os
import re
import sys

ENGINE = [
    "cf_codec", "cf_png", "cf_inflate", "cf_sizing", "cf_job", "cf_fetch",
    "cf_fit", "cf_planner", "cf_settings", "cf_state", "cf_zipindex",
]


def strip_comments(src):
    """Remove Lua comments and blank lines, leaving string literals alone."""
    src = src.replace("\r\n", "\n").replace("\r", "\n")
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c in "\"'":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
                if j < n and src[j] == "\n" and src[j - 1] != "\\":
                    break
            out.append(src[i:j + 1])
            i = j + 1
        elif c == "[" and re.match(r"\[=*\[", src[i:]):
            level = len(re.match(r"\[(=*)\[", src[i:]).group(1))
            close = "]" + "=" * level + "]"
            j = src.find(close, i)
            j = n if j < 0 else j + len(close)
            out.append(src[i:j])
            i = j
        elif src.startswith("--", i):
            m = re.match(r"--\[(=*)\[", src[i:])
            if m:
                close = "]" + m.group(1) + "]"
                j = src.find(close, i)
                i = n if j < 0 else j + len(close)
            else:
                j = src.find("\n", i)
                i = n if j < 0 else j
        else:
            out.append(c)
            i += 1
    lines = [ln.rstrip() for ln in "".join(out).split("\n")]
    return "\n".join(ln for ln in lines if ln.strip())


def compare(mine, other):
    bad = []
    for name in ENGINE:
        a, b = os.path.join(mine, name + ".lua"), os.path.join(other, name + ".lua")
        try:
            with open(a, encoding="utf-8", newline="") as f:
                sa = strip_comments(f.read())
            with open(b, encoding="utf-8", newline="") as f:
                sb = strip_comments(f.read())
        except OSError as e:
            bad.append("%s (%s)" % (name + ".lua", e.strerror))
            continue
        if sa != sb:
            bad.append(name + ".lua")
    return bad


def self_test():
    base = 'local x = 1\nlocal s = "a -- b"\nreturn x\n'
    assert strip_comments(base) == strip_comments("-- head\n" + base.replace("= 1", "= 1 -- one") + "--[[ block\nmore ]]\n--[==[ x ]==]\n")
    assert strip_comments(base) != strip_comments(base.replace("= 1", "= 2"))
    assert "-- b" in strip_comments(base), "-- inside a string is not a comment"
    assert strip_comments(base) != strip_comments(base.replace("a -- b", "a"))
    assert strip_comments("a\r\n\r\nb\r\n") == strip_comments("a\nb\n"), "line endings and blank lines ignored"
    assert strip_comments("local s = [[ -- keep ]]") == "local s = [[ -- keep ]]"
    assert strip_comments('local s = "it\\"s -- not"') == 'local s = "it\\"s -- not"'
    print("self-test ok")


def main(argv):
    if argv[1:] == ["--self-test"]:
        self_test()
        return 0
    if len(argv) != 2:
        print(__doc__)
        return 2
    here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    bad = compare(here, argv[1])
    if bad:
        print("engine differs: " + ", ".join(bad))
        return 1
    print("engine unchanged")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
