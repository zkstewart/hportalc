# Local-side setup (human, on your PC)

## 1. Create a dedicated key for the agent

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_hportalc_agent -C hportalc-agent
```

- Give it a passphrase if your workflow allows. You'd unlock it when opening the
  master connection (step 3), and the agent then reuses that connection.
- This key is useless on its own: the HPC only lets it run the gate.
- Copy `~/.ssh/id_ed25519_hportalc_agent.pub` into the HPC's `authorized_keys`
  as described in [hpc-setup.md](hpc-setup.md), step 4. **Don't** use
  `ssh-copy-id`. It would add the key without the `command=` restriction.

## 2. Add the SSH alias

Copy the `Host hpc-agent` block from `local/ssh/config.example` into
`~/.ssh/config`, **above** any `Host *` block, and fill in `HostName` and `User`.

Two settings matter for safety:

- `IdentitiesOnly yes` + `IdentityAgent none`: the alias only ever offers the
  restricted key, even if your personal key is loaded in `ssh-agent`.
- `ControlPath ~/.ssh/cm-hportalc-agent-…`: the multiplexed socket is unique to
  this alias. If it were shared with your personal alias, `ssh hpc-agent` could
  ride your unrestricted connection and skip the gate.

## 3. Opening the connection

If your HPC needs a password or 2FA, the agent can't answer the prompt. Open the
master connection yourself in a terminal:

```bash
ssh -fN hpc-agent
```

It stays up for `ControlPersist` (4h) after the last use. If you enable
`BatchMode yes` in `Host hpc-agent` (recommended so the agent fails fast instead
of hanging when the master connection expires), open the master with:

```bash
ssh -o BatchMode=no -fN hpc-agent
```

Check or close it with:

```bash
ssh -O check hpc-agent
```

```bash
ssh -O exit hpc-agent
```

If key-only login works without prompts, this step is optional.

## 4. Local copy of the gate config

Fetch the HPC's config so the local pre-upload check uses the same limits:

```bash
mkdir -p ~/.config/agent_gate
```

```bash
rsync -av hpc:.config/agent_gate/agent_gate.conf ~/.config/agent_gate/
```

Use your personal alias here, not `hpc-agent`.

## 5. Claude Code settings and hook

In the project where the agent will work (for example your pipeline's repository):

1. Merge `local/claude/settings.json.example` into `.claude/settings.json`
   (or `.claude/settings.local.json` if you don't want it committed). Adjust the
   absolute paths if this repo is not at `/path/to/hportalc`.
2. Copy `local/claude/hooks/hpc_guard.json.example` to
   `local/claude/hooks/hpc_guard.json` (in this repo, next to the hook) and adjust
   it if needed.
3. Add the contents of `local/claude/CLAUDE.md.example` to the project's `CLAUDE.md`.

### What the permission rules do

| Rule set | Commands | Why |
|---|---|---|
| allow | `ssh hpc-agent help/jobs/check/qstat/ls/head/tail/cat` | Read-only, so no prompt needed |
| ask | `ssh hpc-agent qsub/qdel`, `rsync` | You approve each submission while trialling. Move `qsub` to allow once you trust the setup. |
| deny | `ssh hpc`, `scp`, `sftp`, `ssh-add`, `ssh-keygen`; reading or editing `~/.ssh`, the gate config and this repo | Keeps the agent off your personal access and its own rules |

Change `ssh hpc` in the deny list to whatever your personal alias is called.

### What the hook does

`hpc_guard.py` runs before every Bash command:

- blocks any `ssh`/`rsync` to hosts other than `hpc-agent`, and any `scp`/`sftp`;
- blocks `ssh` options with `hpc-agent` (they could select another key or socket)
  and `rsync -e/--rsh/--rsync-path`;
- blocks commands mentioning `~/.ssh`, `ssh-add`, `ssh-keygen`;
- blocks `ssh`/`rsync` hidden in `$( )`, backticks, `bash -c`, `xargs`, etc.;
- **before an upload**, runs `check_job_script.sh` on each `.sh` being sent and
  blocks the upload if a script would be rejected on the HPC.

Test it without an HPC:

```bash
echo '{"tool_name":"Bash","tool_input":{"command":"ssh hpc ls"}}' | python3 local/claude/hooks/hpc_guard.py; echo "exit=$?"
```

That should print `BLOCKED` and `exit=2`.

## 6. Don't

- Don't run Claude Code with permission bypass enabled when this is set up. The ask and deny rules stop applying.
- Don't load the agent key into `ssh-agent` for other uses.
- Don't add the agent key anywhere else (GitHub, other servers).
