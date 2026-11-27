#!/usr/bin/env python3
"""hpc_guard.py -- Claude Code PreToolUse hook for HPC access.

Runs before every Bash command Claude Code wants to execute. It:

  1. Allows anything that does not involve ssh/scp/sftp/rsync to a remote host
     or touch SSH key material.
  2. Only allows remote access through the restricted alias (default "hpc-agent"),
     and only in plain forms that cannot swap in another key or socket
     (no ssh options; no rsync -e/--rsh/--rsync-path).
  3. Blocks scp/sftp (use rsync; the gate only accepts rsync).
  4. Before an rsync upload to the alias, runs check_job_script.sh on every local
     *.sh being uploaded, using the same agent_gate.conf as the HPC, so policy
     problems surface before anything leaves the PC.

This is a convenience and a second layer. The real enforcement is agent_gate.sh
on the HPC, which runs no matter what happens locally.

Exit codes (Claude Code hook protocol): 0 = allow, 2 = block (stderr is shown to
Claude so it can correct itself).

Config: hpc_guard.json next to this file, or the path in $HPC_GUARD_CONFIG.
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

REMOTE_TOOLS = {"ssh", "scp", "sftp", "rsync", "sshfs", "mosh", "autossh"}
WRAPPERS = {"sudo", "command", "time", "nice", "nohup", "timeout", "stdbuf", "exec"}
SHELLS = {"bash", "sh", "zsh", "dash", "eval", "xargs", "env", "parallel", "watch"}
SSH_OPTS_WITH_VALUE = set("BbcDEeFIiJLlmOoPpQRSWw")
# rsync options that change how the remote end is reached.
RSYNC_FORBIDDEN = re.compile(r"^(-e|--rsh(=.*)?|--rsync-path(=.*)?|-[A-Za-z]*e[A-Za-z]*)$")
KEY_MATERIAL = re.compile(r"(\.ssh/|\bssh-add\b|\bssh-agent\b|\bssh-keygen\b|\bssh-copy-id\b)")


def load_config():
    path = Path(os.environ.get("HPC_GUARD_CONFIG", HERE / "hpc_guard.json"))
    cfg = {
        "agent_alias": "hpc-agent",
        "allow_other_hosts": False,
        "gate_conf": str(Path.home() / ".config/agent_gate/agent_gate.conf"),
        "checker": str(REPO / "hpc/bin/check_job_script.sh"),
    }
    if path.exists():
        cfg.update(json.loads(path.read_text()))
    return cfg


def block(msg):
    print(f"hpc_guard: BLOCKED: {msg}", file=sys.stderr)
    sys.exit(2)


def split_segments(command):
    """Split a shell command into simple commands (lists of words)."""
    lex = shlex.shlex(command, posix=True, punctuation_chars=";&|()<>")
    lex.whitespace_split = True
    segments = [[]]
    for tok in lex:
        if tok and set(tok) <= set(";&|()<>"):
            segments.append([])
        else:
            segments[-1].append(tok)
    return [s for s in segments if s]


def program_and_args(words):
    i = 0
    while i < len(words) and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[i]):
        i += 1  # VAR=value prefixes
    while i < len(words) and os.path.basename(words[i]) in WRAPPERS:
        i += 1
        while i < len(words) and words[i].startswith("-"):
            i += 1
    if i >= len(words):
        return None, []
    return os.path.basename(words[i]), words[i + 1:]


def remote_host(spec):
    """'user@host:path' -> 'host'; returns None for local paths."""
    if spec.startswith(("/", "./", "../", "~")) or ":" not in spec:
        return None
    if spec.startswith("rsync://"):
        return spec[len("rsync://"):].split("/")[0].split("@")[-1]
    host = spec.split(":", 1)[0]
    if "/" in host:
        return None
    return host.split("@")[-1]


def ssh_target(args):
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            return args[i + 1] if i + 1 < len(args) else None, True
        if a.startswith("-") and len(a) > 1:
            return None, True  # options present; caller decides
        return a.split("@")[-1], False
    return None, False


def check_ssh(args, cfg):
    alias = cfg["agent_alias"]
    target, has_opts = ssh_target(args)
    if has_opts:
        # Find the host anyway, to give a precise message.
        i, host = 0, None
        while i < len(args):
            a = args[i]
            if a.startswith("-") and len(a) > 1:
                if a[-1] in SSH_OPTS_WITH_VALUE and len(a) == 2:
                    i += 1
                i += 1
                continue
            host = a.split("@")[-1]
            break
        if host == alias:
            block(f"ssh options are not allowed with {alias} (they could select another key or "
                  f"socket). Use the plain form: ssh {alias} COMMAND")
        if not cfg["allow_other_hosts"]:
            block(f"remote access is only allowed via 'ssh {alias} COMMAND'")
        return
    if target == alias:
        if len(args) < 2:
            block(f"interactive sessions are not available; use 'ssh {alias} COMMAND' (try 'ssh {alias} help')")
        return
    if not cfg["allow_other_hosts"]:
        block(f"remote access is only allowed via 'ssh {alias} COMMAND', not '{target}'")


def check_rsync(args, cfg):
    alias = cfg["agent_alias"]
    for a in args:
        if RSYNC_FORBIDDEN.match(a):
            block("rsync -e/--rsh/--rsync-path are not allowed; ~/.ssh/config already defines the connection")
    positional = [a for a in args if not a.startswith("-")]
    hosts = {remote_host(p) for p in positional} - {None}
    if not hosts:
        return  # purely local rsync
    bad = hosts - {alias}
    if bad and not cfg["allow_other_hosts"]:
        block(f"rsync is only allowed to/from {alias}:, not {', '.join(sorted(bad))}")
    if len(positional) < 2:
        return
    dest = positional[-1]
    if remote_host(dest) != alias:
        return  # download; nothing to check
    if any(a.startswith("--delete") or a == "--remove-source-files" for a in args):
        block("rsync --delete/--remove-source-files are not allowed (the gate refuses them too)")
    scripts = []
    for src in positional[:-1]:
        p = Path(os.path.expanduser(src))
        if p.is_file() and p.suffix == ".sh":
            scripts.append(p)
        elif p.is_dir():
            scripts.extend(sorted(p.rglob("*.sh")))
    run_checker(scripts, cfg)


def run_checker(scripts, cfg):
    if not scripts:
        return
    conf = os.path.expanduser(cfg["gate_conf"])
    if not os.path.exists(conf):
        block(f"cannot pre-check job scripts: {conf} not found (copy the HPC's agent_gate.conf there)")
    failures = []
    for s in scripts:
        r = subprocess.run([os.path.expanduser(cfg["checker"]), "--config", conf, str(s)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            failures.append(f"{s}:\n{r.stdout.strip() or r.stderr.strip()}")
    if failures:
        block("job script(s) fail the HPC policy; fix before uploading:\n" + "\n".join(failures))


def main():
    try:
        event = json.load(sys.stdin)
    except json.JSONDecodeError:
        return 0
    if event.get("tool_name") != "Bash":
        return 0
    command = (event.get("tool_input") or {}).get("command", "")
    if not command:
        return 0
    cfg = load_config()

    if KEY_MATERIAL.search(command):
        block("commands touching SSH keys, ~/.ssh or ssh-agent are reserved for the human")

    mentions_remote = re.search(r"\b(ssh|scp|sftp|rsync|sshfs|mosh)\b", command)
    if not mentions_remote:
        return 0

    # Remote tools hidden inside substitutions or nested shells cannot be checked reliably.
    if "$(" in command or "`" in command:
        block("run ssh/rsync as plain commands, not inside $(...) or backticks")

    try:
        segments = split_segments(command)
    except ValueError as e:
        block(f"could not parse command ({e}); simplify it")

    for words in segments:
        prog, args = program_and_args(words)
        if prog is None:
            continue
        if prog in SHELLS and any(re.search(r"\b(ssh|scp|sftp|rsync)\b", w) for w in args):
            block("run ssh/rsync directly, not through bash -c / eval / xargs / env")
        if prog not in REMOTE_TOOLS:
            continue
        if prog in {"scp", "sftp", "sshfs", "mosh", "autossh"}:
            if any(remote_host(a) or a.split("@")[-1] == cfg["agent_alias"] for a in args):
                block(f"{prog} is not supported; use 'rsync FILE {cfg['agent_alias']}:jobs/' instead")
            if not cfg["allow_other_hosts"]:
                block(f"{prog} is not allowed")
            continue
        if prog == "ssh":
            check_ssh(args, cfg)
        elif prog == "rsync":
            check_rsync(args, cfg)
    return 0


if __name__ == "__main__":
    sys.exit(main())
