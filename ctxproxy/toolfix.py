# Author: Maurizio Verde — LastReload
"""Put back a tool call the model wrote as TEXT, where the client can run it (0.3.29).

Measured 19/11/2026, one round of 2 h 26 behind mnemonic-proxy + Strata (262 requests to the engine, 214 of them
the client's): the model answered the result of a `read_files` with the call in the template's own XML, as content —

    <tool_call>
    <function=edit_file>
    <parameter=path>…/scripts/tests.sh</parameter>
    <parameter=new_text>…</parameter>
    <parameter=old_text>…</parameter>
    </function>
    </tool_call>

— and the engine returned it as text with `finish_reason: "stop"` plus `strata_rejected_tool_calls` naming
`edit_file`: the request declared `editor`, not `edit_file`, so the block did not read as a call of a declared tool
(the engine's own line: "1 <tool_call> block(s) in the answer did not read as a call of a declared tool and went
back as text … the names the model wrote: edit_file"). The client (Cline) had no call to run, and its system prompt
says "Response without tool calls will considered as completed with final answer": the task ended silently, one turn
after a segment switch, with 2 h 26 of work behind it and nothing left to run. The same shape cost a 4-hour session
in the engine's own notes (`~/Strata/LOCAL-FIXES.md`, class "a name the client refused"), and the model meant the
right tool: the arguments were `path`/`new_text`/`old_text`, which is this client's `editor`.

Nothing here is engine-specific. The engine's contract is to *name* the refusal and it does; the client's contract is
to treat a text-only turn as the end. Only the adapter knows both, and only the adapter knows which tool names this
client declared, so the repair lives here: a name that was declared is used as written, a name that is a known
synonym of a declared one is mapped (`DEFAULT_ALIASES`, plus `tool_aliases` from the config), and anything else is
handed back unchanged — this module never invents a call the model did not write.

Pure stdlib, no state.
"""
from __future__ import annotations

import json
import re
import uuid

CALL_START = "<tool_call>"
CALL_END = "</tool_call>"
FN_CLOSE = "</function>"
INVOKE_CLOSE = "</invoke>"
PARAM_CLOSE = "</parameter>"

# A text that still *could* become a call block: the stream holds it instead of forwarding it, because a delta
# already sent cannot be taken back.
MARKERS = (CALL_START, "<tool_call", "<function=", "<invoke")

# Only synonyms whose signature is the same as the declared tool: `editor` (path/old_text/new_text) is what these
# three name, and the measured payload was exactly that. A synonym with a different argument shape (`bash` ->
# `run_commands`, `command` -> `commands`) is NOT here on purpose: it would need a payload rewrite, which is a guess.
DEFAULT_ALIASES = {
    "edit_file": "editor",
    "str_replace_editor": "editor",
    "edit": "editor",
    "write_file": "write_to_file",
}

_FIND = re.compile(r"<tool_call\b[^>]*>|<function=|<invoke\s+name=")
_FUNCTION = re.compile(r"<function=([^\s<>]+)\s*>")
_INVOKE = re.compile(r"<invoke\s+name=\"([^\"]+)\"\s*>")
_PARAM = re.compile(r"<parameter(?:=([^\s<>]+)|\s+name=\"([^\"]+)\")\s*>(.*?)</parameter>", re.S)


def declared_names(tools) -> set:
    """The tool names this request declares (OpenAI shape: `{"type": "function", "function": {"name": …}}`)."""
    out = set()
    for t in tools or []:
        if not isinstance(t, dict):
            continue
        fn = t.get("function") if isinstance(t.get("function"), dict) else t
        name = (fn or {}).get("name")
        if isinstance(name, str) and name:
            out.add(name)
    return out


def looks_like_call_start(text: str) -> bool:
    """True while `text` (the content so far, left-stripped) is still a prefix of a call block."""
    t = (text or "").lstrip()
    if not t:
        return True                       # only whitespace: it can still become one
    if not t.startswith("<"):
        return False
    return any(m.startswith(t) or t.startswith(m) for m in MARKERS)


def _fenced(text: str, pos: int) -> bool:
    """A call written in a fenced code block is documentation, not a call (the engine's notes make the same point)."""
    return text.count("```", 0, pos) % 2 == 1


def _arguments(region: str) -> dict:
    out = {}
    for m in _PARAM.finditer(region or ""):
        name = m.group(1) or m.group(2)
        value = m.group(3) or ""
        if value.startswith("\n"):
            value = value[1:]
        if value.endswith("\n"):
            value = value[:-1]
        out[name] = value                # the XML form carries text only: no type is invented here
    return out


def _end(block: str, closers) -> int:
    """Index just past the last closing tag among `closers` (-1 when none is there)."""
    best = -1
    for closer in closers:
        i = block.rfind(closer)
        if i >= 0:
            best = max(best, i + len(closer))
    return best


def _read(text: str, pos: int):
    """Parse one block starting at `pos` -> {name, arguments, start, end} or None."""
    seg = text[pos:]
    if seg.startswith("<tool_call"):
        stop = seg.find(CALL_END)
        block = seg if stop < 0 else seg[:stop + len(CALL_END)]
        head = _FUNCTION.search(block) or _INVOKE.search(block)
        if head is None:
            return None
        tail = stop + len(CALL_END) if stop >= 0 else _end(block, (FN_CLOSE, PARAM_CLOSE))
        if tail <= 0:
            return None
        return {"name": head.group(1), "arguments": _arguments(block[head.end():]), "start": pos, "end": pos + tail}
    if seg.startswith("<function="):
        head = _FUNCTION.match(seg)
        if head is None:
            return None
        tail = _end(seg, (FN_CLOSE, PARAM_CLOSE))
        if tail <= 0:
            return None
        return {"name": head.group(1), "arguments": _arguments(seg[head.end():tail]),
                "start": pos, "end": pos + tail}
    head = _INVOKE.match(seg)
    if head is None:
        return None
    tail = _end(seg, (INVOKE_CLOSE, PARAM_CLOSE))
    if tail <= 0:
        return None
    return {"name": head.group(1), "arguments": _arguments(seg[head.end():tail]), "start": pos, "end": pos + tail}


def find_call(text: str):
    """The first pseudo call in `text` outside a fenced block, or None. Never guesses a name or a value."""
    calls = find_calls(text)
    return calls[0] if calls else None


def find_calls(text: str) -> list:
    """Every pseudo call in `text`, in order, outside fenced code blocks. [] when there is none."""
    if not text:
        return []
    out, pos = [], 0
    while pos < len(text):
        m = _FIND.search(text, pos)
        if m is None:
            break
        if _fenced(text, m.start()):
            pos = m.end()
            continue
        call = _read(text, m.start())
        if call is None:
            pos = m.end()
            continue
        out.append(call)
        pos = call["end"]
    return out


def without_call(text: str, call) -> str:
    """`text` minus the block: what the client may still read as prose (usually nothing)."""
    return without_calls(text, [call]) if call else (text or "")


def without_calls(text: str, calls) -> str:
    """`text` minus every block, in order."""
    if not text or not calls:
        return text or ""
    out, pos = [], 0
    for call in calls:
        out.append(text[pos:call["start"]])
        pos = call["end"]
    out.append(text[pos:])
    return "".join(out).strip("\n")


def is_whole(text: str, call) -> bool:
    """True when the block IS the turn: nothing but whitespace around it."""
    return only_calls(text, [call]) if call else False


def only_calls(text: str, calls) -> bool:
    """True when `calls` are the whole turn: nothing but whitespace between them and around them.

    The measured failure was exactly that (646 characters, the block and nothing else). A block quoted inside prose
    is an explanation - "Example: <tool_call>…" is not a call, and the suite pins that since 0.3.26
    (tests/test_textual_recall.py: quotes, fenced examples and a trailing "this is an example" stay text).
    """
    if not calls:
        return False
    pos = 0
    for call in calls:
        if text[pos:call["start"]].strip():
            return False
        pos = call["end"]
    return not text[pos:].strip()


def resolve(name: str, declared, aliases=None):
    """The declared name this call should carry, or None. Pure function of the request's own tool list."""
    declared = declared or set()
    if not name:
        return None
    if name in declared:
        return name
    table = dict(DEFAULT_ALIASES)
    for k, v in (aliases or {}).items():
        if isinstance(k, str) and isinstance(v, str) and v:
            table[k] = v
    target = table.get(name) or table.get(name.lower())
    return target if target in declared else None


def to_tool_call(name: str, arguments: dict, call_id: str | None = None) -> dict:
    """The OpenAI tool_call the client runs, arguments as a JSON string like every other call."""
    return {"id": call_id or "call_" + uuid.uuid4().hex[:24], "type": "function",
            "function": {"name": name, "arguments": json.dumps(arguments or {}, ensure_ascii=False)}}

