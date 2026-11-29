#!/usr/bin/env python3
"""hpc_guard.py -- Claude Code PreToolUse hook for HPC access.

Runs before every Bash command Claude Code wants to execute. It:

  1. Allows anything that does not involve ssh/scp/sftp/rsync to a remote host
     or touch SSH key material.
  2. Only allows remote access through the restricted alias (default "hportalc"),
     and only in plain forms that cannot swap in another key or socket
     (no ssh options, no user@ override; no rsync -e/--rsh/--rsync-path/-M/-L/-K
     or RSYNC_RSH/RSYNC_CONNECT_PROG env vars).
  3. Blocks scp/sftp/sshfs/mosh/autossh (use rsync; the gate only accepts rsync).
  4. Before an rsync upload to the alias, runs check_job_script.sh on every job
     script being uploaded (any *.sh landing in projects/<project>/jobs/, the only
     place the gate submits from), using the same agent_gate.conf as the HPC, so policy problems
     surface before anything leaves the PC. Other files, helper scripts
     included, are not checked: jobs run sandboxed, so what they call can't
     write outside the project's workdir.

This is a convenience and a second layer. The real enforcement is agent_gate.sh
on the HPC, which runs no matter what happens locally.

Exit codes (Claude Code hook protocol): 0 = allow, 2 = block (stderr is shown to
Claude so it can correct itself).

Config: hpc_guard.json next to this file, or the path in $HPC_GUARD_CONFIG.
"""

import glob
import json
import os
import posixpath
import re
import shlex
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent.parent

REMOTE_TOOLS = {"ssh", "scp", "sftp", "rsync", "sshfs", "mosh", "autossh"}
REMOTE_RE = re.compile(r"\b(" + "|".join(sorted(REMOTE_TOOLS)) + r")\b")
WRAPPERS = {"sudo", "command", "time", "nice", "nohup", "timeout", "stdbuf", "exec"}
SHELLS = {"bash", "sh", "zsh", "dash", "eval", "xargs", "env", "parallel", "watch"}
FORBIDDEN_ENV_VARS = {"RSYNC_RSH", "RSYNC_CONNECT_PROG"}

SSH_OPTS_WITH_VALUE = set("BbcDEeFIiJLlmOoPpQRSWw")

# rsync long options that take a separate value argument when written without '='.
RSYNC_LONG_OPTS_WITH_VAL = {
    "--exclude", "--include", "--exclude-from", "--include-from", "--filter",
    "--bwlimit", "--chmod", "--chown", "--compare-dest", "--copy-dest",
    "--link-dest", "--files-from", "--log-file", "--log-file-format",
    "--out-format", "--partial-dir", "--temp-dir", "--backup-dir", "--suffix",
    "--iconv", "--max-size", "--min-size", "--modify-window", "--block-size",
    "--timeout", "--contimeout", "--address", "--port", "--sockopts",
    "--password-file", "--usermap", "--groupmap", "--remote-option", "--rsh",
    "--rsync-path", "--config", "--dparam", "--info", "--debug", "--max-delete",
    "--compress-choice", "--compress-level", "--skip-compress",
    "--checksum-choice", "--checksum-seed", "--protocol", "--outbuf",
    "--early-input", "--open-noatime",
}
RSYNC_SHORT_OPTS_WITH_VAL = set("efMTB")

# rsync options that alter transport, remote server args, or follow symlinks.
RSYNC_FORBIDDEN_LONG = re.compile(
    r"^(--rsh(=.*)?|--rsync-path(=.*)?|--remote-option(=.*)?|"
    r"--copy-links|--copy-unsafe-links|--keep-dirlinks)$"
)
RSYNC_FORBIDDEN_SHORT_CHARS = set("eLKM")

KEY_MATERIAL = re.compile(
    r"(\.ssh(/|\b)|\bssh-add\b|\bssh-agent\b|\bssh-keygen\b|\bssh-copy-id\b)"
)


def block(msg):
    print(f"hpc_guard: BLOCKED: {msg}", file=sys.stderr)
    sys.exit(2)


def load_config():
    path = Path(os.environ.get("HPC_GUARD_CONFIG", HERE / "hpc_guard.json"))
    cfg = {
        "agent_alias": "hportalc",
        "allow_other_hosts": False,
        "gate_conf": str(Path.home() / ".config/agent_gate/agent_gate.conf"),
        "checker": str(REPO / "hpc/bin/check_job_script.sh"),
    }
    if path.exists():
        try:
            loaded = json.loads(path.read_text())
            if not isinstance(loaded, dict):
                raise ValueError("top-level JSON must be an object")
            cfg.update(loaded)
        except Exception as e:
            block(f"invalid hpc_guard config {path}: {e}")
    return cfg


def split_segments(command):
    """Split a shell command into simple commands (lists of words), including across newlines."""
    lex = shlex.shlex(command, posix=True, punctuation_chars=";&|()<>\n")
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    segments = [[]]
    for tok in lex:
        if tok and set(tok) <= set(";&|()<>\n"):
            segments.append([])
        else:
            segments[-1].append(tok)
    return [s for s in segments if s]


def skip_wrapper(name, words, i):
    """Advance index past a wrapper command and its own options/arguments."""
    i += 1
    if name == "timeout":
        while i < len(words) and words[i].startswith("-"):
            w = words[i]
            if w in {"-k", "-s", "--kill-after", "--signal"}:
                i += 2
            else:
                i += 1
        if i < len(words):
            i += 1  # DURATION positional argument
    elif name == "nice":
        while i < len(words) and words[i].startswith("-"):
            w = words[i]
            if w in {"-n", "--adjustment"}:
                i += 2
            else:
                i += 1
    elif name == "sudo":
        sudo_val_opts = {"-u", "-g", "-C", "-h", "-p", "-r", "-t", "-T", "-U", "-D", "-R"}
        while i < len(words) and words[i].startswith("-"):
            w = words[i]
            if w == "--":
                i += 1
                break
            if w in sudo_val_opts:
                i += 2
            else:
                i += 1
    elif name == "stdbuf":
        while i < len(words) and words[i].startswith("-"):
            w = words[i]
            if w in {"-i", "-o", "-e", "--input", "--output", "--error"}:
                i += 2
            else:
                i += 1
    else:
        while i < len(words) and words[i].startswith("-"):
            w = words[i]
            i += 1
            if w == "--":
                break
    return i


def program_and_args(words):
    i = 0
    while i < len(words):
        while i < len(words) and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[i]):
            var = words[i].split("=", 1)[0]
            if var in FORBIDDEN_ENV_VARS:
                block(f"setting {var} is not allowed; ~/.ssh/config already defines the connection")
            i += 1
        if i < len(words) and os.path.basename(words[i]) in WRAPPERS:
            i = skip_wrapper(os.path.basename(words[i]), words, i)
            continue
        break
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
        return a, False
    return None, False


def check_ssh(args, cfg):
    alias = cfg["agent_alias"]
    target, has_opts = ssh_target(args)
    if has_opts:
        # Find the host anyway, to give a precise message.
        i, host = 0, None
        while i < len(args):
            a = args[i]
            if a == "--":
                host = args[i + 1].split("@")[-1] if i + 1 < len(args) else None
                break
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
    if target and target.split("@")[-1] == alias:
        block(f"do not override the username on {alias}; use 'ssh {alias} COMMAND'")
    if not cfg["allow_other_hosts"]:
        block(f"remote access is only allowed via 'ssh {alias} COMMAND', not '{target}'")


def parse_rsync_args(args):
    """Split rsync args into (options, positional), blocking forbidden options."""
    opts = []
    positional = []
    i = 0
    end_of_opts = False
    while i < len(args):
        a = args[i]
        if end_of_opts or not a.startswith("-") or a == "-":
            positional.append(a)
            i += 1
            continue
        if a == "--":
            end_of_opts = True
            i += 1
            continue
        if a.startswith("--"):
            if RSYNC_FORBIDDEN_LONG.match(a):
                block(f"rsync option '{a}' is not allowed; ~/.ssh/config defines the connection and symlinks cannot be followed")
            opts.append(a)
            if "=" not in a and a in RSYNC_LONG_OPTS_WITH_VAL and i + 1 < len(args):
                opts.append(args[i + 1])
                i += 2
                continue
            i += 1
            continue
        # Short flag or bundle (e.g., -av, -e, -f, -T)
        letters = a[1:]
        if any(ch in RSYNC_FORBIDDEN_SHORT_CHARS for ch in letters):
            block(f"rsync option '{a}' is not allowed (-e/-L/-K/-M are forbidden)")
        opts.append(a)
        if len(letters) == 1 and letters in RSYNC_SHORT_OPTS_WITH_VAL and i + 1 < len(args):
            opts.append(args[i + 1])
            i += 2
            continue
        i += 1
    return opts, positional


def expand_local_sources(sources, cwd):
    """Expand local paths and shell globs relative to cwd.

    Returns (Path, contents_only) pairs where contents_only is True when rsync
    copies a directory's contents directly rather than creating a subdir for it.
    """
    expanded = []
    for src in sources:
        contents_only = src.endswith("/") or src in {".", ".."} or src.endswith("/.")
        s = os.path.expanduser(src)
        if not os.path.isabs(s):
            s = str(cwd / s)
        if any(ch in s for ch in "*?["):
            matches = sorted(glob.glob(s))
            for m in matches:
                expanded.append((Path(m), contents_only or m.endswith("/")))
        else:
            expanded.append((Path(s), contents_only))
    return expanded


def live_substitution(command):
    """(found, text_without_single_quoted_parts): whether $(...) or `...` appears
    where the local shell would expand it. Single-quoted text is passed on
    literally (e.g. to `ssh hportalc run`, where it runs inside the sandbox)."""
    out, i, n, sq, dq, found = [], 0, len(command), False, False, False
    while i < n:
        c = command[i]
        if sq:
            if c == "'":
                sq = False
            i += 1
            continue
        if c == "\\":
            out.append(command[i:i + 2]); i += 2
            continue
        if c == "'" and not dq:
            sq = True; i += 1
            continue
        if c == '"':
            dq = not dq
        elif c == "`" or (c == "$" and command[i + 1:i + 2] == "("):
            found = True
        out.append(c); i += 1
    return found, "".join(out)


def is_jobs_remote_path(remote_path):
    """Return True if remote_path lands under projects/<project>/jobs/."""
    norm = posixpath.normpath(remote_path).lstrip("/")
    if norm == ".":
        return False
    return re.match(r"^projects/[^/]+/jobs(/|$)", norm) is not None


def check_rsync(args, cfg, cwd):
    alias = cfg["agent_alias"]
    opts, positional = parse_rsync_args(args)
    hosts = {remote_host(p) for p in positional} - {None}
    if not hosts:
        return  # purely local rsync
    bad = hosts - {alias}
    if bad and not cfg["allow_other_hosts"]:
        block(f"rsync is only allowed to/from {alias}:, not {', '.join(sorted(bad))}")
    for p in positional:
        if remote_host(p) == alias and "@" in p.split(":", 1)[0]:
            block(f"do not override the username on {alias}; use '{alias}:...'")
    if len(positional) < 2:
        return
    dest = positional[-1]
    if remote_host(dest) != alias:
        return  # download; nothing further to check
    if any(a == "--del" or a.startswith("--delete") or a == "--remove-source-files" for a in opts):
        block("rsync --del/--delete/--remove-source-files are not allowed (the gate refuses them too)")

    dest_path = dest.split(":", 1)[1].lstrip("/")

    job_scripts = []
    for p, contents_only in expand_local_sources(positional[:-1], cwd):
        if p.is_file() and p.suffix == ".sh":
            remote_path = (dest_path + p.name) if (not dest_path or dest_path.endswith("/")) else dest_path
            if is_jobs_remote_path(remote_path):
                job_scripts.append(p)
        elif p.is_dir():
            for c in sorted(p.rglob("*.sh")):
                rel = c.relative_to(p).as_posix()
                if not contents_only:
                    rel = f"{p.name}/{rel}"
                remote_path = posixpath.join(dest_path, rel) if dest_path else rel
                if is_jobs_remote_path(remote_path):
                    job_scripts.append(c)

    run_checker(job_scripts, cfg)


def run_checker(scripts, cfg):
    if not scripts:
        return
    conf = os.path.expanduser(cfg["gate_conf"])
    if not os.path.exists(conf):
        block(f"cannot pre-check job scripts: {conf} not found (copy the HPC's agent_gate.conf there)")
    checker = os.path.expanduser(cfg["checker"])
    if not (os.path.isfile(checker) and os.access(checker, os.X_OK)):
        block(f"cannot pre-check job scripts: checker {checker} not found or not executable "
              "(fix 'checker' in hpc_guard.json, or remove it to use this repo's copy)")
    cmd_base = [checker, "--config", conf]
    failures = []
    for s in scripts:
        try:
            r = subprocess.run(cmd_base + [str(s)], capture_output=True, text=True)
        except OSError as e:
            block(f"cannot pre-check job scripts: {e}")
        if r.returncode != 0:
            failures.append(f"{s}:\n{r.stdout.strip() or r.stderr.strip()}")
    if failures:
        kind = "job script(s)"
        block(f"{kind} fail the HPC policy; fix before uploading:\n" + "\n".join(failures))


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

    if not REMOTE_RE.search(command) and not any(v in command for v in FORBIDDEN_ENV_VARS):
        return 0

    # Remote tools hidden inside command substitutions cannot be checked reliably,
    # and a substitution the local shell expands could send local data out.
    live, unquoted = live_substitution(command)
    if re.search(r"(\$\(|`).*" + REMOTE_RE.pattern, unquoted, re.DOTALL):
        block("run ssh/rsync as plain commands, not inside $(...) or backticks")

    try:
        segments = split_segments(command)
    except ValueError as e:
        block(f"could not parse command ({e}); simplify it")

    cwd = Path.cwd()
    for words in segments:
        prog, args = program_and_args(words)
        if prog is None:
            continue
        if prog == "cd" and len(args) == 1 and not args[0].startswith("-"):
            target_dir = Path(os.path.expanduser(args[0]))
            cwd = target_dir if target_dir.is_absolute() else (cwd / target_dir)
            continue
        if prog in (REMOTE_TOOLS | SHELLS) and live:
            block("run ssh/rsync as plain commands, not with $(...) or backticks")
        if prog in SHELLS and any(REMOTE_RE.search(w) for w in args):
            block("run ssh/rsync directly, not through bash -c / eval / xargs / env")
        if prog not in REMOTE_TOOLS:
            continue
        if prog in {"scp", "sftp", "sshfs", "mosh", "autossh"}:
            if any(remote_host(a) or a.split("@")[-1] == cfg["agent_alias"] for a in args):
                block(f"{prog} is not supported; use 'rsync FILE {cfg['agent_alias']}:projects/<project>/jobs/' instead")
            if not cfg["allow_other_hosts"]:
                block(f"{prog} is not allowed")
            continue
        if prog == "ssh":
            check_ssh(args, cfg)
        elif prog == "rsync":
            check_rsync(args, cfg, cwd)
    return 0


if __name__ == "__main__":
    sys.exit(main())
