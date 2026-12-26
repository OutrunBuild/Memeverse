#!/usr/bin/env python3
"""Antigravity PreToolUse adapter for Memeverse.

- run_command: delegates to the global Rust destructive-git-guard
  (~/.local/share/destructive-git-guard/block-destructive-git.sh) so we reuse
  the single source of truth shared with Claude Code / Codex / ZCode / Antigravity
  (four agent trees).
- read_file: mirrors .claude/settings.json Read(.env) / Read(.env.*) deny
  rules while allowing .env.example.
- invoke_subagent: blocks Workspace='branch'|'share' (worktrees must live
  under .worktrees/<name> so prepare-worktree-libs.sh finds lib/).
"""

import json
import os
import pathlib
import re
import subprocess
import sys
import time

REPO_LABEL = "Memeverse"
REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
GLOBAL_GUARD = pathlib.Path.home() / ".local/share/destructive-git-guard/block-destructive-git.sh"

MAX_SUBSTITUTION_DEPTH = 16
SEP_CHARS = ";|&()"
ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=")
SHELL_NAMES = {"bash", "sh", "dash", "zsh", "ksh"}
PROC_SUB_RE = re.compile(r"^__SG_PROC_SUB_(\d+)__$")
CMD_SUB_RE = re.compile(r"^__SG_CMD_SUB_(\d+)__$")
SUB_PLACEHOLDER_RE = re.compile(r"__SG_(?:CMD|PROC)_SUB_(\d+)__")

_WRAPPER_SPECS = {
    "env": {
        "long_value": {"--unset", "--chdir", "--split-string"},
        "short_value": set("uCS"),
        "positionals": 0,
    },
    "sudo": {
        "long_value": {
            "--user",
            "--group",
            "--host",
            "--prompt",
            "--close-from",
            "--command-timeout",
            "--role",
            "--type",
            "--chdir",
            "--other-user",
        },
        "short_value": set("ughpCTrtD"),
        "positionals": 0,
    },
    "command": {"long_value": set(), "short_value": set(), "positionals": 0},
    "exec": {"long_value": {"--argv0"}, "short_value": {"a"}, "positionals": 0},
    "nohup": {"long_value": set(), "short_value": set(), "positionals": 0},
    "time": {"long_value": {"--format", "--output"}, "short_value": set("fo"), "positionals": 0},
    "builtin": {"long_value": set(), "short_value": set(), "positionals": 0},
    "xargs": {
        "long_value": {
            "--replace",
            "--max-args",
            "--max-lines",
            "--max-procs",
            "--delimiter",
            "--eof",
            "--arg-file",
            "--max-chars",
            "--process-slot-var",
        },
        "short_value": set("ILnPsdEaJR"),
        "positionals": 0,
    },
    "timeout": {
        "long_value": {"--signal", "--kill-after"},
        "short_value": set("sk"),
        "positionals": 1,
    },
    "nice": {"long_value": {"--adjustment"}, "short_value": {"n"}, "positionals": 0},
    "ionice": {
        "long_value": {"--class", "--classdata", "--pid", "--pgid", "--uid"},
        "short_value": set("cnpPu"),
        "positionals": 0,
    },
    "stdbuf": {
        "long_value": {"--input", "--output", "--error"},
        "short_value": set("ioe"),
        "positionals": 0,
    },
    "flock": {
        "long_value": {"--timeout", "--conflict-exit-code", "--command"},
        "short_value": set("wEc"),
        "positionals": 1,
    },
}
_PREFIXES = set(_WRAPPER_SPECS)


class ShellLexError(Exception):
    pass


def deny(reason: str) -> dict:
    return {"decision": "deny", "reason": reason}


def is_blocked_env_path(path: str) -> bool:
    if not path:
        return False
    base = os.path.basename(path)
    return base == ".env" or (base.startswith(".env.") and base != ".env.example")


def _is_sep(tok: str) -> bool:
    return bool(tok) and all(c in SEP_CHARS for c in tok)


def _is_redir(tok: str) -> bool:
    return bool(tok) and ("<" in tok or ">" in tok) and all(c in "<>&|" for c in tok)


def _looks_like_forge(cmd: str) -> bool:
    return "forge" in cmd.lower()


def _decode_ansi_c(value: str, bash_printf_b: bool = False) -> str:
    out: list[str] = []
    simple = {
        "a": "\a",
        "b": "\b",
        "e": "\x1b",
        "E": "\x1b",
        "f": "\f",
        "n": "\n",
        "r": "\r",
        "t": "\t",
        "v": "\v",
        "\\": "\\",
        "'": "'",
        '"': '"',
        "?": "?",
    }
    digits = "0123456789abcdefABCDEF"
    i, n = 0, len(value)
    while i < n:
        c = value[i]
        if c != "\\":
            out.append(c)
            i += 1
            continue
        i += 1
        if i >= n:
            out.append("\\")
            break
        esc = value[i]
        i += 1
        if esc in simple:
            out.append(simple[esc])
            continue
        if esc == "x":
            j = i
            hex_digits = ""
            while j < n and len(hex_digits) < 2 and value[j] in digits:
                hex_digits += value[j]
                j += 1
            if hex_digits:
                out.append(chr(int(hex_digits, 16)))
                i = j
            else:
                out.append("\\x")
            continue
        if esc in ("u", "U"):
            need = 4 if esc == "u" else 8
            j = i
            hex_digits = ""
            while j < n and len(hex_digits) < need and value[j] in digits:
                hex_digits += value[j]
                j += 1
            if len(hex_digits) == need:
                try:
                    out.append(chr(int(hex_digits, 16)))
                    i = j
                    continue
                except (ValueError, OverflowError):
                    pass
            out.append("\\" + esc)
            continue
        if esc == "0" and bash_printf_b:
            octal = "0"
            j = i
            count = 0
            while j < n and count < 3 and value[j] in "01234567":
                octal += value[j]
                j += 1
                count += 1
            try:
                out.append(chr(int(octal, 8)))
            except (ValueError, OverflowError):
                out.append("\\" + octal)
            i = j
            continue
        if esc in "01234567":
            octal = esc
            j = i
            while j < n and len(octal) < 3 and value[j] in "01234567":
                octal += value[j]
                j += 1
            try:
                out.append(chr(int(octal, 8)))
            except (ValueError, OverflowError):
                out.append("\\" + octal)
            i = j
            continue
        if esc == "c":
            if i < n:
                out.append(chr(ord(value[i].upper()) ^ 0x40))
                i += 1
            else:
                out.append("\\c")
            continue
        out.append("\\" + esc)
    return "".join(out)


def _quote_single_for_shell(value: str) -> str:
    return "'" + value.replace("'", "'\\''") + "'"


def _decode_bash_escape(value: str) -> str:
    return _decode_ansi_c(value, bash_printf_b=True)


def _contains_shell_expansion(text: str) -> bool:
    """Return True when shell source contains an expansion outside single quotes."""
    i, n, q = 0, len(text), None
    while i < n:
        c = text[i]
        if q == "'":
            if c == "'":
                q = None
            i += 1
            continue
        if c == "\\" and i + 1 < n:
            i += 2
            continue
        if q == '"':
            if c == '"':
                q = None
                i += 1
                continue
            if c in "$`":
                return True
            i += 1
            continue
        if c in "'\"":
            q = c
            i += 1
            continue
        if c in "$`":
            return True
        if c in "<>" and i + 1 < n and text[i + 1] == "(":
            return True
        i += 1
    return False


def _shell_tokens(cmd: str) -> list[str]:
    tokens: list[str] = []
    buf: list[str] = []
    n = len(cmd)
    i = 0
    q = None
    token_started = False

    def flush() -> None:
        nonlocal token_started
        if token_started:
            tokens.append("".join(buf))
            buf.clear()
            token_started = False

    while i < n:
        c = cmd[i]
        if q == "'":
            token_started = True
            if c == "'":
                q = None
            else:
                buf.append(c)
            i += 1
            continue
        if q == '"':
            token_started = True
            if c == '"':
                q = None
                i += 1
            elif c == "\\" and i + 1 < n:
                nxt = cmd[i + 1]
                if nxt in ('"', "\\", "$", "`"):
                    buf.append(nxt)
                elif nxt != "\n":
                    buf.append("\\")
                    buf.append(nxt)
                i += 2
            else:
                buf.append(c)
                i += 1
            continue

        if c in " \t\r":
            flush()
            i += 1
            continue
        if c == "\n":
            flush()
            if tokens and not _is_sep(tokens[-1]):
                tokens.append(";")
            i += 1
            continue
        if c == "#" and not token_started:
            while i < n and cmd[i] != "\n":
                i += 1
            continue
        if c in "<>":
            flush()
            j = i + 1
            while j < n and cmd[j] in "<>&|":
                j += 1
            tokens.append(cmd[i:j])
            i = j
            continue
        if c in ";|&()":
            flush()
            j = i + 1
            while j < n and cmd[j] in ";|&()":
                j += 1
            tokens.append(cmd[i:j])
            i = j
            continue
        if c in "'\"":
            token_started = True
            q = c
            i += 1
            continue
        if c == "\\":
            if i + 1 < n:
                if cmd[i + 1] != "\n":
                    token_started = True
                    if cmd[i + 1] in SEP_CHARS or cmd[i + 1] in "<>":
                        buf.append("\\")
                    buf.append(cmd[i + 1])
                i += 2
            else:
                token_started = True
                buf.append("\\")
                i += 1
            continue

        token_started = True
        buf.append(c)
        i += 1

    if q is not None:
        raise ShellLexError("unterminated quote")
    flush()
    return tokens


def _read_sub(s: str, i: int) -> tuple[int, str]:
    if s[i] == "`":
        j = i + 1
        while j < len(s) and s[j] != "`":
            j += 2 if s[j] == "\\" and j + 1 < len(s) else 1
        return min(j + 1, len(s)), s[i + 1:j].replace("\\`", "`")
    j, depth, q = i + 2, 1, None
    while j < len(s):
        c = s[j]
        if q and c == q:
            q = None
            j += 1
        elif c == "\\" and q != "'" and j + 1 < len(s):
            j += 2
        elif not q and c in "'\"":
            q = c
            j += 1
        elif not q and c == "(":
            depth += 1
            j += 1
        elif not q and c == ")":
            depth -= 1
            if depth == 0:
                return j + 1, s[i + 2:j]
            j += 1
        else:
            j += 1
    return len(s), s[i + 2:]


def _extract_substitutions(cmd: str) -> tuple[str, list[str]]:
    out: list[str] = []
    subs: list[str] = []
    i, n, q = 0, len(cmd), None
    while i < n:
        c = cmd[i]
        if q == "'":
            out.append(c)
            q = None if c == "'" else q
            i += 1
        elif q == '"' and c == '"':
            out.append(c)
            q = None
            i += 1
        elif c == "\\" and i + 1 < n:
            if not q and cmd[i + 1] == "\n":
                i += 2
            else:
                out.append(cmd[i:i + 2])
                i += 2
        elif not q and c in "'\"":
            out.append(c)
            q = c
            i += 1
        elif not q and c == "#" and (i == 0 or cmd[i - 1] in " \t\n;|&()<>"):
            while i < n and cmd[i] != "\n":
                out.append(cmd[i])
                i += 1
        elif not q and cmd.startswith("$'", i):
            j = i + 2
            raw: list[str] = []
            while j < n:
                if cmd[j] == "\\" and j + 1 < n:
                    raw.append(cmd[j])
                    raw.append(cmd[j + 1])
                    j += 2
                    continue
                if cmd[j] == "'":
                    break
                raw.append(cmd[j])
                j += 1
            if j >= n:
                raise ShellLexError("unterminated ANSI-C quote")
            out.append(_quote_single_for_shell(_decode_ansi_c("".join(raw))))
            i = j + 1
        elif not q and c == "$" and i + 1 < n and cmd[i + 1] == '"':
            out.append('"')
            q = '"'
            i += 2
        elif q != "'" and (
            c == "`"
            or cmd.startswith("$(", i)
            or (not q and c in "<>" and i + 1 < n and cmd[i + 1] == "(")
        ):
            is_proc = not q and c in "<>" and i + 1 < n and cmd[i + 1] == "("
            i, sub = _read_sub(cmd, i)
            sub_index = len(subs)
            subs.append(sub)
            if is_proc:
                out.append(f"__SG_PROC_SUB_{sub_index}__")
            else:
                out.append(f"__SG_CMD_SUB_{sub_index}__")
        elif not q and c == "\n":
            out.append("\n")
            i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out), subs


def _skip_redir(tokens: list[str], i: int) -> int:
    n = len(tokens)
    start = i
    if tokens[i].isdigit() and i + 1 < n and _is_redir(tokens[i + 1]):
        i += 1
    if i < n and _is_redir(tokens[i]):
        j = i + 1
        if j < n and not _is_sep(tokens[j]):
            j += 1
        return j
    return start


def _option_consumes_next(flag: str, spec: dict) -> bool:
    long_value = spec.get("long_value", set())
    short_value = spec.get("short_value", set())
    if flag == "--":
        return False
    if flag.startswith("--"):
        if "=" in flag:
            return False
        return flag in long_value
    if flag.startswith("-") and len(flag) > 1:
        body = flag[1:]
        for idx, ch in enumerate(body):
            if ch in short_value:
                return idx == len(body) - 1
        return False
    return False


def _consume_options(tokens: list[str], j: int, spec: dict) -> int:
    n = len(tokens)
    while j < n:
        tok = tokens[j]
        if tok == "--":
            return j + 1
        if not tok.startswith("-") or tok == "-":
            break
        j += 2 if _option_consumes_next(tok, spec) else 1
    return j


def _consume_wrapper(tokens: list[str], i: int, base: str) -> int:
    spec = _WRAPPER_SPECS[base]
    n = len(tokens)
    j = _consume_options(tokens, i + 1, spec)
    if base == "flock":
        if j < n and not tokens[j].startswith("-"):
            j += 1
        while j < n and tokens[j].startswith("-") and tokens[j] != "-":
            tok = tokens[j]
            if tok == "--":
                j += 1
                break
            if tok in ("-c", "--command"):
                j += 2 if j + 1 < n else 1
            elif tok.startswith("--command=") or (tok.startswith("-c") and len(tok) > 2):
                j += 1
            else:
                j += 2 if _option_consumes_next(tok, spec) else 1
        return j
    positionals = spec.get("positionals", 0)
    for _ in range(positionals):
        if j < n:
            j += 1
    return j


def _skip_prefix(tokens: list[str], i: int) -> int:
    n = len(tokens)
    while i < n:
        tok = tokens[i]
        if not tok:
            i += 1
            continue
        if tok == "--":
            i += 1
            continue
        if ENV_ASSIGN_RE.match(tok):
            i += 1
            continue
        base = os.path.basename(tok)
        if base in _PREFIXES:
            new_i = _consume_wrapper(tokens, i, base)
            if new_i > i:
                i = new_i
                continue
        break
    return i


def _first_command_info(tokens: list[str]) -> tuple[int, str] | None:
    i = 0
    n = len(tokens)
    reserved = {
        "{", "}", "!", "if", "then", "elif", "else", "while", "until",
        "for", "select", "do", "case", "in", "function",
    }
    while i < n:
        skipped = _skip_redir(tokens, i)
        if skipped > i:
            i = skipped
            continue
        tok = tokens[i]
        if not tok:
            i += 1
            continue
        if tok in reserved:
            i += 1
            continue
        k = _skip_prefix(tokens, i)
        if k > i:
            i = k
            continue
        return i, os.path.basename(tok)
    return None


def _first_command_name(tokens: list[str]) -> str | None:
    info = _first_command_info(tokens)
    return info[1] if info else None


def _shell_tokens_maybe(text: str) -> list[str] | None:
    try:
        return _shell_tokens(text)
    except ShellLexError:
        return None


def _last_command_segment(prefix: str) -> str:
    seg_start = 0
    q = None
    i = 0
    while i < len(prefix):
        c = prefix[i]
        if q == "'":
            if c == "'":
                q = None
            i += 1
            continue
        if q == '"':
            if c == "\\" and i + 1 < len(prefix):
                i += 2
                continue
            if c == '"':
                q = None
                i += 1
                continue
            if c == "(" and i > 0 and prefix[i - 1] == "$":
                seg_start = i + 1
            i += 1
            continue
        if c == "\\" and i + 1 < len(prefix):
            i += 2
            continue
        if c in "'\"":
            q = c
            i += 1
            continue
        if c in ";|&":
            seg_start = i + 1
        elif c == "(":
            seg_start = i + 1
        i += 1
    return prefix[seg_start:]


def _tokens_shell_heredoc(tokens: list[str]) -> bool:
    info = _first_command_info(tokens)
    if not info:
        return False
    idx, name = info
    if name == "coproc":
        rest = tokens[idx + 1:]
        if not rest:
            return False
        if _tokens_shell_heredoc(rest):
            return True
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", rest[0]) and len(rest) > 1:
            return _tokens_shell_heredoc(rest[1:])
        return False
    if name not in SHELL_NAMES:
        return False
    j = idx + 1
    n = len(tokens)
    while j < n:
        tok = tokens[j]
        if tok == "--":
            break
        if tok.startswith("--"):
            if tok in ("--rcfile", "--init-file") and "=" not in tok:
                j += 2
            else:
                j += 1
            continue
        if tok in ("-", "+"):
            break
        if tok.startswith("+") and len(tok) > 1:
            body = tok[1:]
            consumes_next = False
            for pos, ch in enumerate(body):
                if ch in ("o", "O") and pos == len(body) - 1:
                    consumes_next = True
                    break
            j += 2 if consumes_next else 1
            continue
        if tok.startswith("-") and len(tok) > 1:
            body = tok[1:]
            consumes_next = False
            for pos, ch in enumerate(body):
                if ch == "c":
                    # A shell invoked with -c takes its script from the argument;
                    # a heredoc attached to it is stdin data, not script text.
                    return False
                if ch in ("o", "O"):
                    consumes_next = pos == len(body) - 1
                    break
            j += 2 if consumes_next else 1
            continue
        break
    return True


def _segment_is_shell(segment: str) -> bool:
    tokens = _shell_tokens_maybe(segment)
    if tokens is None:
        return False
    return _tokens_shell_heredoc(tokens)


def _resolve_heredoc_command_tokens(prefix: str, suffix: str, depth: int) -> tuple[list[str] | None, dict]:
    raw = prefix if prefix.strip() else suffix
    if not raw.strip():
        return None, {}
    try:
        cleaned, subs = _extract_substitutions(raw)
        tokens = _shell_tokens(cleaned)
    except ShellLexError:
        return None, {}
    last_start = 0
    for k in range(len(tokens) - 1, -1, -1):
        if _is_sep(tokens[k]):
            last_start = k + 1
            break
    seg = tokens[last_start:]
    guard = 0
    while seg and guard < MAX_SUBSTITUTION_DEPTH:
        info = _first_command_info(seg)
        if not info:
            break
        idx, name = info
        targets: list[int] = []
        if name == "coproc":
            rest = seg[idx + 1:]
            if rest:
                direct = _first_command_info(rest)
                if direct is not None:
                    targets.append(idx + 1 + direct[0])
                if len(rest) > 1 and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", rest[0]):
                    named = _first_command_info(rest[1:])
                    if named is not None:
                        targets.append(idx + 2 + named[0])
        else:
            targets.append(idx)
        target = next(
            (t for t in targets if 0 <= t < len(seg) and SUB_PLACEHOLDER_RE.search(seg[t])),
            None,
        )
        if target is None:
            break
        tok = seg[target]
        output, res = _placeholder_static_output(tok, depth + 1, subs)
        if res:
            return None, res
        if output is None or SUB_PLACEHOLDER_RE.search(output):
            # Fail closed: treat the unresolved command as potentially shell so its
            # heredoc body is inspected, even though this command is denied later.
            return ["bash"], {}
        seg = seg[:target] + output.split() + seg[target + 1:]
        guard += 1
    return seg, {}


def _heredoc_is_shell(prefix: str, suffix: str, depth: int) -> tuple[bool, dict]:
    seg, res = _resolve_heredoc_command_tokens(prefix, suffix, depth)
    if res:
        return False, res
    if seg is not None:
        return _tokens_shell_heredoc(seg), {}
    segment = _last_command_segment(prefix)
    if segment.strip():
        return _segment_is_shell(segment), {}
    return _segment_is_shell(suffix), {}


def _parse_heredoc_delimiter(line: str, start: int) -> tuple[str, int, bool] | None:
    n = len(line)
    i = start
    strip_tabs = False
    if i < n and line[i] == "-":
        strip_tabs = True
        i += 1
    while i < n and line[i] in " \t":
        i += 1
    if i >= n:
        return None
    out: list[str] = []
    saw_word = False
    while i < n:
        c = line[i]
        if c in " \t;|&<>()":
            break
        if c == "'":
            end = line.find("'", i + 1)
            if end == -1:
                return None
            out.append(line[i + 1:end])
            saw_word = True
            i = end + 1
            continue
        if c == '"':
            j = i + 1
            buf: list[str] = []
            while j < n and line[j] != '"':
                if line[j] == "\\" and j + 1 < n:
                    nxt = line[j + 1]
                    if nxt in ('"', "\\", "$", "`"):
                        buf.append(nxt)
                    elif nxt != "\n":
                        buf.append("\\")
                        buf.append(nxt)
                    j += 2
                    continue
                buf.append(line[j])
                j += 1
            if j >= n:
                return None
            out.append("".join(buf))
            saw_word = True
            i = j + 1
            continue
        if line.startswith("$'", i):
            j = i + 2
            raw: list[str] = []
            while j < n and line[j] != "'":
                if line[j] == "\\" and j + 1 < n:
                    raw.append(line[j])
                    raw.append(line[j + 1])
                    j += 2
                    continue
                raw.append(line[j])
                j += 1
            if j >= n:
                return None
            out.append(_decode_ansi_c("".join(raw)))
            saw_word = True
            i = j + 1
            continue
        if c == "\\":
            if i + 1 >= n:
                return None
            out.append(line[i + 1])
            saw_word = True
            i += 2
            continue
        if c == "$":
            # Unexpanded variable in a heredoc delimiter cannot be inspected reliably.
            return None
        out.append(c)
        saw_word = True
        i += 1
    if not saw_word:
        return None
    return "".join(out), i, strip_tabs


def _find_heredoc_ops(line: str, start_q: str | None = None) -> tuple[list[tuple[str, str, str, bool]], str | None]:
    ops: list[tuple[str, str, str, bool]] = []
    n = len(line)
    i = 0
    q = start_q
    while i < n:
        c = line[i]
        if q == "'":
            if c == "'":
                q = None
            i += 1
            continue
        if q == '"':
            if c == "\\" and i + 1 < n:
                i += 2
                continue
            if c == '"':
                q = None
            i += 1
            continue
        if c == "\\" and i + 1 < n:
            i += 2
            continue
        if c in "'\"":
            q = c
            i += 1
            continue
        if c == "#" and (i == 0 or line[i - 1] in " \t;|&()<>"):
            break
        if line.startswith("((", i):
            depth = 2
            i += 2
            while i < n and depth > 0:
                if line[i] == "(":
                    depth += 1
                elif line[i] == ")":
                    depth -= 1
                i += 1
            continue
        if c == "<" and i + 1 < n and line[i + 1] == "<" and not (i + 2 < n and line[i + 2] == "<"):
            parsed = _parse_heredoc_delimiter(line, i + 2)
            if parsed is not None:
                delim, end_off, strip_tabs = parsed
                ops.append((line[:i], line[end_off:], delim, strip_tabs))
                i = end_off
                continue
        i += 1
    return ops, q


def _process_heredocs(cmd: str, depth: int) -> tuple[str, dict]:
    lines = cmd.split("\n")
    out_lines: list[str] = []
    i = 0
    n = len(lines)
    q: str | None = None
    while i < n:
        line = lines[i]
        ops, q = _find_heredoc_ops(line, q)
        out_lines.append(line)
        if not ops:
            i += 1
            continue
        cursor = i + 1
        pending_bodies: list[tuple[list[str], bool]] = []
        all_closed = True
        for prefix, suffix, delim, strip_tabs in ops:
            is_shell, heredoc_class_res = _heredoc_is_shell(prefix, suffix, depth)
            if heredoc_class_res:
                return "", heredoc_class_res
            scan = cursor
            body: list[str] = []
            found = False
            while scan < n:
                candidate = lines[scan]
                compare = candidate.lstrip("\t") if strip_tabs else candidate
                if compare == delim:
                    found = True
                    break
                body.append(candidate)
                scan += 1
            if not found:
                all_closed = False
                break
            pending_bodies.append((body, is_shell))
            cursor = scan + 1
        if not all_closed:
            # Do not silently swallow lines after an unclosed heredoc; keep inspecting them.
            i += 1
            continue
        for body, is_shell in pending_bodies:
            if is_shell and body:
                res = check_raw_forge_compile("\n".join(body), depth + 1)
                if res:
                    return "", res
        i = cursor
    return "\n".join(out_lines), {}


def _check_prefix_snippets(tokens: list[str], start: int, end: int, depth: int) -> dict:
    env_spec = _WRAPPER_SPECS["env"]
    for j in range(start, end):
        base = os.path.basename(tokens[j])
        if base == "env":
            m = j + 1
            while m < end and tokens[m].startswith("-") and tokens[m] != "-":
                flag = tokens[m]
                if flag == "--":
                    break
                value = None
                if flag in ("-S", "--split-string"):
                    if m + 1 < end:
                        value = tokens[m + 1]
                        m += 2
                    else:
                        m += 1
                elif flag.startswith("-S") and len(flag) > 2:
                    value = flag[2:]
                    m += 1
                elif flag.startswith("--split-string="):
                    value = flag.split("=", 1)[1]
                    m += 1
                else:
                    m += 2 if _option_consumes_next(flag, env_spec) else 1
                if value is not None:
                    res = check_raw_forge_compile(value, depth + 1)
                    if res:
                        return res
        elif base == "flock":
            for m in range(j + 1, end):
                tok = tokens[m]
                value = None
                if tok in ("-c", "--command"):
                    if m + 1 < end:
                        value = tokens[m + 1]
                elif tok.startswith("--command="):
                    value = tok.split("=", 1)[1]
                elif tok.startswith("-c") and len(tok) > 2 and not tok.startswith("--"):
                    value = tok[2:]
                if value is not None:
                    res = check_raw_forge_compile(value, depth + 1)
                    if res:
                        return res
    return {}


def _printf_static_output(fmt: str, rest: list[str]) -> str | None:
    out: list[str] = []
    buf: list[str] = []
    i, n = 0, len(fmt)
    arg_i = 0
    while i < n:
        c = fmt[i]
        if c == "%":
            if i + 1 < n and fmt[i + 1] == "%":
                buf.append("%")
                i += 2
                continue
            if i + 1 < n and fmt[i + 1] in ("s", "b"):
                if buf:
                    out.append(_decode_ansi_c("".join(buf)))
                    buf = []
                val = rest[arg_i] if arg_i < len(rest) else ""
                arg_i += 1
                out.append(val if fmt[i + 1] == "s" else _decode_bash_escape(val))
                i += 2
                continue
            return None
        if c == "\\":
            buf.append(c)
            i += 1
            if i < n:
                buf.append(fmt[i])
                i += 1
            continue
        buf.append(c)
        i += 1
    if buf:
        out.append(_decode_ansi_c("".join(buf)))
    if arg_i < len(rest):
        return None
    return "".join(out)


def _producer_script_candidates(sub_content: str) -> tuple[list[str] | None, str | None]:
    stripped = sub_content.strip()
    if stripped.startswith("$(") or stripped.startswith("`"):
        end, _ = _read_sub(stripped, 0)
        if end == len(stripped):
            # The producer is itself a command substitution; its inner commands are
            # recursively inspected by check_raw_forge_compile at the caller.
            return [""], None
    if _contains_shell_expansion(sub_content):
        return None, "command substitution producer contains an uninspectable shell expansion"
    tokens = _shell_tokens_maybe(sub_content)
    if tokens is None:
        return None, "malformed shell syntax in command substitution producer"
    if any(_is_sep(tok) for tok in tokens):
        return None, "compound or piped command substitution producer"
    for tok in tokens:
        if SUB_PLACEHOLDER_RE.search(tok):
            return None, "unresolved command substitution in producer"
    info = _first_command_info(tokens)
    if not info:
        return None, "empty or unrecognized command substitution producer"
    idx, name = info
    if name not in ("echo", "printf"):
        return None, f"command substitution producer '{name}' cannot be inspected safely"
    end = len(tokens)
    args: list[str] = []
    echo_e = False
    j = idx + 1
    while j < end:
        skipped = _skip_redir(tokens, j)
        if skipped > j:
            j = skipped
            continue
        tok = tokens[j]
        if SUB_PLACEHOLDER_RE.search(tok):
            return None, "unresolved command substitution in producer"
        if name == "echo" and len(tok) > 1 and tok[0] == "-" and all(ch in "neE" for ch in tok[1:]):
            if "e" in tok[1:]:
                echo_e = True
            if "E" in tok[1:]:
                echo_e = False
            j += 1
            continue
        args.append(tok)
        j += 1
    if name == "printf":
        if args and args[0] == "--":
            args = args[1:]
        if args and args[0].startswith("-") and args[0] != "-":
            return None, "printf options in command substitution producer cannot be inspected safely"
        if not args:
            return [""], None
        output = _printf_static_output(args[0], args[1:])
        if output is None:
            return None, "printf production cannot be inspected safely"
        return [output], None
    decoded_args = [_decode_bash_escape(arg) for arg in args] if echo_e else list(args)
    actual = " ".join(decoded_args)
    candidates: list[str] = [actual]
    candidates.extend(args)
    expanded: list[str] = []
    for candidate in candidates:
        expanded.append(candidate)
        expanded.append(candidate.replace("\\n", "\n").replace("\\t", " "))
        if echo_e:
            expanded.append(_decode_bash_escape(candidate))
    for arg in args:
        if echo_e:
            expanded.append(_decode_bash_escape(arg))
    seen: set[str] = set()
    unique: list[str] = []
    for candidate in expanded:
        if candidate not in seen:
            seen.add(candidate)
            unique.append(candidate)
    return unique, None


def _validate_script_candidates(sub_content: str, depth: int) -> tuple[str | None, dict]:
    candidates, reason = _producer_script_candidates(sub_content)
    if candidates is None:
        return None, deny(
            f"{REPO_LABEL}: {reason}; refusing command."
        )
    for candidate in candidates:
        if not candidate:
            continue
        if _contains_shell_expansion(candidate):
            return None, deny(
                f"{REPO_LABEL}: command substitution output contains an uninspectable shell expansion; refusing command."
            )
        res = check_raw_forge_compile(candidate, depth + 1)
        if res:
            return None, res
    return (candidates[0] if candidates else ""), {}


def _check_process_sub_script(sub_content: str, depth: int) -> dict:
    _, res = _validate_script_candidates(sub_content, depth)
    return res


def _placeholder_static_output(arg: str, depth: int, subs: list[str] | None) -> tuple[str | None, dict]:
    for pattern in (PROC_SUB_RE, CMD_SUB_RE):
        match = pattern.fullmatch(arg)
        if match and subs is not None:
            idx = int(match.group(1))
            if 0 <= idx < len(subs):
                return _validate_script_candidates(subs[idx], depth)
    return None, {}


def _check_script_argument(arg: str, depth: int, subs: list[str] | None) -> dict:
    for pattern in (PROC_SUB_RE, CMD_SUB_RE):
        match = pattern.fullmatch(arg)
        if match:
            if subs is not None:
                idx = int(match.group(1))
                if 0 <= idx < len(subs):
                    return _check_process_sub_script(subs[idx], depth)
            break
    if SUB_PLACEHOLDER_RE.search(arg):
        return deny(
            f"{REPO_LABEL}: command substitution embedded in shell script source cannot be inspected safely; refusing command."
        )
    return check_raw_forge_compile(arg, depth + 1)


def _check_env_invocation(tokens: list[str], i: int, depth: int, subs: list[str] | None) -> dict:
    env_spec = _WRAPPER_SPECS["env"]
    n = len(tokens)
    j = i + 1
    while j < n and tokens[j].startswith("-") and tokens[j] != "-":
        tok = tokens[j]
        if tok == "--":
            break
        value = None
        next_index = None
        if tok in ("-S", "--split-string"):
            if j + 1 < n:
                value = tokens[j + 1]
                next_index = j + 2
                j += 2
            else:
                j += 1
        elif tok.startswith("-S") and len(tok) > 2:
            value = tok[2:]
            next_index = j + 1
            j += 1
        elif tok.startswith("--split-string="):
            value = tok.split("=", 1)[1]
            next_index = j + 1
            j += 1
        else:
            j += 2 if _option_consumes_next(tok, env_spec) else 1
        if value is not None:
            try:
                split_tokens = _shell_tokens(value)
            except ShellLexError:
                if _looks_like_forge(value):
                    return deny(
                        f"{REPO_LABEL}: malformed env -S string; refusing forge command."
                    )
                continue
            end = next_index if next_index is not None else j
            while end < n and not _is_sep(tokens[end]):
                end += 1
            remaining = tokens[next_index:end] if next_index is not None else []
            combined = split_tokens + remaining
            res = _check_tokens(combined, depth + 1, subs)
            if res:
                return res
    return {}


_WATCH_SPEC = {
    "long_value": {"--interval", "--equexit"},
    "short_value": {"n", "q"},
    "positionals": 0,
}


def _check_watch_invocation(tokens: list[str], i: int, depth: int, subs: list[str] | None) -> dict:
    n = len(tokens)
    j = _consume_options(tokens, i + 1, _WATCH_SPEC)
    direct_exec = any(tok in ("-x", "--exec") for tok in tokens[i + 1:j])
    end = j
    while end < n and not _is_sep(tokens[end]):
        end += 1
    args = tokens[j:end]
    if not args:
        return {}
    if direct_exec:
        res = _check_tokens(args, depth + 1, subs)
        if res:
            return res
    expanded: list[str] = []
    for arg in args:
        res = _check_script_argument(arg, depth + 1, subs)
        if res:
            return res
        if SUB_PLACEHOLDER_RE.search(arg):
            static_output, _ = _placeholder_static_output(arg, depth, subs)
            expanded.append(static_output if static_output is not None else arg)
        else:
            expanded.append(arg)
    script = " ".join(expanded)
    res = check_raw_forge_compile(script, depth + 1)
    if res:
        return res
    return {}


def _check_find_invocation(tokens: list[str], i: int, depth: int, subs: list[str] | None) -> dict:
    n = len(tokens)
    j = i + 1
    while j < n:
        tok = tokens[j]
        if _is_sep(tok):
            break
        if tok in ("-exec", "-execdir", "-ok", "-okdir"):
            start = j + 1
            end = start
            while end < n and not _is_sep(tokens[end]) and tokens[end] not in ("+", "\\;", ";"):
                end += 1
            if start < end:
                res = _check_tokens(tokens[start:end], depth + 1, subs)
                if res:
                    return res
            j = end + 1 if end < n else end
            continue
        j += 1
    return {}


def _is_command_query(tokens: list[str], i: int) -> bool:
    if os.path.basename(tokens[i]) != "command":
        return False
    n = len(tokens)
    j = i + 1
    while j < n and not _is_sep(tokens[j]):
        tok = tokens[j]
        if tok == "--":
            return False
        if tok in ("-v", "-V"):
            return True
        if tok.startswith("-") and not tok.startswith("--"):
            if any(ch in tok[1:] for ch in "vV"):
                return True
            j += 1
            continue
        if tok.startswith("--"):
            j += 1
            continue
        return False
    return False


def _check_command_option_invocation(
    tokens: list[str],
    i: int,
    depth: int,
    flags: set[str],
    short_value: set[str] | None = None,
    short_optional: set[str] | None = None,
    long_value: set[str] | None = None,
) -> dict:
    n = len(tokens)
    short_value = set(short_value or ())
    short_optional = set(short_optional or ())
    long_value = set(long_value or ())
    cmd_short = {flag[1:] for flag in flags if flag.startswith("-") and not flag.startswith("--") and len(flag) == 2}
    cmd_long = {flag for flag in flags if flag.startswith("--")}
    j = i + 1
    while j < n and not _is_sep(tokens[j]):
        tok = tokens[j]
        if tok == "--":
            break
        values: list[str] = []
        next_j = j + 1
        if tok.startswith("--"):
            if tok in cmd_long:
                if j + 1 < n and not _is_sep(tokens[j + 1]):
                    values.append(tokens[j + 1])
                    next_j = j + 2
            else:
                matched_long = False
                for flag in cmd_long:
                    if tok.startswith(flag + "="):
                        values.append(tok.split("=", 1)[1])
                        matched_long = True
                        break
                if not matched_long and "=" not in tok and tok in long_value:
                    if j + 1 < n and not _is_sep(tokens[j + 1]):
                        next_j = j + 2
        elif tok.startswith("-") and len(tok) > 1:
            chars = tok[1:]
            consumed_next = False
            pos = 0
            while pos < len(chars):
                ch = chars[pos]
                rest = chars[pos + 1:]
                if ch in cmd_short:
                    if rest:
                        values.append(rest)
                    elif j + 1 < n and not _is_sep(tokens[j + 1]):
                        values.append(tokens[j + 1])
                        consumed_next = True
                    break
                if ch in short_value:
                    if not rest and j + 1 < n and not _is_sep(tokens[j + 1]):
                        consumed_next = True
                    break
                if ch in short_optional:
                    if rest:
                        break
                    pos += 1
                    continue
                pos += 1
            next_j = j + 1 + (1 if consumed_next else 0)
        for value in values:
            res = check_raw_forge_compile(value, depth + 1)
            if res:
                return res
        j = next_j
    return {}


def _resolve_forge_subcommand(tokens: list[str], k: int) -> tuple[str | None, list[str]]:
    n = len(tokens)
    while k < n:
        skipped = _skip_redir(tokens, k)
        if skipped > k:
            k = skipped
            continue
        tok = tokens[k]
        if tok == "--":
            k += 1
            break
        if tok in ("-h", "--help", "-V", "--version"):
            return None, []
        if tok in ("--json", "--md", "-q", "--quiet", "--verbosity"):
            k += 1
            continue
        if re.fullmatch(r"-[qv]+", tok):
            k += 1
            continue
        if re.fullmatch(r"-j.+", tok) or any(
            tok.startswith(prefix)
            for prefix in ("--jobs=", "--threads=", "--profile=", "--color=")
        ):
            k += 1
            continue
        if tok in ("-j", "--jobs", "--threads", "--profile", "--color"):
            k += 2
            continue
        if tok.startswith("-"):
            k += 1
            continue
        break
    if k >= n:
        return None, []
    sub = tokens[k]
    normalized = {"b": "build", "t": "test"}.get(sub, sub)
    rest: list[str] = []
    for tok in tokens[k + 1:]:
        if _is_sep(tok):
            break
        rest.append(tok)
    return normalized, rest


def _pipeline_upstream_tokens(tokens: list[str], i: int) -> tuple[list[str], bool]:
    start = i
    while start > 0 and not _is_sep(tokens[start - 1]):
        start -= 1
    if start > 0 and tokens[start - 1] in ("|", "|&"):
        pipe_idx = start - 1
        up_start = pipe_idx
        while up_start > 0 and not _is_sep(tokens[up_start - 1]):
            up_start -= 1
        return tokens[up_start:pipe_idx], True
    return [], False


def _check_shell_invocation(tokens: list[str], i: int, depth: int, subs: list[str] | None) -> dict:
    n = len(tokens)
    j = i + 1
    has_c = False
    while j < n:
        tok = tokens[j]
        if tok == "--":
            j += 1
            break
        if tok.startswith("--"):
            if tok in ("--rcfile", "--init-file") and "=" not in tok:
                j += 2
            else:
                j += 1
            continue
        if tok in ("-", "+"):
            break
        if tok.startswith("-") or tok.startswith("+"):
            body = tok[1:]
            is_minus = tok.startswith("-")
            consumes_next = False
            for idx, ch in enumerate(body):
                if is_minus and ch == "c":
                    has_c = True
                if ch in ("o", "O"):
                    consumes_next = idx == len(body) - 1
                    break
            j += 2 if consumes_next else 1
            continue
        break
    if has_c:
        if j < n and not _is_sep(tokens[j]):
            res = _check_script_argument(tokens[j], depth + 1, subs)
            if res:
                return res
        return {}
    if j < n and not _is_sep(tokens[j]) and tokens[j] != "<<<" and not _is_redir(tokens[j]):
        res = _check_script_argument(tokens[j], depth + 1, subs)
        if res:
            return res
        return {}
    start = i
    while start > 0 and not _is_sep(tokens[start - 1]):
        start -= 1
    end = i + 1
    while end < n and not _is_sep(tokens[end]):
        end += 1
    for k in range(start, end):
        tok = tokens[k]
        if tok == "<<<":
            if k + 1 < end and not _is_redir(tokens[k + 1]):
                res = _check_script_argument(tokens[k + 1], depth + 1, subs)
                if res:
                    return res
            continue
        if tok.startswith("<<"):
            continue
        if tok == "<":
            nxt = tokens[k + 1] if k + 1 < end else None
            if nxt is None or _is_sep(nxt) or _is_redir(nxt):
                return deny(
                    f"{REPO_LABEL}: shell input redirection without an inspectable script source; refusing command."
                )
            if SUB_PLACEHOLDER_RE.search(nxt):
                res = _check_script_argument(nxt, depth + 1, subs)
                if res:
                    return res
            else:
                return deny(
                    f"{REPO_LABEL}: shell reads an uninspectable input file '{nxt}'; refusing command."
                )
    upstream, has_pipe = _pipeline_upstream_tokens(tokens, i)
    if has_pipe:
        if not upstream:
            return deny(
                f"{REPO_LABEL}: shell pipeline input cannot be inspected safely; refusing command."
            )
        for tok in upstream:
            if SUB_PLACEHOLDER_RE.search(tok) or "$" in tok or "`" in tok:
                return deny(
                    f"{REPO_LABEL}: shell pipeline producer contains an uninspectable expansion; refusing command."
                )
        pipeline_script = " ".join(_quote_single_for_shell(tok) for tok in upstream)
        res = _check_process_sub_script(pipeline_script, depth + 1)
        if res:
            return res
    return {}


def _check_trap_invocation(
    tokens: list[str], i: int, depth: int, subs: list[str] | None
) -> dict:
    n = len(tokens)
    end = i + 1
    while end < n and not _is_sep(tokens[end]):
        end += 1
    j = i + 1
    while j < end:
        tok = tokens[j]
        if tok == "--":
            j += 1
            break
        if tok == "-" or not tok.startswith("-"):
            break
        body = tok[1:]
        if tok in ("-p", "-l") or (body and all(ch in "pl" for ch in body)):
            return {}
        return deny(
            f"{REPO_LABEL}: trap option '{tok}' cannot be inspected safely; refusing command."
        )
    for k in range(j, end):
        arg = tokens[k]
        if not arg:
            continue
        res = _check_script_argument(arg, depth + 1, subs)
        if res:
            return res
    return {}


def _check_coproc_invocation(
    tokens: list[str], i: int, depth: int, subs: list[str] | None
) -> dict:
    n = len(tokens)
    end = i + 1
    while end < n and not _is_sep(tokens[end]):
        end += 1
    rest = tokens[i + 1:end]
    if not rest:
        return {}
    res = _check_tokens(rest, depth + 1, subs)
    if res:
        return res
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", rest[0]) and len(rest) > 1:
        res = _check_tokens(rest[1:], depth + 1, subs)
        if res:
            return res
    return {}


def _check_tokens(tokens: list[str], depth: int, subs: list[str] | None = None) -> dict:
    cmd_pos = True
    if_depth = 0
    loop_depth = 0
    case_depth = 0
    i = 0
    n = len(tokens)
    while i < n:
        tok = tokens[i]
        if not tok:
            i += 1
            continue
        if _is_sep(tok):
            cmd_pos = True
            i += 1
            continue
        skipped = _skip_redir(tokens, i)
        if skipped > i:
            i = skipped
            continue
        if not cmd_pos:
            i += 1
            continue

        if tok == "{":
            i += 1
            continue
        if tok == "}":
            cmd_pos = False
            i += 1
            continue
        if tok == "!":
            i += 1
            continue
        if tok == "if":
            if_depth += 1
            i += 1
            continue
        if tok in ("then", "elif", "else") and if_depth > 0:
            i += 1
            continue
        if tok == "fi":
            if if_depth > 0:
                if_depth -= 1
            cmd_pos = False
            i += 1
            continue
        if tok in ("while", "until"):
            loop_depth += 1
            i += 1
            continue
        if tok in ("for", "select"):
            loop_depth += 1
            cmd_pos = False
            i += 1
            continue
        if tok == "do" and loop_depth > 0:
            i += 1
            continue
        if tok == "done":
            if loop_depth > 0:
                loop_depth -= 1
            cmd_pos = False
            i += 1
            continue
        if tok == "case":
            case_depth += 1
            cmd_pos = False
            i += 1
            continue
        if tok == "esac":
            if case_depth > 0:
                case_depth -= 1
            cmd_pos = False
            i += 1
            continue
        if tok == "function":
            i += 2
            continue
        if tok == "coproc":
            res = _check_coproc_invocation(tokens, i, depth, subs)
            if res:
                return res
            end = i + 1
            while end < n and not _is_sep(tokens[end]):
                end += 1
            i = end
            cmd_pos = False
            continue
        if tok == "trap":
            res = _check_trap_invocation(tokens, i, depth, subs)
            if res:
                return res
            end = i + 1
            while end < n and not _is_sep(tokens[end]):
                end += 1
            i = end
            cmd_pos = False
            continue

        base = os.path.basename(tok)
        if base == "command" and _is_command_query(tokens, i):
            while i < n and not _is_sep(tokens[i]):
                i += 1
            continue
        if base == "env":
            res = _check_env_invocation(tokens, i, depth, subs)
            if res:
                return res

        k = _skip_prefix(tokens, i)
        if k > i:
            res = _check_prefix_snippets(tokens, i, k, depth)
            if res:
                return res
            i = k
            continue

        if SUB_PLACEHOLDER_RE.search(tok):
            if not (PROC_SUB_RE.fullmatch(tok) or CMD_SUB_RE.fullmatch(tok)):
                res = _check_script_argument(tok, depth + 1, subs)
                if res:
                    return res
                return deny(
                    f"{REPO_LABEL}: command substitution embedded in command name cannot be inspected safely; refusing command."
                )
            output, res = _placeholder_static_output(tok, depth, subs)
            if res:
                return res
            if output is None:
                return deny(
                    f"{REPO_LABEL}: command position command substitution cannot be statically inspected; refusing command."
                )
            if SUB_PLACEHOLDER_RE.search(output):
                return deny(
                    f"{REPO_LABEL}: command substitution output contains an unresolved placeholder; refusing command."
                )
            tokens = tokens[:i] + output.split() + tokens[i + 1:]
            n = len(tokens)
            continue

        base = os.path.basename(tok)
        if base in SHELL_NAMES:
            res = _check_shell_invocation(tokens, i, depth, subs)
            if res:
                return res
            cmd_pos = False
        elif base == "forge":
            sub, rest = _resolve_forge_subcommand(tokens, i + 1)
            if sub in ("build", "compile", "test"):
                before_dd = rest[:rest.index("--")] if "--" in rest else rest
                if not any(t in ("-h", "--help") for t in before_dd):
                    if not (sub == "test" and "--list" in before_dd):
                        return deny(
                            f"{REPO_LABEL}: raw `forge {sub}` is blocked to protect the incremental via_ir cache. "
                            f"Run `bash script/harness/forge-serialize.sh {sub} ...` instead."
                        )
            cmd_pos = False
        elif base == "watch":
            res = _check_watch_invocation(tokens, i, depth, subs)
            if res:
                return res
            cmd_pos = False
        elif base == "find":
            res = _check_find_invocation(tokens, i, depth, subs)
            if res:
                return res
            cmd_pos = False
        elif base == "su":
            res = _check_command_option_invocation(
                tokens,
                i,
                depth,
                {"-c", "--command", "--session-command"},
                short_value={"g", "G", "s", "w"},
                long_value={"--group", "--supp-group", "--shell", "--whitelist-environment"},
            )
            if res:
                return res
            cmd_pos = False
        elif base == "script":
            res = _check_command_option_invocation(
                tokens,
                i,
                depth,
                {"-c", "--command"},
                short_value={"I", "O", "B", "T", "m", "E", "o"},
                short_optional={"t"},
                long_value={"--log-in", "--log-out", "--log-io", "--log-timing", "--logging-format", "--echo", "--output-limit"},
            )
            if res:
                return res
            cmd_pos = False
        elif base in ("source", "."):
            end = i + 1
            while end < n and not _is_sep(tokens[end]):
                end += 1
            for j in range(i + 1, end):
                if SUB_PLACEHOLDER_RE.search(tokens[j]):
                    res = _check_script_argument(tokens[j], depth + 1, subs)
                    if res:
                        return res
            cmd_pos = False
        elif base == "eval":
            end = i + 1
            while end < n and not _is_sep(tokens[end]):
                end += 1
            expanded: list[str] = []
            for j in range(i + 1, end):
                tok = tokens[j]
                if SUB_PLACEHOLDER_RE.search(tok):
                    res = _check_script_argument(tok, depth + 1, subs)
                    if res:
                        return res
                    static_output, _ = _placeholder_static_output(tok, depth, subs)
                    expanded.append(static_output if static_output is not None else tok)
                else:
                    expanded.append(tok)
            script = " ".join(expanded)
            if script:
                res = check_raw_forge_compile(script, depth + 1)
                if res:
                    return res
            cmd_pos = False
        else:
            cmd_pos = False
        i += 1
    return {}


def check_raw_forge_compile(cmd: str, depth: int = 0) -> dict:
    if not cmd:
        return {}
    if depth >= MAX_SUBSTITUTION_DEPTH:
        if _looks_like_forge(cmd):
            return deny(
                f"{REPO_LABEL}: nested shell command depth limit exceeded while inspecting a forge invocation."
            )
        return {}
    stripped, heredoc_res = _process_heredocs(cmd, depth)
    if heredoc_res:
        return heredoc_res
    try:
        cleaned, subs = _extract_substitutions(stripped)
        for sub in subs:
            res = check_raw_forge_compile(sub, depth + 1)
            if res:
                return res
        tokens = _shell_tokens(cleaned)
    except ShellLexError:
        if _looks_like_forge(cmd):
            return deny(
                f"{REPO_LABEL}: malformed shell quoting; refusing command that appears to invoke forge."
            )
        return {}
    return _check_tokens(tokens, depth, subs)


def check_with_global_guard(cmd: str) -> dict:
    if not cmd or not GLOBAL_GUARD.is_file():
        return {}
    proc = subprocess.run(
        ["bash", str(GLOBAL_GUARD)],
        cwd=str(REPO_ROOT),
        input=json.dumps({"tool_input": {"command": cmd}}),
        capture_output=True,
        text=True,
        timeout=8,
        check=False,
    )
    out = proc.stdout.strip()
    if not out:
        return {}
    first_line = out.splitlines()[0]
    try:
        data = json.loads(first_line)
    except json.JSONDecodeError:
        return {}
    hook_out = data.get("hookSpecificOutput") or {}
    if hook_out.get("permissionDecision") == "deny":
        return deny(str(hook_out.get("permissionDecisionReason") or f"{REPO_LABEL}: blocked by destructive-git-guard."))
    return {}


def _collect_workspaces(value) -> list[str]:
    workspaces: list[str] = []
    if isinstance(value, str):
        return [value]
    if isinstance(value, dict):
        for key, child in value.items():
            if isinstance(key, str) and key.lower() == "workspace" and isinstance(child, str):
                workspaces.append(child)
            else:
                workspaces.extend(_collect_workspaces(child))
    elif isinstance(value, list):
        for item in value:
            workspaces.extend(_collect_workspaces(item))
    return workspaces


def evaluate(payload: dict) -> dict:
    tool_call = payload.get("toolCall") or {}
    name = tool_call.get("name") or ""
    args = tool_call.get("args") or {}

    if name == "read_file":
        path = str(args.get("Path") or "")
        if is_blocked_env_path(path):
            return deny(f"{REPO_LABEL}: reading secret env file '{os.path.basename(path)}' is blocked.")
        return {}

    if name == "invoke_subagent":
        workspaces = _collect_workspaces(args.get("Workspace"))
        workspaces.extend(_collect_workspaces(args.get("Subagents")))
        for workspace in workspaces:
            if workspace in {"branch", "share"}:
                return deny(
                    f"{REPO_LABEL} forbids invoke_subagent(Workspace={workspace!r}) because "
                    "tool-managed worktrees sit outside .worktrees/ and lack lib/. "
                    "Use Workspace='inherit', or run `git worktree add .worktrees/<name>` manually."
                )
        return {}

    if name == "run_command":
        cmd = str(args.get("CommandLine") or "")
        forge_res = check_raw_forge_compile(cmd)
        if forge_res:
            return forge_res
        return check_with_global_guard(cmd)

    return {}


def _run_cmd(command: str) -> dict:
    return {"toolCall": {"name": "run_command", "args": {"CommandLine": command}}}


def self_test() -> int:
    cases: list[tuple[str, dict, str]] = [
        ("block read .env", {"toolCall": {"name": "read_file", "args": {"Path": "/repo/.env"}}}, "deny"),
        ("block read .env.local", {"toolCall": {"name": "read_file", "args": {"Path": "/repo/.env.local"}}}, "deny"),
        ("allow read .env.example", {"toolCall": {"name": "read_file", "args": {"Path": "/repo/.env.example"}}}, "allow"),
        ("block subagent branch", {"toolCall": {"name": "invoke_subagent", "args": {"Workspace": "branch"}}}, "deny"),
        ("block subagent share", {"toolCall": {"name": "invoke_subagent", "args": {"Workspace": "share"}}}, "deny"),
        ("allow subagent inherit", {"toolCall": {"name": "invoke_subagent", "args": {"Workspace": "inherit"}}}, "allow"),
        ("block subagents array branch", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": [{"Workspace": "branch"}]}}}, "deny"),
        ("block subagents array share", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": [{"Workspace": "share"}]}}}, "deny"),
        ("block subagents array mixed", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": [{"Workspace": "inherit"}, {"Workspace": "branch"}]}}}, "deny"),
        ("allow subagents array inherit", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": [{"Workspace": "inherit"}]}}}, "allow"),
        ("allow subagents default inherit", {"toolCall": {"name": "invoke_subagent", "args": {}}}, "allow"),
        ("block subagents workspace key map shape", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": {"Workspace": "share"}}}}, "deny"),
        ("block subagents nested reviewer branch", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": {"reviewer": {"Workspace": "branch"}}}}}, "deny"),
        ("block subagents Prompt key-collision branch", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": {"Prompt": {"Workspace": "branch"}}}}}, "deny"),
        ("allow subagents nested reviewer inherit", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": {"reviewer": {"Workspace": "inherit"}}}}}, "allow"),
        ("block subagents mixed map branch/share", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": {"a": {"Workspace": "inherit"}, "b": {"Workspace": "share"}}}}}, "deny"),
        ("block raw forge build", _run_cmd("forge build"), "deny"),
        ("block raw forge compile", _run_cmd("forge compile"), "deny"),
        ("block FOO=1 forge compile", _run_cmd("FOO=1 forge compile"), "deny"),
        ("block raw forge test", _run_cmd("forge test --match-path test/a.t.sol"), "deny"),
        ("block chained raw forge test", _run_cmd("echo hi && forge test --match-path test/a.t.sol"), "deny"),
        ("allow forge-serialize build", _run_cmd("bash script/harness/forge-serialize.sh build"), "allow"),
        ("allow forge fmt", _run_cmd("forge fmt --check"), "allow"),
        ("allow forge lint", _run_cmd("forge lint"), "allow"),
        ("allow forge config", _run_cmd("forge config"), "allow"),
        ("allow forge test --list", _run_cmd("forge test --list --match-path test/a.t.sol"), "allow"),
        ("allow quoted git commit message", _run_cmd('git commit -m "fix; forge build"'), "allow"),
        ("allow quoted git commit message with bash -c", _run_cmd("git commit -m \"note: bash -c 'forge build'\""), "allow"),
        ("allow echo bash -c", _run_cmd("echo bash -c 'forge build'"), "allow"),
        ("allow quoted $(date)", _run_cmd('echo "$(date)"'), "allow"),
        ("allow heredoc commit message", _run_cmd("git commit -m \"$(cat <<'EOF'\nfix; forge build\nEOF\n)\""), "allow"),
        ("block env raw forge build", _run_cmd("env FOO=1 forge build"), "deny"),
        ("block quoted env raw forge build", _run_cmd('FOO="a b" forge build'), "deny"),
        ("block nested env raw forge build", _run_cmd("FOO=1 env bar=2 forge build"), "deny"),
        ("block subshell raw forge build", _run_cmd("(forge build)"), "deny"),
        ("block path raw forge build", _run_cmd("/home/x/forge build"), "deny"),
        ("block quoted path raw forge build", _run_cmd('"/usr/bin/forge" build'), "deny"),
        ("block single-quoted argv0 raw forge build", _run_cmd("'forge' build"), "deny"),
        ("block escaped argv0 raw forge build", _run_cmd(r"f\orge build"), "deny"),
        ("block bash -c raw forge build", _run_cmd("bash -c 'forge build'"), "deny"),
        ("block sh -c raw forge compile", _run_cmd('sh -c "forge compile"'), "deny"),
        ("block bash -lc raw forge build", _run_cmd("bash -lc 'forge build'"), "deny"),
        ("block nested bash -c raw forge build", _run_cmd("bash -c 'bash -c \"forge build\"'"), "deny"),
        ("allow bash -c forge test --list", _run_cmd("bash -c 'forge test --list'"), "allow"),
        ("block double-quoted command substitution", _run_cmd('echo "$(forge build)"'), "deny"),
        ("block double-quoted backtick substitution", _run_cmd("echo \"`forge build`\""), "deny"),
        ("block sudo raw forge build", _run_cmd("sudo forge build"), "deny"),
        ("block command raw forge build", _run_cmd("command forge build"), "deny"),
        ("block unquoted $(forge compile)", _run_cmd("true $(forge compile)"), "deny"),
        ("block bash -o pipefail -c raw forge build", _run_cmd("bash -o pipefail -c 'forge build'"), "deny"),
        ("block bash -euxo pipefail -c raw forge build", _run_cmd("bash -euxo pipefail -c 'forge build'"), "deny"),
        ("block bash --rcfile -c raw forge build", _run_cmd("bash --rcfile /tmp/x -c 'forge build'"), "deny"),
        ("block bash --init-file -c raw forge compile", _run_cmd("bash --init-file /tmp/x -c 'forge compile'"), "deny"),
        ("allow bash -o pipefail -c forge test --list", _run_cmd("bash -o pipefail -c 'forge test --list'"), "allow"),
        ("block bash heredoc raw forge build", _run_cmd("bash <<'EOF'\nforge build\nEOF"), "deny"),
        ("block bash -s heredoc raw forge build", _run_cmd("bash -s <<'EOF'\nforge build\nEOF"), "deny"),
        ("block redirect-first bash heredoc raw forge build", _run_cmd("<<'EOF' bash\nforge build\nEOF"), "deny"),
        ("allow plain heredoc raw forge build", _run_cmd("cat <<'EOF'\nforge build\nEOF"), "allow"),
        ("block env -S quoted raw forge build", _run_cmd("env -S 'forge build'"), "deny"),
        ("block env -S double-quoted raw forge compile", _run_cmd('env -S "forge compile"'), "deny"),
        ("block env -S nested bash -c raw forge build", _run_cmd("env -S 'bash -c \"forge build\"'"), "deny"),
        ("allow echo env -S raw forge build", _run_cmd("echo env -S 'forge build'"), "allow"),
        # I1: forge global options and aliases.
        ("block forge -vvv build", _run_cmd("forge -vvv build"), "deny"),
        ("block forge --json test", _run_cmd("forge --json test"), "deny"),
        ("block forge -q build", _run_cmd("forge -q build"), "deny"),
        ("block forge --profile default build", _run_cmd("forge --profile default build"), "deny"),
        ("block forge --color never build", _run_cmd("forge --color never build"), "deny"),
        ("block forge -j 2 build", _run_cmd("forge -j 2 build"), "deny"),
        ("block forge -j2 build", _run_cmd("forge -j2 build"), "deny"),
        ("block forge alias b", _run_cmd("forge b"), "deny"),
        ("block forge alias t", _run_cmd("forge t --match-path test/a.t.sol"), "deny"),
        ("allow forge alias t --list", _run_cmd("forge t --list"), "allow"),
        ("allow forge -q test --list", _run_cmd("forge -q test --list"), "allow"),
        ("block bash -c forge -q build", _run_cmd("bash -c 'forge -q build'"), "deny"),
        ("block env -S bash -c forge -q build", _run_cmd("env -S 'bash -c \"forge -q build\"'"), "deny"),
        ("allow forge --help", _run_cmd("forge --help"), "allow"),
        ("allow forge --version", _run_cmd("forge --version"), "allow"),
        ("allow forge -h", _run_cmd("forge -h"), "allow"),
        ("allow forge -V", _run_cmd("forge -V"), "allow"),
        # I2: wrapper prefixes.
        ("block timeout wrapper forge build", _run_cmd("timeout 900 forge build"), "deny"),
        ("block nice wrapper forge build", _run_cmd("nice -n 10 forge build"), "deny"),
        ("block ionice wrapper forge build", _run_cmd("ionice -c3 forge build"), "deny"),
        ("block stdbuf wrapper forge build", _run_cmd("stdbuf -oL forge build"), "deny"),
        ("block flock wrapper forge build", _run_cmd("flock /tmp/lock forge build"), "deny"),
        ("block flock timeout wrapper forge build", _run_cmd("flock -w 5 /tmp/lock forge build"), "deny"),
        ("allow timeout forge-serialize", _run_cmd("timeout 900 bash script/harness/forge-serialize.sh build"), "allow"),
        ("allow nice forge-serialize", _run_cmd("nice -n 10 bash script/harness/forge-serialize.sh build"), "allow"),
        ("allow flock forge-serialize", _run_cmd("flock /tmp/lock bash script/harness/forge-serialize.sh build"), "allow"),
        # I2: compound shell syntax.
        ("block if-then forge build", _run_cmd("if true; then forge build; fi"), "deny"),
        ("block for-do forge build", _run_cmd("for i in 1; do forge build; done"), "deny"),
        ("block brace group forge build", _run_cmd("{ forge build; }"), "deny"),
        ("block bang forge build", _run_cmd("! forge build"), "deny"),
        ("block function forge build", _run_cmd("function f { forge build; }"), "deny"),
        ("allow echo if then expr", _run_cmd("echo if true; then forge build"), "allow"),
        ("allow echo for do expr", _run_cmd("echo for i in 1; do forge build; done"), "allow"),
        # I2: additional shells.
        ("block dash -c forge build", _run_cmd("dash -c 'forge build'"), "deny"),
        ("block bash +x -c forge build", _run_cmd("bash +x -c 'forge build'"), "deny"),
        ("block sh +e -c forge build", _run_cmd("sh +e -c 'forge build'"), "deny"),
        # I2: process substitutions.
        ("block diff process substitution forge build", _run_cmd("diff <(forge build) /dev/null"), "deny"),
        ("block tee process substitution forge build", _run_cmd("tee >(forge build)"), "deny"),
        ("allow diff harmless process substitution", _run_cmd("diff <(echo hi) /dev/null"), "allow"),
        # I2/I3: heredoc apostrophe in comment and quoted bitshift.
        ("block bash heredoc apostrophe comment forge build", _run_cmd("bash <<'EOF'\n# don't\nforge build\nEOF"), "deny"),
        ("allow quoted bitshift", _run_cmd("python3 -c 'x = 1 << 2'"), "allow"),
        ("allow arithmetic bitshift", _run_cmd("echo $((1 << 2))"), "allow"),
        # Review round 3: heredoc arithmetic/delimiter and indirect execution.
        ("block arithmetic then forge build", _run_cmd("(( x = 1 << 2 ))\nforge build"), "deny"),
        ("allow arithmetic then echo", _run_cmd("(( x = 1 << 2 ))\necho ok"), "allow"),
        ("block for arithmetic then forge build", _run_cmd("for ((i=0; i<2; i++)); do forge build; done"), "deny"),
        ("block escaped heredoc delimiter then forge build", _run_cmd("cat <<\\EOF\ndata\nEOF\nforge build"), "deny"),
        ("block ansi heredoc delimiter then forge build", _run_cmd("cat <<$'EOF'\ndata\nEOF\nforge build"), "deny"),
        ("block ansi hex heredoc delimiter then forge build", _run_cmd("cat <<$'\\x45OF'\ndata\nEOF\nforge build"), "deny"),
        ("allow normal quoted heredoc", _run_cmd("cat <<'EOF'\nforge build\nEOF"), "allow"),
        ("block unclosed heredoc then forge build", _run_cmd("cat <<EOF\ndata\nforge build"), "deny"),
        ("block find exec forge build", _run_cmd(r"find . -exec forge build \;"), "deny"),
        ("block find exec shell forge build", _run_cmd(r"find . -exec bash -c 'forge build' \;"), "deny"),
        ("block find execdir forge build plus", _run_cmd("find . -execdir forge build + "), "deny"),
        ("block find ok forge build", _run_cmd(r"find . -ok forge build \;"), "deny"),
        ("block find okdir forge build", _run_cmd(r"find . -okdir forge build \;"), "deny"),
        ("allow find exec echo", _run_cmd(r"find . -exec echo forge build \;"), "allow"),
        ("block watch forge build", _run_cmd("watch 'forge build'"), "deny"),
        ("block watch interval forge build", _run_cmd("watch -n 1 'forge build'"), "deny"),
        ("allow watch echo", _run_cmd("watch -n 1 'echo forge build'"), "allow"),
        ("block plus-equal assignment forge build", _run_cmd("FOO+=1 forge build"), "deny"),
        ("block subscript assignment forge build", _run_cmd("a[0]=1 forge build"), "deny"),
        ("allow plus-equal assignment echo", _run_cmd("FOO+=1 echo ok"), "allow"),
        ("block su command option forge build", _run_cmd("su -c 'forge build'"), "deny"),
        ("block script command option forge build", _run_cmd("script -c 'forge build'"), "deny"),
        ("block here-string bash forge build", _run_cmd("bash <<< 'forge build'"), "deny"),
        ("block here-string sh forge build", _run_cmd("sh <<< 'forge build'"), "deny"),
        ("allow here-string cat", _run_cmd("cat <<< 'forge build'"), "allow"),
        ("block process substitution script echo", _run_cmd("bash <(echo 'forge build')"), "deny"),
        ("block process substitution script sh printf", _run_cmd("sh <(printf 'forge build\\n')"), "deny"),
        ("allow process substitution script echo hi", _run_cmd("bash <(echo hi)"), "allow"),
        ("block env -S split args shell", _run_cmd("env -S bash -c 'forge build'"), "deny"),
        ("block ansi-c forge argv0", _run_cmd("$'\\x66orge' build"), "deny"),
        ("block bash -c ansi-c forge script", _run_cmd("bash -c $'\\x66orge build'"), "deny"),
        ("allow ansi-c newline argument", _run_cmd("printf '%s' $'\\n'"), "allow"),
        ("allow command -v query", _run_cmd("command -v forge build"), "allow"),
        ("allow command -V query", _run_cmd("command -V forge build"), "allow"),
        ("allow bash -c with heredoc stdin", _run_cmd("bash -c 'git commit -F /dev/stdin' <<'EOF'\nfix; forge build\nEOF"), "allow"),
        ("allow forge build --help", _run_cmd("forge build --help"), "allow"),
        ("allow forge test -h", _run_cmd("forge test -h"), "allow"),
        ("block forge test -- --list", _run_cmd("forge test -- --list"), "deny"),
        ("allow forge test --list", _run_cmd("forge test --list"), "allow"),
        # M8: deep nested substitution terminates at depth cap.
        ("block deep nested forge substitution", _run_cmd("echo " + "$(" * 30 + "forge build" + ")" * 30), "deny"),
        ("allow deep nested harmless substitution", _run_cmd("echo " + "$(" * 30 + "echo hi" + ")" * 30), "allow"),
        # Review round 4: command substitutions used as shell script sources.
        ("block bash -c command substitution forge build", _run_cmd('bash -c "$(echo \'forge build\')"'), "deny"),
        ("block sh -c command substitution printf forge build", _run_cmd('sh -c "$(printf \'forge build\')"'), "deny"),
        ("block eval command substitution forge build", _run_cmd('eval "$(echo \'forge build\')"'), "deny"),
        ("block watch command substitution forge build", _run_cmd('watch "$(echo \'forge build\')"'), "deny"),
        ("block bash -c dynamic nested producer", _run_cmd('bash -c "$(echo "$(cat cmd.txt)")"'), "deny"),
        ("block bash -c variable producer", _run_cmd('bash -c "$(echo "$VAR")"'), "deny"),
        ("block bash -c backtick producer", _run_cmd('bash -c "`echo \'forge build\'`"'), "deny"),
        ("block command substitution in command position", _run_cmd("$(echo 'forge build')"), "deny"),
        ("block command substitution split in command position", _run_cmd("$(echo 'forge') build"), "deny"),
        ("block backtick command substitution in command position", _run_cmd("`echo 'forge build'`"), "deny"),
        ("allow safe command substitution in command position", _run_cmd("$(echo 'echo ok')"), "allow"),
        ("block source command substitution forge build", _run_cmd('source "$(echo \'forge build\')"'), "deny"),
        ("block eval split command substitution forge build", _run_cmd('eval "$(echo \'forge\')" build'), "deny"),
        ("block watch split command substitution forge build", _run_cmd('watch "$(echo \'forge\')" build'), "deny"),
        ("block bash -c embedded command substitution forge build", _run_cmd('bash -c "$(echo \'forge\') build"'), "deny"),
        ("allow bash -c command substitution safe literal", _run_cmd('bash -c "$(echo \'echo ok\')"'), "allow"),
        ("allow sh -c printf command substitution safe literal", _run_cmd('sh -c "$(printf \'echo ok\')"'), "allow"),
        ("allow eval command substitution safe literal", _run_cmd('eval "$(echo \'echo ok\')"'), "allow"),
        ("allow watch command substitution safe literal", _run_cmd('watch "$(echo \'echo ok\')"'), "allow"),
        # Review round 4: protected shells reading scripts from stdin or pipes.
        ("block pipeline echo forge build to bash", _run_cmd("echo 'forge build' | bash"), "deny"),
        ("block pipeline printf forge build to sh", _run_cmd("printf 'forge build' | sh"), "deny"),
        ("block heredoc pipeline cat to bash", _run_cmd("cat <<'EOF' | bash\nforge build\nEOF"), "deny"),
        ("block bash input process substitution forge build", _run_cmd("bash < <(echo 'forge build')"), "deny"),
        ("block sh input process substitution forge build", _run_cmd("sh < <(echo 'forge build')"), "deny"),
        ("block bash here-string command substitution forge build", _run_cmd('bash <<< "$(echo \'forge build\')"'), "deny"),
        ("block bash input unknown file", _run_cmd("bash < somefile"), "deny"),
        ("block pipeline dynamic producer to bash", _run_cmd('echo "$(cat cmd.txt)" | bash'), "deny"),
        ("block pipeline variable producer to bash", _run_cmd('echo "$VAR" | bash'), "deny"),
        ("allow pipeline echo safe literal to bash", _run_cmd("echo 'echo ok' | bash"), "allow"),
        ("allow pipeline printf safe literal to sh", _run_cmd("printf 'echo ok' | sh"), "allow"),
        ("allow bash input process substitution safe literal", _run_cmd("bash < <(echo 'echo ok')"), "allow"),
        ("allow bash here-string command substitution safe literal", _run_cmd('bash <<< "$(echo \'echo ok\')"'), "allow"),
        ("allow bash here-string safe literal", _run_cmd("bash <<< 'echo ok'"), "allow"),
        ("allow bash normal heredoc control", _run_cmd("bash <<EOF\necho ok\nEOF"), "allow"),
        ("allow bash script argument control", _run_cmd("bash script.sh"), "allow"),
        ("allow bash script argument with input redirection", _run_cmd("bash script.sh < input"), "allow"),
        ("allow cat here-string forge build", _run_cmd("cat <<< 'forge build'"), "allow"),
        # Review round 4: forge help/list options after -- are not help/listing.
        ("block forge build double-dash help", _run_cmd("forge build -- --help"), "deny"),
        ("block forge test double-dash help", _run_cmd("forge test -- --help"), "deny"),
        # Review round 5: placeholder argv boundaries, long shell options, bash escapes, option clusters, trap/coproc.
        ("block command-substitution bash -c forge build", _run_cmd("$(echo bash) -c 'forge build'"), "deny"),
        ("block command-substitution here-string forge build", _run_cmd("$(echo bash) <<< 'forge build'"), "deny"),
        ("block command-substitution heredoc forge build", _run_cmd("$(echo bash) <<'EOF'\nforge build\nEOF"), "deny"),
        ("block pipeline into command-substitution bash", _run_cmd("echo 'forge build' | $(echo bash)"), "deny"),
        ("block env prefix command-substitution bash", _run_cmd("env FOO=1 $(echo bash) -c 'forge build'"), "deny"),
        ("block split command-substitution bash -c", _run_cmd("$(echo 'bash -c') 'forge build'"), "deny"),
        ("allow command-substitution echo safe", _run_cmd("$(echo echo) ok"), "allow"),
        ("block bash --norc heredoc forge build", _run_cmd("bash --norc <<'EOF'\nforge build\nEOF"), "deny"),
        ("block bash --rcfile heredoc forge build", _run_cmd("bash --rcfile /dev/null <<'EOF'\nforge build\nEOF"), "deny"),
        ("block bash --restricted heredoc forge build", _run_cmd("bash --restricted <<'EOF'\nforge build\nEOF"), "deny"),
        ("allow bash --norc safe heredoc", _run_cmd("bash --norc <<'EOF'\necho ok\nEOF"), "allow"),
        ("allow bash --rcfile safe heredoc", _run_cmd("bash --rcfile /dev/null <<'EOF'\necho ok\nEOF"), "allow"),
        ("block echo -e octal escape piped to bash", _run_cmd("echo -e '\\0146orge build' | bash"), "deny"),
        ("block printf %b octal escape piped to bash", _run_cmd("printf '%b' '\\0146orge build' | bash"), "deny"),
        ("allow printf %b octal escape output only", _run_cmd("printf '%b' '\\0146orge\\n'"), "allow"),
        ("allow ansi-c octal escape preserves ansi semantics", _run_cmd("$'\\0146orge build'"), "allow"),
        ("block script -qc forge build", _run_cmd("script -qc 'forge build' /dev/null"), "deny"),
        ("block su -lc forge build", _run_cmd("su -lc 'forge build'"), "deny"),
        ("allow script -qc safe command", _run_cmd("script -qc 'echo script-qc-ok' /dev/null"), "allow"),
        ("allow su -lc safe command", _run_cmd("su -lc 'echo su-lc-ok'"), "allow"),
        ("block trap action forge build", _run_cmd("trap 'forge build' EXIT; true"), "deny"),
        ("block coproc default forge build", _run_cmd("coproc bash -c 'forge build'"), "deny"),
        ("block coproc named forge build", _run_cmd("coproc MYCO bash -c 'forge build'"), "deny"),
        ("block coproc heredoc forge build", _run_cmd("coproc bash <<'EOF'\nforge build\nEOF"), "deny"),
        ("block coproc placeholder heredoc forge build", _run_cmd("coproc $(echo bash) <<'EOF'\nforge build\nEOF"), "deny"),
        ("block coproc named placeholder heredoc forge build", _run_cmd("coproc MYCO $(echo bash) <<'EOF'\nforge build\nEOF"), "deny"),
        ("block coproc env placeholder heredoc forge build", _run_cmd("coproc env $(echo bash) <<'EOF'\nforge build\nEOF"), "deny"),
        ("allow trap safe action", _run_cmd("trap 'echo trap-ok' EXIT; true"), "allow"),
        ("allow trap -p query", _run_cmd("trap -p"), "allow"),
        ("allow trap -l list", _run_cmd("trap -l"), "allow"),
        ("allow trap empty action", _run_cmd("trap '' EXIT"), "allow"),
        ("allow trap dash reset", _run_cmd("trap - EXIT"), "allow"),
        ("allow coproc default safe", _run_cmd("coproc echo coproc-ok"), "allow"),
        ("allow coproc named safe", _run_cmd("coproc MYCO echo coproc-ok"), "allow"),
    ]
    if GLOBAL_GUARD.is_file():
        global_cases = [
            ("allow git push", _run_cmd("git push origin main"), "allow"),
            ("allow $(git push)", _run_cmd("echo $(git push)"), "allow"),
            ("allow git status", _run_cmd("git status"), "allow"),
        ]
    else:
        global_cases = []

    failed = 0
    for label, payload, expected in cases:
        tool_call = payload.get("toolCall") or {}
        if tool_call.get("name") == "run_command":
            cmd = str((tool_call.get("args") or {}).get("CommandLine") or "")
            res = check_raw_forge_compile(cmd)
        else:
            res = evaluate(payload)
        got = res.get("decision", "allow")
        if got != expected:
            print(f"FAIL {label}: expected {expected}, got {got} ({res})", file=sys.stderr)
            failed += 1

    for label, payload, expected in global_cases:
        res = evaluate(payload)
        got = res.get("decision", "allow")
        if got != expected:
            print(f"FAIL {label}: expected {expected}, got {got} ({res})", file=sys.stderr)
            failed += 1

    unclosed_heredoc = "cat <<EOF\n" + "\n".join(f"line {i}" for i in range(50))
    started = time.monotonic()
    res = check_raw_forge_compile(unclosed_heredoc)
    elapsed = time.monotonic() - started
    if res.get("decision", "allow") != "allow":
        print(f"FAIL unclosed heredoc 50 lines: expected allow, got {res}", file=sys.stderr)
        failed += 1
    if elapsed > 1.0:
        print(f"FAIL unclosed heredoc 50 lines took {elapsed:.3f}s (expected < 1s)", file=sys.stderr)
        failed += 1

    if failed:
        return 1
    guard_note = "with global guard" if GLOBAL_GUARD.is_file() else "local checks only (global guard unavailable)"
    total_cases = len(cases) + len(global_cases) + 1
    print(f"safety-guard ({REPO_LABEL}): OK ({total_cases} cases, {guard_note})")
    return 0


def _extract_run_command(payload: object) -> str | None:
    try:
        if not isinstance(payload, dict):
            return None
        tool_call = payload.get("toolCall")
        if not isinstance(tool_call, dict) or tool_call.get("name") != "run_command":
            return None
        args = tool_call.get("args")
        if not isinstance(args, dict):
            return ""
        return str(args.get("CommandLine") or "")
    except Exception:
        return None


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] == "--self-test":
        return self_test()
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        print(json.dumps({}))
        return 0
    try:
        result = evaluate(payload)
    except Exception:
        cmd = _extract_run_command(payload)
        if cmd is not None and _looks_like_forge(cmd):
            result = deny(
                f"{REPO_LABEL}: internal safety-guard parse error while inspecting a forge command; refusing command."
            )
        else:
            result = {}
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
