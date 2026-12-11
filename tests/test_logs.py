"""Checks that Comic Fit never writes a login, a token or a whole URL to
KOReader's log. The static checks need no Lua; the Lua test runs only where
luajit or lua5.1 (with LuaSocket) is installed.

The plugin logs through these forms, and every one is checked:
  - logger.info(...) and the other logger.* calls, called directly or as
    pcall(logger.info, ...) (main.lua, cf_ui.lua, the default log in
    cf_job.lua);
  - log(...), the local helpers in cf_job.lua's run(), main.lua and cf_ui.lua;
  - logInfo(...) and logWarn(...) in main.lua;
  - logTo(env, ...) in cf_fit.lua, cf_queue.lua and cf_opds.lua;
  - note(...) in cf_fit.lua (and cf_ui.lua's on-screen notes);
  - deps.log / env.log / ctx.log, called directly or as pcall(deps.log, ...).
A URL is made safe to log only by cf_state.urlForLog (scheme, host, port and
path; no login, query or fragment)."""

import re
import shutil
import subprocess
from pathlib import Path

import pytest

PLUGIN = Path(__file__).resolve().parents[1]
LUA_TEST = PLUGIN / "tests" / "test_comicfit.lua"

PURE_MODULES = [
    "cf_zipindex.lua",
    "cf_planner.lua",
    "cf_sizing.lua",
    "cf_state.lua",
    "cf_queue.lua",
    "cf_local.lua",
    "cf_opds.lua",
]

# The start of each form of log call, ending at the parenthesis to balance.
CALL_START = [
    re.compile(r"\blogger\.\w+\s*\("),
    re.compile(r"\bpcall\s*\(\s*logger\.\w+"),
    re.compile(r"(?<![\w.:])log\s*\("),
    re.compile(r"\blogTo\s*\("),
    re.compile(r"(?<![\w.:])note\s*\("),
    re.compile(r"(?<![\w.:])log(?:Info|Warn)\s*\("),
    re.compile(r"\b\w+\.log\s*\("),
    re.compile(r"\bpcall\s*\(\s*\w+\.log\b"),
]


def plugin_files():
    return sorted(PLUGIN.glob("*.lua"))


def strip_comments(text):
    """The Lua source without comments; strings are kept as they are."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            out.append(text[i : j + 1])
            i = j + 1
        elif text.startswith("--", i):
            m = re.match(r"--\[(=*)\[", text[i:])
            if m:
                end = text.find("]" + m.group(1) + "]", i)
                i = n if end < 0 else end + len(m.group(1)) + 2
            else:
                end = text.find("\n", i)
                i = n if end < 0 else end
        elif text.startswith("[[", i) or re.match(r"\[=+\[", text[i:]):
            m = re.match(r"\[(=*)\[", text[i:])
            end = text.find("]" + m.group(1) + "]", i)
            end = n if end < 0 else end + len(m.group(1)) + 2
            out.append(text[i:end])
            i = end
        else:
            out.append(c)
            i += 1
    return "".join(out)


def balanced_from(text, start):
    """text from `start` to the parenthesis closing the first one at or after it."""
    i = text.index("(", start)
    depth, n = 0, len(text)
    j = i
    while j < n:
        c = text[j]
        if c in "\"'":
            k = j + 1
            while k < n and text[k] != c:
                k += 2 if text[k] == "\\" else 1
            j = k
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return text[start : j + 1]
        j += 1
    raise AssertionError("unbalanced parenthesis in: " + text[start : start + 80])


def log_calls():
    """(file name, call text) for every log call in the plugin's Lua files."""
    found = []
    for path in plugin_files():
        text = strip_comments(path.read_text(encoding="utf-8"))
        for pattern in CALL_START:
            for m in pattern.finditer(text):
                # `function log(msg)` and `function logTo(env, msg)` define, not call.
                if re.search(r"function\s+$", text[: m.start()]):
                    continue
                found.append((path.name, balanced_from(text, m.start())))
    return found


def blank_strings(code):
    double = r'"(?:[^"\\]|\\.)*"'
    single = r"'(?:[^'\\]|\\.)*'"
    return re.sub(double + "|" + single, '""', code)


def drop_urlforlog(code):
    """code with every urlForLog(...) call removed."""
    while True:
        m = re.search(r"\burlForLog\s*\(", code)
        if not m:
            return code
        code = code[: m.start()] + code[m.start() + len(balanced_from(code, m.start())) :]


def test_scanner_finds_every_form_of_log_call():
    calls = log_calls()
    assert calls, "no log calls found, the checks are not looking at anything"
    heads = [re.match(r"\w+(?:\.\w+)?", c).group(0) for _, c in calls]
    assert any(h.startswith("logger.") for h in heads), "no logger.* calls found"
    assert any(c.startswith("pcall(logger.") for _, c in calls), "no pcall(logger.*) calls found"
    assert heads.count("log") > 10, "the local log(...) calls in cf_job.lua were not found"
    assert "note" in heads, "note(...) in cf_fit.lua was not found"
    assert "logInfo" in heads and "logWarn" in heads, "logInfo/logWarn(...) in main.lua were not found"
    assert any(n == "cf_opds.lua" and c.startswith("logTo(") for n, c in calls), "cf_opds.lua's logTo was not found"
    assert any(n == "cf_queue.lua" and c.startswith("logTo(") for n, c in calls), "cf_queue.lua's logTo was not found"
    assert any(n == "cf_ui.lua" and h == "log" for (n, _), h in zip(calls, heads)), "cf_ui.lua's log was not found"
    assert any(h == "pcall" and c.startswith("pcall(deps.log") for h, (_, c) in zip(heads, calls)) or any(
        h in ("deps.log", "env.log") for h in heads
    ), "deps.log / env.log calls were not found"


def test_plugin_never_logs_the_login():
    for name, call in log_calls():
        assert not re.search(r"password|username|authorization", call, re.I), name + ": " + call


def test_plugin_logs_urls_only_through_urlforlog():
    # A URL can hold a login or a token in its query string; only
    # cf_state.urlForLog (scheme, host, port, path) may make one fit to log.
    state = (PLUGIN / "cf_state.lua").read_text(encoding="utf-8")
    assert re.search(r"function M\.urlForLog\(", state), "urlForLog is not defined in cf_state.lua"
    uses = 0
    for name, call in log_calls():
        uses += len(re.findall(r"\burlForLog\s*\(", call))
        code = blank_strings(drop_urlforlog(call))
        assert not re.search(r"\b(url|href|uri|location|remote_url)\b", code), name + ": " + call
    assert uses, "no log call uses urlForLog, the check is not looking at anything"


# Every place a log line really leaves the plugin: (file, pattern) -> how many
# there are. All but the "raw sink" ones sit inside a wrapper that calls
# cf_state.scrubLog first; the raw sink only ever receives text that a wrapper
# has already scrubbed (cf_job's default deps.log is what its wrapper calls).
SINK = re.compile(
    r"""\blogger["']?\)?\.\w+\s*\(|\bpcall\s*\(\s*logger\.\w+|\bpcall\s*\(\s*\w+\.log\b|\b\w+\.log\s*\("""
)
WRAPPED_SINKS = {
    # file: [(name of the wrapping function, the sink's text)]
    "cf_job.lua": [("log", "pcall(deps.log")],
    "cf_fit.lua": [("logTo", "pcall(env.log")],
    "cf_queue.lua": [("logTo", "pcall(env.log")],
    "cf_opds.lua": [("logTo", "pcall(ctx.log")],
    "cf_ui.lua": [("log", "pcall(logger.info")],
    "main.lua": [("logInfo", "pcall(logger.info"), ("logWarn", "pcall(logger.warn")],
}
RAW_SINKS = {"cf_job.lua": ["logger.info("]}


def enclosing_function(text, pos):
    """(name, body text up to the end of the line holding pos) of the last
    `function name(` that starts before pos."""
    starts = list(re.finditer(r"function\s+(\w+)\s*\(", text[:pos]))
    if not starts:
        return "", ""
    m = starts[-1]
    return m.group(1), text[m.start() : text.index("\n", pos)]


def test_every_log_sink_goes_through_the_scrubber():
    # No log line may leave the plugin without cf_state.scrubLog: the URL's
    # login and query, the job's own login and any Authorization header are
    # taken out of the *text*, which the checks above (on the source) can't see.
    state = strip_comments((PLUGIN / "cf_state.lua").read_text(encoding="utf-8"))
    assert re.search(r"function M\.scrubLog\(", state), "scrubLog is not defined in cf_state.lua"
    seen = {}
    for path in plugin_files():
        text = strip_comments(path.read_text(encoding="utf-8"))
        for m in SINK.finditer(text):
            if re.search(r"function\s+$", text[: m.start()]):
                continue
            name, body = enclosing_function(text, m.start())
            sink = balanced_from(text, m.start()) if m.group(0).endswith("(") else m.group(0)
            wrapped = WRAPPED_SINKS.get(path.name, [])
            if any(name == w and text[m.start() :].startswith(s) for w, s in wrapped):
                assert "scrubLog(" in body, path.name + ": " + name + " writes a log line without scrubLog"
                seen[(path.name, name)] = seen.get((path.name, name), 0) + 1
            elif any(text[m.start() :].startswith(s) for s in RAW_SINKS.get(path.name, [])):
                seen[(path.name, "raw")] = seen.get((path.name, "raw"), 0) + 1
            else:
                raise AssertionError(path.name + ": a log call outside the scrubbing wrappers: " + sink)
    for path_name, sinks in WRAPPED_SINKS.items():
        for wrapper, _ in sinks:
            assert seen.get((path_name, wrapper)) == 1, path_name + ": expected one sink in " + wrapper
    for path_name in RAW_SINKS:
        assert seen.get((path_name, "raw")) == 1, path_name + ": the raw sink moved"
    # the wrappers themselves call scrubLog on what they write
    for fname, sinks in WRAPPED_SINKS.items():
        text = strip_comments((PLUGIN / fname).read_text(encoding="utf-8"))
        for wrapper, _ in sinks:
            m = re.search(r"function\s+" + wrapper + r"\s*\(", text)
            assert m and "scrubLog(" in text[m.start() : m.start() + 400], fname + ": " + wrapper + " does not scrub"


def test_pure_modules_need_no_koreader():
    for name in PURE_MODULES:
        code = strip_comments((PLUGIN / name).read_text(encoding="utf-8"))
        for needle in ('require("device")', 'require("ui/', 'require("ffi/', 'require("logger")',
                       "require('device')", "require('ui/", "require('ffi/", "require('logger')"):
            assert needle not in code, name + " requires " + needle


def test_lua_test_passes():
    lua = shutil.which("luajit") or shutil.which("lua5.1")
    if lua is None:
        pytest.skip("neither luajit nor lua5.1 is on PATH")
    probe = subprocess.run([lua, "-e", 'require("socket.url")'], capture_output=True, text=True)
    if probe.returncode != 0:
        pytest.skip("LuaSocket (socket.url) is not installed for " + lua)
    result = subprocess.run([lua, str(LUA_TEST)], capture_output=True, text=True, cwd=PLUGIN)
    assert result.returncode == 0, result.stdout + result.stderr
