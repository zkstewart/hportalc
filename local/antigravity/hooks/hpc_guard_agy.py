#!/usr/bin/env python3
"""hpc_guard_agy.py -- Antigravity PreToolUse hook for HPC access.

Translates the Claude Code permission rules (allow/ask/deny) and the
hpc_guard.py PreToolUse hook into Antigravity's camelCase JSON hook protocol:

  1. File tool denials:
     - Blocks reading ~/.ssh/**.
     - Blocks editing/writing ~/.ssh/**, ~/.config/agent_gate/**, and this
       hportalc repository.
     - Allows other file operations inside workspacePaths; asks for paths
       outside the workspace.
  2. Command guard:
     - Adapts Antigravity's run_command payload into Claude Code's Bash hook
       payload and invokes local/claude/hooks/hpc_guard.py in the agent's cwd.
     - Any block from hpc_guard.py becomes {"decision": "deny", "reason": ...}.
  3. Command permission tiers (mirroring local/claude/settings.json.example):
     - deny: ssh <personal_alias>, scp, sftp, ssh-add, ssh-keygen.
     - allow: single, unchained `ssh <agent_alias> <allow_subcommand>` commands
       (and `rsync` when allow_rsync is true), only after hpc_guard.py passes.
     - ask: `qsub`/`qdel`, `rsync` (by default), and any other shell command
       (Antigravity requires an explicit decision; "ask" respects its
       "Always Allow" cache).

Config:
  - Shares hpc_guard.json (via $HPC_GUARD_CONFIG or local/claude/hooks/hpc_guard.json)
    for agent_alias, allow_other_hosts, gate_conf, and checker.
  - Optional Antigravity-specific policy overrides in hpc_guard_agy.json next to
    this file, or the path in $HPC_GUARD_AGY_CONFIG.
"""

import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent.parent
HPC_GUARD = REPO / "local" / "claude" / "hooks" / "hpc_guard.py"

READ_TOOLS = {"read_file", "view_file"}
WRITE_TOOLS = {
    "edit_file",
    "write_file",
    "replace_file_content",
    "multi_replace_file_content",
    "write_to_file",
}

DENIED_READ_ROOTS = [
    Path.home() / ".ssh",
]

DENIED_WRITE_ROOTS = [
    Path.home() / ".ssh",
    Path.home() / ".config" / "agent_gate",
    REPO,
]

DENIED_BINS = {"scp", "sftp", "ssh-add", "ssh-keygen"}

REMOTE_OR_KEY_RE = re.compile(
    r"(\b(ssh|scp|sftp|rsync|sshfs|mosh|autossh|ssh-add|ssh-agent|ssh-keygen|ssh-copy-id)\b|\.ssh(/|\b))"
)


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.exit(0)


def deny(reason):
    emit({"decision": "deny", "reason": reason})


def allow(reason=""):
    out = {"decision": "allow"}
    if reason:
        out["reason"] = reason
    emit(out)


def ask(reason=""):
    out = {"decision": "ask"}
    if reason:
        out["reason"] = reason
    emit(out)


def load_shared_alias():
    path = Path(
        os.environ.get(
            "HPC_GUARD_CONFIG",
            REPO / "local" / "claude" / "hooks" / "hpc_guard.json",
        )
    )
    if path.exists():
        try:
            loaded = json.loads(path.read_text())
            if isinstance(loaded, dict) and isinstance(loaded.get("agent_alias"), str):
                return loaded["agent_alias"]
        except Exception:
            pass
    return "hportalc"


def load_agy_config():
    path = Path(os.environ.get("HPC_GUARD_AGY_CONFIG", HERE / "hpc_guard_agy.json"))
    cfg = {
        "personal_aliases": ["hpc"],
        "allow_subcommands": [
            "help",
            "jobs",
            "check",
            "qstat",
            "ls",
            "head",
            "tail",
            "cat",
            "run",
        ],
        "ask_subcommands": ["qsub", "qdel"],
        "allow_rsync": False,
    }
    if path.exists():
        try:
            loaded = json.loads(path.read_text())
            if not isinstance(loaded, dict):
                raise ValueError("top-level JSON must be an object")
            cfg.update(loaded)
        except Exception as e:
            deny(f"invalid hpc_guard_agy config {path}: {e}")
    return cfg


def path_under_any(raw_path, roots, agent_cwd):
    if not raw_path:
        return None
    expanded = os.path.expanduser(raw_path)
    p = Path(expanded)
    if not p.is_absolute():
        p = Path(agent_cwd) / p
    candidates = [
        Path(os.path.abspath(str(p))),
        p.resolve(strict=False),
    ]
    for root in roots:
        root_candidates = [
            Path(os.path.abspath(str(root))),
            root.resolve(strict=False),
        ]
        for cand in candidates:
            for rc in root_candidates:
                if cand == rc or rc in cand.parents:
                    return str(root)
    return None


def has_unquoted_shell_meta(command):
    """Return True if command contains shell chaining/redirection/substitution outside single quotes."""
    i, n = 0, len(command)
    sq, dq = False, False
    while i < n:
        c = command[i]
        if sq:
            if c == "'":
                sq = False
            i += 1
            continue
        if c == "\\":
            i += 2
            continue
        if c == "'" and not dq:
            sq = True
            i += 1
            continue
        if c == '"':
            dq = not dq
            i += 1
            continue
        if c == "`" or (c == "$" and command[i + 1 : i + 2] == "("):
            return True
        if not dq and c in ";&|\n<>":
            return True
        i += 1
    return False


def check_file_tool(tool_name, args, agent_cwd, workspace_paths):
    raw_path = (
        args.get("Path")
        or args.get("TargetFile")
        or args.get("AbsolutePath")
        or ""
    )
    if tool_name in READ_TOOLS:
        hit = path_under_any(raw_path, DENIED_READ_ROOTS, agent_cwd)
        if hit:
            deny(f"Reading files under {hit} is denied by hportalc policy.")
    if tool_name in WRITE_TOOLS:
        hit = path_under_any(raw_path, DENIED_WRITE_ROOTS, agent_cwd)
        if hit:
            deny(f"Modifying files under {hit} is denied by hportalc policy.")

    ws_roots = [Path(w) for w in workspace_paths if isinstance(w, str) and w]
    if not ws_roots and agent_cwd:
        ws_roots = [Path(agent_cwd)]
    if ws_roots and path_under_any(raw_path, ws_roots, agent_cwd):
        allow()
    ask()


def run_hpc_guard(command, agent_cwd):
    if not HPC_GUARD.is_file():
        if REMOTE_OR_KEY_RE.search(command):
            deny(
                f"hpc_guard.py not found at {HPC_GUARD}; blocking remote/SSH command fail-closed."
            )
        return

    payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}})
    try:
        proc = subprocess.run(
            ["python3", str(HPC_GUARD)],
            input=payload,
            capture_output=True,
            text=True,
            cwd=agent_cwd if os.path.isdir(agent_cwd) else None,
        )
    except OSError as e:
        deny(f"Failed to execute hpc_guard.py: {e}")

    if proc.returncode != 0:
        reason = (
            proc.stderr.strip()
            or proc.stdout.strip()
            or f"hpc_guard.py blocked command (exit {proc.returncode})"
        )
        deny(reason)


def is_explicitly_denied_command(command, personal_aliases, agent_alias):
    try:
        lex = shlex.shlex(command, posix=True, punctuation_chars=";&|()<>\n")
        lex.whitespace = " \t\r"
        lex.whitespace_split = True
        segments = [[]]
        for tok in lex:
            if tok and set(tok) <= set(";&|()<>\n"):
                segments.append([])
            else:
                segments[-1].append(tok)
    except ValueError:
        return None

    denied_hosts = set(personal_aliases) - {agent_alias}
    for seg in segments:
        if not seg:
            continue
        i = 0
        while i < len(seg) and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", seg[i]):
            i += 1
        if i >= len(seg):
            continue
        prog = os.path.basename(seg[i])
        rest = seg[i + 1 :]
        if prog in DENIED_BINS:
            return f"Command '{prog}' is denied by hportalc policy."
        if prog == "ssh" and rest and rest[0].split("@")[-1] in denied_hosts:
            return (
                f"Direct 'ssh {rest[0]}' is denied by hportalc policy; "
                f"use 'ssh {agent_alias}'."
            )
    return None


def classify_allowed_command(command, agent_alias, cfg):
    """Return 'allow', 'ask', or None for single unchained hportalc/rsync commands."""
    if has_unquoted_shell_meta(command):
        return None
    try:
        tokens = shlex.split(command, posix=True)
    except ValueError:
        return None
    if not tokens:
        return None

    prog = os.path.basename(tokens[0])
    if prog == "rsync":
        return "allow" if cfg.get("allow_rsync", False) else "ask"
    if prog == "ssh" and len(tokens) >= 3 and tokens[1] == agent_alias:
        subcmd = tokens[2]
        if subcmd == "help" and len(tokens) != 3:
            return "ask"
        if subcmd in set(cfg.get("allow_subcommands", [])):
            return "allow"
        if subcmd in set(cfg.get("ask_subcommands", [])):
            return "ask"
    return None


def check_run_command(args, agent_cwd):
    command = args.get("CommandLine") or args.get("command") or ""
    if not command:
        ask()

    agent_alias = load_shared_alias()
    cfg = load_agy_config()

    # 1. Run upstream hpc_guard.py (blocks bad ssh/rsync/scp/sftp/key access & validates job scripts)
    run_hpc_guard(command, agent_cwd)

    # 2. Enforce explicit deny rules (e.g., personal SSH alias even if allow_other_hosts is true)
    denied_reason = is_explicitly_denied_command(
        command, cfg.get("personal_aliases", []), agent_alias
    )
    if denied_reason:
        deny(denied_reason)

    # 3. Apply allow/ask policy for single, unchained hportalc and rsync commands
    tier = classify_allowed_command(command, agent_alias, cfg)
    if tier == "allow":
        allow("Allowed by hportalc workspace policy.")
    if tier == "ask":
        ask("Requires confirmation under hportalc workspace policy.")

    ask()


def main():
    try:
        event = json.load(sys.stdin)
    except json.JSONDecodeError:
        ask()

    tool_call = event.get("toolCall") or {}
    tool_name = tool_call.get("name", "")
    args = tool_call.get("args") or {}
    agent_cwd = event.get("cwd") or os.getcwd()
    workspace_paths = event.get("workspacePaths") or []

    if tool_name == "run_command":
        check_run_command(args, agent_cwd)
    elif tool_name in READ_TOOLS or tool_name in WRITE_TOOLS:
        check_file_tool(tool_name, args, agent_cwd, workspace_paths)
    else:
        ask()


if __name__ == "__main__":
    main()
