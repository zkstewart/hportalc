# Code & Documentation Review — `hportalc`

This review examines the scripts, configuration templates, tests, and documentation in `hportalc` against the project's stated goals:

- Connecting a local LLM agent to a PBS-managed HPC over SSH.
- Declaring a working directory where the agent can read, write, upload, and download files, while keeping everything outside off limits.
- Applying practical safety checks to job scripts (e.g., preventing `rm -rf $NOT_A_REAL_VARIABLE` from wiping data) without unduly impeding real HPC analyses.

Overall, the architecture is strong and thoughtful: using an SSH `authorized_keys` forced command (`agent_gate.sh`) as the server-side trust boundary, isolating `ControlPath` and `IdentitiesOnly` locally, tracking gate-submitted job IDs in a ledger outside the writable staging directory, snapshotting submitted scripts, using `readlink -e` for read-root enforcement, and maintaining an honest threat model with a mock test suite are all solid engineering choices.

Below are concrete bugs, security/safety gaps, workflow mismatches, and improvements identified during review, ordered by severity. Each item includes exact file/line references and a concrete reproducer or fix so the original implementor can independently verify agreement.

---

## 1. Critical / High-Severity Issues

### 1.1 `hpc_guard.py`: Multi-line Bash commands bypass the hook completely
- **Location:** `local/claude/hooks/hpc_guard.py:63-73`
- **Issue:** `split_segments()` uses `shlex.shlex(command, posix=True, punctuation_chars=";&|()<>")`, leaving `\n` in `lex.whitespace`. As a result, newlines are treated like spaces rather than command separators.
- **Reproducer:**
  ```bash
  echo "checking"
  ssh hpc rm -rf /scratch/data
  ```
  `split_segments()` merges both lines into a single segment `['echo', 'checking', 'ssh', 'hpc', 'rm', '-rf', '/scratch/data']`. `program_and_args()` sees `prog = "echo"` and allows the command. Even legitimate multi-line workflows like `cd hpc_jobs\nrsync -av agent_bad.sh hpc-agent:jobs/` completely skip `check_rsync()` and the pre-upload script check.
- **Fix:** Treat `\n` as a command terminator in `shlex` (e.g., set `lex.whitespace = " \t\r"` and include `\n` in `punctuation_chars` and the separator check).

### 1.2 `agent_gate.sh`: Symlink escape risk via `rrsync` (upload/download and PBS `-o`/`-e`)
- **Location:** `hpc/bin/agent_gate.sh:112-115`, `config/agent_gate.conf.example:45-46`, `docs/hpc-setup.md:45-48`, `local/claude/CLAUDE.md.example:27`
- **Issue:**
  1. `CLAUDE.md.example` instructs the agent to use `rsync -av`, which includes `-l` (`--links`, preserve symlinks).
  2. `RRSYNC_OPTS=(-no-del)` does not pass `-munge` (`--munge-links`). An agent can upload a symlink into `STAGE_DIR` pointing outside `STAGE_DIR` (e.g., `logs/out -> /home/user/.ssh/authorized_keys` or `jobs/secret -> /scratch/private/file`).
  3. If the HPC uses the older Perl `rrsync` (explicitly suggested as a fallback in `docs/hpc-setup.md:45-48`), downloading with `-L` (`--copy-links`) or uploading with `-K` (`--keep-dirlinks`) can read or write arbitrary files outside `STAGE_DIR`.
  4. Even with modern Python `rrsync` (3.2.4+), a symlink uploaded into `~/agent_jobs/logs/` can be targeted by `#PBS -o logs/<symlink>`, because `check_job_script.sh` only checks the lexical path string (not symlink targets), allowing PBS to overwrite files outside `STAGE_DIR`.
  5. Following `docs/hpc-setup.md:48` (`RRSYNC_OPTS=()` for Perl `rrsync`) also silently removes server-side `--delete` / `--remove-source-files` protection.
- **Fix:**
  - Add `-munge` to `RRSYNC_OPTS` when using modern `rrsync` (`RRSYNC_OPTS=(-no-del -munge)`), or instruct/enforce `rsync -rtv` (no `-l`, no `-L`, no `-K`, no `-p`/`-D`).
  - As defense-in-depth inside `agent_gate.sh` (before `exec "$RRSYNC"`), inspect `ARGS` for `--delete*`, `--del`, `--remove-source-files`, `-L`/`--copy-links`, `-K`/`--keep-dirlinks`, and `-l`/`--links` (or short-flag bundles containing them, being careful with rsync's `-e.` protocol string).

### 1.3 `agent_gate.sh`: TOCTOU race and filename collision in `qsub`
- **Location:** `hpc/bin/agent_gate.sh:166-198`
- **Issue:**
  1. `agent_gate.sh` checks `$script` (line 169), hashes `$script` (line 180), copies `$script` to `$snap` (line 182), and then submits **`$script`** (line 185) instead of **`$snap`**. Because `$script` lives inside the agent-writable `$STAGE_DIR/jobs/`, a concurrent `rsync` over the multiplexed SSH connection can overwrite `$script` between check and `qsub`, or between snapshot and `qsub`.
  2. `$snap` uses `$(date +%Y%m%dT%H%M%S)_${sha:0:12}.sh`, which collides if the same script is submitted twice within the same second.
  3. `active_agent_jobs` check + `qsub` + ledger append are not serialized (no `flock`), so concurrent `qsub` calls can exceed `MAX_ACTIVE_JOBS` and interleave ledger appends on network filesystems (NFS/Lustre/GPFS).
- **Fix:**
  - Copy `$script` to a private temp file created with `mktemp "$STATE_DIR/submitted/pending.XXXXXX.sh"` *first*.
  - Run `$CHECKER` and `sha256sum` on `$snap`, and pass **`$snap`** to `"$QSUB"`.
  - Wrap the active-job check, `qsub`, and ledger update in `flock` on a lockfile under `$STATE_DIR/`.

### 1.4 `check_job_script.sh`: Multiple `#PBS` directive parsing bypasses
- **Location:** `hpc/bin/check_job_script.sh:87-184`
- **Issue:** `#PBS` validation currently uses a denylist of flags and unquoted token splitting (`read -r -a toks`), leading to several bypasses:
  1. **Bundled boolean flags bypass `-I`, `-h`, `-z`, `-X`:** `#PBS -VI` parses as `opt="V"`, `val="I"`, `takes_value=0`. Because `V` is not handled in the `case`, `-I` is silently ignored and passes.
  2. **Quoted values bypass `-o`/`-e` and resource limits:** `#PBS -o "/etc/evil"` sets `val='"/etc/evil"'`, which does not start with `/`, so `check_output_path` allows it! Similarly, `#PBS -l "select=10:ncpus=64"` sets `k='"select'`, which is silently ignored by `apply_resource`.
  3. **Comma-separated `-W` attributes bypass `ALLOWED_W_DIRECTIVES`:** `#PBS -W depend=afterok:1234,block=true` or `#PBS -W depend=afterok:1234,stageout=/etc/passwd@host:/tmp/` passes because line 175 only checks `wkey="${val%%=*}"` (`depend`) before the first `=`. (`stagein`/`stageout` can copy files to/from arbitrary hosts.)
  4. **Dangerous `#PBS` directives are silently allowed:** `-S /usr/bin/python3` (switches the job interpreter to Python, bypassing shell denylist patterns), `-q <restricted_or_gpu_queue>`, `-V` (exports login-node environment), `-v` (arbitrary env injection), `-M`/`-m` (sending emails), `-u`/`-A`.
  5. **Unknown resource keys are silently ignored in `apply_resource()`:** `nodes=10:ppn=32` (Torque compatibility syntax still accepted on many PBS setups), `pmem=500gb`, `vmem=500gb`, `place=excl`, `cput=...`, `gpus=4` have no matching `case` branch and are ignored.
  6. **Multi-chunk `select` syntax (`+`) and bare `select=N` are misparsed:**
     - `#PBS -l select=1:ncpus=4:mem=8G:mpiprocs=1+10:ncpus=2:mem=8G` ignores `mpiprocs=1+10` and multiplies the second chunk's `ncpus=2` by `1` instead of `10` (counting 6 CPUs instead of 24).
     - `#PBS -l select=100` (valid PBS syntax for 100 1-CPU chunks) has empty `rest`, so it is ignored completely.
  7. **Duplicate `#PBS -l walltime=...` / `#PBS -J ...` silently overwrite earlier values** instead of rejecting duplicates.
  8. **Tilde/variable paths in `-o`/`-e`:** `#PBS -o ~/evil` and `#PBS -o $HOME/evil` and bare `#PBS -o` (empty value) are not rejected.
- **Fix:**
  - Switch `#PBS` options to an **explicit allowlist** (e.g., `-N`, `-l`, `-P`, `-j`, `-o`, `-e`, `-W`, `-J`, and optionally `-q` with an `ALLOWED_QUEUES` config list). Reject any other flag, any bundled flags, and any quotes/tilde/`$` in `#PBS` directive values.
  - In `-W`, split `$val` on `,`, validate every `key=value` pair against `ALLOWED_W_DIRECTIVES`, and validate `depend=...` syntax with the same strict regex used in `agent_gate.sh`.
  - In `apply_resource()`, allowlist known resource keys and reject unknown ones; require positive (`> 0`) values for `walltime`, `ncpus`, `mem`; split `select=` values on `+` and account for bare `select=N`; reject duplicate `walltime`, `N`, and `J` directives.

---

## 2. Medium-Severity Bugs & Safety Gaps

### 2.1 Workflow / Architecture Mismatch: `STAGE_DIR` vs `WORKDIR` for uploads & downloads
- **Location:** `config/agent_gate.conf.example:20-33`, `hpc/bin/agent_gate.sh:112-115`, `hpc/bin/agent_gate.sh:224-260`, `templates/agent_job_template.sh:32`
- **Issue:** The desired workflow is a declared working directory where the agent can read, write, upload, and download files (with everything outside off limits). Currently:
  - `rsync` (upload & download) is locked exclusively to `STAGE_DIR` (`~/agent_jobs`), which usually sits on `$HOME` (often a small quota on HPCs).
  - Pipeline outputs live in a separate `WORKDIR` (e.g., `/scratch/.../workdir`), which is only accessible via `READ_ROOTS` (`ls`/`head`/`tail`/`cat`), where `cat` is capped at 1 MiB and unsuitable for binary files (plots, images, tables, archives).
  - Thus, the agent **cannot upload data/config files to `WORKDIR`** and **cannot download results from `WORKDIR`** to the local PC.
  - Conversely, if a user tries to unify them by setting `STAGE_DIR` to the `/scratch` working directory, `hpc/install.sh:54` runs `chmod 700 "$STAGE_DIR"` (which may break group permissions on shared scratch dirs), and `hpc_guard.py:161-168` blocks uploading any non-PBS `.sh` helper scripts (see 2.5 below).
- **Recommendation:** Decide explicitly between:
  - **Option A (Unified workspace):** Make `STAGE_DIR` (or `AGENT_WORKDIR`) configurable on `/scratch` (with `jobs/` and `logs/` inside it), avoid unconditionally `chmod 700` on existing shared directories, and limit PBS-header checks in `hpc_guard.py` to scripts uploaded to `jobs/`.
  - **Option B (Explicit sync roots):** Keep `STAGE_DIR` for scripts/logs, and optionally allow read-only `rrsync -ro` downloads from a configured `DOWNLOAD_ROOT` / `WORKDIR` (e.g., via a separate `download` command or path check).

### 2.2 `agent_gate.sh`: Crashes under `set -u` and octal arithmetic edge cases
- **Location:** `hpc/bin/agent_gate.sh:50, 106-107, 114, 185, 211, 235-236, 248` and `hpc/bin/check_job_script.sh:163-164`
- **Issues:**
  1. **Unset `SSH_CLIENT` crashes `audit()` (`agent_gate.sh:50`):** `local client="${SSH_CLIENT%% *}"` fails with `SSH_CLIENT: unbound variable` under `set -u` if `SSH_CLIENT` is unset (even though line 51 has `${client:-local}`). Fix: `local client="${SSH_CLIENT:-}"; client="${client%% *}"`.
  2. **Whitespace-only command crashes (`agent_gate.sh:106-107`):** `ssh hpc-agent "   "` passes `[[ -n "$CMD" ]]`, produces an empty `ARGV=()`, and crashes at `VERB="${ARGV[0]}"` without logging or denying cleanly. Fix: `(( ${#ARGV[@]} > 0 )) || deny ...`.
  3. **Octal parsing crashes (`agent_gate.sh:248`, `check_job_script.sh:163-164`):** `tail -n 08 file` crashes in `(( n <= MAX_TAIL_LINES ))` with `value too great for base (error token is "08")`. Same for `#PBS -J 08-10`. Fix: use `10#$n`, `10#$s`, `10#$e`, `10#$st`.
  4. **Bash < 4.4 empty array expansion under `set -u`:** Expanding empty arrays like `"${RRSYNC_OPTS[@]}"` (especially when `RRSYNC_OPTS=()`), `"${dep[@]}"`, `"${flags[@]}"`, `"${ARGS[@]}"` crashes on older HPC login nodes running Bash 4.2/4.3. Use `${arr[@]+"${arr[@]}"}` for portability.
  5. **Unchecked `readlink -f "$STAGE_DIR"` (`agent_gate.sh:36`):** Because `set -e` is off, if `$STAGE_DIR`'s parent doesn't exist, `readlink -f` fails silently leaving `STAGE_DIR=""`. Validate `STAGE_DIR` is non-empty, not `/`, not `$HOME`, and does not contain `$CONF`, `$SELF_DIR`, or `$HOME/.ssh`.

### 2.3 `check_job_script.sh` & `DENY_PATTERNS`: Gaps for accidental wipes AND usability friction for real analyses
- **Location:** `hpc/bin/check_job_script.sh:223-233`, `config/agent_gate.conf.example:73-82`
- **Safety gaps (specifically for `rm -rf $NOT_A_REAL_VARIABLE`):**
  1. **`set -u` (`nounset`) is not required:** Requiring `set -u` (or `set -euo pipefail`, as in `templates/agent_job_template.sh`) directly prevents `$NOT_A_REAL_VARIABLE` from expanding to empty string before *any* command runs (`rm`, `mv`, `>`, `rsync`).
  2. **No syntax or static check (`bash -n` / optional `shellcheck`):** Running `bash -n "$SCRIPT"` catches syntax errors before queueing. Optionally invoking `shellcheck -S warning` (if installed) catches unassigned variables (`SC2154`) and `rm -rf "${VAR}/"` (`SC2115`) statically.
  3. **CRLF line endings not checked:** Because the local environment is Windows/WSL, a script with `\r\n` endings will fail subtly in regex parsing and fail on the HPC compute node with `bad interpreter`. Reject `\r` with a clear message.
  4. **Simple `DENY_PATTERNS` misses:**
     - `rm -v -rf "$DIR"` and `rm "$DIR" -rf` (GNU `rm` allows options after operands) and multi-line `rm \\\n -rf` are missed because the regex only inspects the first argument on a single line.
     - `rsync --del` (valid rsync shorthand for `--delete-during`) is missed by `rsync[[:space:]].*--(delete|remove-source-files)`.
     - `#PBS -J 1-1` passes even when `MAX_ARRAY_SUBJOBS=0` (line 215 checks `array_n > 1`).
- **Usability friction for real analyses:**
  - The `rm` pattern blocks `rm -f single_file` (not just recursive `-r`/`-R`). Under `set -euo pipefail`, scripts commonly use `rm -f tmp.file` so removing an optional temporary file doesn't abort the job. Blocking `-r`/`-R`/`--recursive` while either allowing `rm -f` on non-glob relative paths or documenting `rm tmp.file || true` reduces friction.
  - Blocking *all* recursive removal can impede storage-heavy bioinformatics pipelines (e.g., Hi-C / Nanopore assembly) that need to clean up hundreds of GB of intermediate directories under `$TMPDIR` / `$PBS_JOBFS`. Consider documenting safe cleanup patterns (e.g., writing intermediates to `$TMPDIR`/`$PBS_JOBFS`, which PBS automatically wipes when the job exits!).

### 2.4 `hpc_guard.py`: Additional parser & filter bugs
- **Location:** `local/claude/hooks/hpc_guard.py`
- **Issues:**
  1. **`autossh` is missing from `mentions_remote` (`line 202`) and `SHELLS` check (`line 219`):** Even though `autossh` is in `REMOTE_TOOLS` (`line 36`), `mentions_remote` returns early with exit `0` (ALLOW) whenever a command uses `autossh`.
  2. **`WRAPPERS` fails when wrappers take option values (`lines 80-83`):** `timeout 30 ssh hpc ls`, `nice -n 10 ssh hpc ls`, and `sudo -u root ssh hpc ls` stop skipping at `30`/`10`/`root`, treating that argument as `prog` and bypassing `check_ssh()`.
  3. **`check_rsync()` mishandles options with separate arguments (`lines 147-158`):**
     - `rsync -av agent_bad.sh hpc-agent:jobs/ --exclude '*.bak'` puts `'*.bak'` at `positional[-1]`, misclassifying the upload as a download and skipping `--delete` and `check_job_script.sh`!
     - `rsync -av --exclude foo:bar src/ dst/` falsely treats `foo:bar` as a remote host `foo` and blocks a local rsync.
  4. **`check_rsync()` skips globs and `cd`-prefixed uploads (`lines 161-168`):** `rsync -av hpc_jobs/*.sh hpc-agent:jobs/` fails `Path("hpc_jobs/*.sh").is_file()`, silently skipping `check_job_script.sh`. Same for `cd hpc_jobs && rsync -av agent_bad.sh hpc-agent:jobs/`.
  5. **`RSYNC_RSH` / `RSYNC_CONNECT_PROG` env vars bypass `-e` check (`lines 78-79, 144-146`):** `RSYNC_RSH="ssh -o ControlPath=/tmp/sock" rsync -av x hpc-agent:jobs/` strips the `VAR=value` prefix in `program_and_args()` and never checks `RSYNC_RSH`.
  6. **`KEY_MATERIAL` misses `~/.ssh` without a trailing slash (`line 42`):** `ls -la ~/.ssh` or `cd ~/.ssh` does not match `\.ssh/`. Change to `\.ssh(/|\b)`.
  7. **`check_ssh()` allows `user@hpc-agent` (`line 109`):** `a.split("@")[-1]` treats `otheruser@hpc-agent` as matching `hpc-agent`, allowing the username in `~/.ssh/config` to be overridden. Require exact match `a == alias`.
  8. **Broken `hpc_guard.json` fails open (`line 54`):** Invalid JSON raises an unhandled exception (exit code `1`), which Claude Code treats as a non-blocking hook error rather than a block (exit code `2`). Catch exceptions and `block()` on config errors.
  9. **False positives on `$(...)` (`lines 202-208`):** Any non-SSH command containing both `$(...)` and the word `ssh`/`rsync` (e.g., `git commit -m "fix ssh $(date)"`) is blocked.

### 2.5 `hpc_guard.py`: Blocks uploading non-PBS helper `.sh` scripts
- **Location:** `local/claude/hooks/hpc_guard.py:161-168`
- **Issue:** Any `*.sh` file uploaded via `rsync` (individually or inside an uploaded directory) is run through `check_job_script.sh`. If an analysis pipeline includes helper `.sh` scripts (not intended for `qsub`, therefore lacking `#PBS` directives), `hpc_guard.py` will block the upload.
- **Fix:** Only run full PBS header checks on scripts uploaded to `jobs/` (or matching `${JOB_NAME_PREFIX}*.sh`), or add a `--content-only` mode to `check_job_script.sh` for non-PBS helper scripts.

### 2.6 Login-node resource protection gaps (`head`/`tail` and `qstat`)
- **Location:** `hpc/bin/agent_gate.sh:209-214, 238-252`
- **Issues:**
  1. **`head`/`tail` have no byte cap:** On bioinformatics files (e.g., single-line FASTA chromosomes or large JSON), `head -n 10 assembly.fasta` can stream hundreds of MBs/GBs on the login node. Cap output bytes (e.g., pipe through `head -c "$MAX_CAT_BYTES"` or document the risk).
  2. **`qstat -f` without a job ID or `-u`:** `agent_gate.sh` allows `qstat -f` or `qstat -xf` across the entire cluster, which dumps all users' jobs and can overload `pbs_server` on busy HPCs. Also `@` in `qstat_arg_re` allows querying other PBS servers. Consider allowlisting specific `qstat` flags and requiring either a job ID or `-u $USER` with `-f`/`-x`.
  3. **`check_job_script.sh` forks `grep` per line × per pattern (`lines 224-233`):** A 500-line script with 8 denylist patterns spawns 4,000 `grep` processes on the login node. Use bash `[[ "$line" =~ $pat ]]` (zero forks) or a single `awk`/`grep -nEf` pass.

---

## 3. Low-Severity / Operational & Documentation Issues

### 3.1 `hpc/install.sh` rough edges
- **Unknown flags silently trigger real installation (`line 17`):** Running `hpc/install.sh --dryrun` or `hpc/install.sh --help` leaves `DRY=0` and performs the install! Explicitly parse args and reject unknown flags.
- **`--dry-run` skips the non-login tool check (`line 59`):** On a fresh install, `agent_gate.conf` does not exist yet during `--dry-run`, so `source ... || exit 0` exits silently without reporting missing PBS/rrsync tools. Fall back to `config/agent_gate.conf.example` during `--dry-run`.
- **`chmod 700 "$STAGE_DIR"` (`line 54`):** Safe for `~/agent_jobs`, but could unexpectedly strip group permissions if `STAGE_DIR` is pointed at a shared scratch/project directory.

### 3.2 `hpc/protect_data.sh` edge cases
- **Group permissions on `--undo` (`lines 42, 45`):** `--apply` runs `chmod -R a-w`, whereas `--undo` runs `chmod -R u+w`, which does not restore `g+w` if the directory was previously group-writable. Document this clearly.
- **Additional safety guards (`line 35`):** Consider also refusing `/scratch/$USER`, `$STAGE_DIR`, and `$STATE_DIR` so a user doesn't accidentally make their own scratch root or agent staging directory read-only.

### 3.3 `agent_gate.sh` minor polish
- **Audit log TSV integrity (`lines 51, 186, 192`):** Detail strings (`$2`) from `qsub` stderr can contain newlines/tabs, breaking the one-line-per-request TSV format of `gate.log`. Sanitize `\n` and `\t` in `$2`.
- **Duplicate `STAGE_DIR` in `help` output (`line 145`):** `Read roots: $STAGE_DIR ${READ_ROOTS[*]}` prints `$STAGE_DIR` twice because `agent_gate.conf.example` already includes `"$STAGE_DIR"` in `READ_ROOTS`.
- **Integer-division error messages in `check_job_script.sh` (`lines 200, 212`):** `walltime=48:30:00` reports `walltime 48h exceeds limit of 48h`, and `mem=220500M` reports `mem 220G exceeds limit of 220G`. Format with decimal precision (like the `OK:` line already does) or report exact values.
- **`active_agent_jobs()` and `qselect` / array jobs (`lines 90-96`):**
  - If `live` has empty lines, `grep -f` could behave unexpectedly; filter empty lines (`grep -v '^$'`).
  - Consider passing explicit states to `qselect` (e.g., `-s QRHWTSEB`) once verified on the target PBS cluster so finished/history jobs don't count against `MAX_ACTIVE_JOBS`.
  - Document that if `MAX_ARRAY_SUBJOBS > 0` is ever enabled, an array job (`1234[]`) counts as 1 active job and individual subjobs (`1234[1]`) won't match `ledger_has`.

### 3.4 SSH & Local Configuration Improvements
- **`ControlPath` 108-byte limit (`local/ssh/config.example:25`):** `~/.ssh/cm-hportalc-agent-%r@%h:%p` can exceed Linux's 108-byte Unix socket path limit on long hostnames/usernames. Using `%C` (`~/.ssh/cm-hportalc-agent-%C`) avoids this.
- **Preventing agent hangs when ControlMaster expires (`local/ssh/config.example`, `docs/local-setup.md`):** If the agent key has a passphrase or the HPC requires 2FA, and the 4h `ControlPersist` socket expires, the agent's `ssh hpc-agent ...` call will hang waiting for interactive input. Setting `BatchMode yes` in `Host hpc-agent` (and instructing the human to open the master with `ssh -o BatchMode=no -fN hpc-agent`) makes expired sessions fail fast with a clear message instead of hanging.
- **Hardcoded personal/institutional details across example files:**
  - The owner's home path (`/home/<user>/...`) appears in `docs/hpc-setup.md`, `docs/local-setup.md`, `local/claude/settings.json.example`, `local/claude/hooks/hpc_guard.json.example`, `local/claude/CLAUDE.md.example`.
  - The owner's PBS project code (`#PBS -P ...`) and project scratch paths (`/scratch/<user>/<project>/...`) appear in `templates/agent_job_template.sh` and `docs/hpc-setup.md`.
  - The cluster's server name (in example job IDs) appears in `README.md` and `local/claude/CLAUDE.md.example`.
  - If the repo will be public on GitHub, replace these with placeholders (`CHANGE_ME` / `<USER>` / `<REPO_DIR>`).
- **Document `PBS_O_WORKDIR`:** `agent_gate.sh:184` runs `qsub` from `$STAGE_DIR/logs`, so `PBS_O_WORKDIR` is always `~/agent_jobs/logs`. Mention this in `CLAUDE.md.example` and `agent_job_template.sh` so the agent never assumes `PBS_O_WORKDIR` is `jobs/` or `WORKDIR`.
- **Local `settings.json.example` defense-in-depth:** `deny` prevents `Edit`/`Write` on `~/.config/agent_gate/**` and `hportalc/**`, but `hpc_guard.py` does not block `Bash` commands from modifying those paths locally (note: the HPC enforces its own copy of `agent_gate.conf`, so this only affects the local pre-check).
- **Agent-agnostic framing:** The HPC side (`agent_gate.sh` + `check_job_script.sh`) works with any local LLM agent (not just Claude Code). Only `local/claude/` is Claude Code–specific. Worth clarifying in `README.md` if you plan to use other local agents.

---

## 4. Stronger Isolation Options to Consider (Future / Optional)

As `docs/threat-model.md` rightly notes, the main fundamental gap is that **PBS jobs run on compute nodes with the human's full UID permissions** (so jobs can read/write outside `WORKDIR` unless prevented by OS permissions). Two options beyond `protect_data.sh`:

1. **Separate HPC service/project account** (already noted in `docs/threat-model.md`): cleanest OS-level boundary if HPC admins permit it.
2. **Apptainer / Singularity container wrapper for jobs:** Most HPCs provide rootless Apptainer/Singularity. If `agent_gate.sh` or a job wrapper runs workloads via `apptainer exec --containall --no-home --bind "$WORKDIR:$WORKDIR" --bind "$INPUT_DIR:$INPUT_DIR:ro" <image> ...`, compute jobs genuinely cannot see `~/.ssh`, `~/.config/agent_gate`, or any files outside the explicitly bound working and read-only input directories — even under your own UID.

---

## 5. Recommended Test Additions (`tests/run_tests.sh`)

Add regression tests covering the findings above:

- **`check_job_script.sh`:**
  - Bundled flags (`#PBS -VI`, `#PBS -Vh`, `#PBS -Vz`).
  - Quoted directive paths/resources (`#PBS -o "/etc/passwd"`, `#PBS -l "select=10:ncpus=64"`).
  - Comma-separated `-W` (`#PBS -W depend=afterok:1001,block=true`, `,stageout=...`).
  - Disallowed `#PBS` flags (`#PBS -S /usr/bin/python3`, `#PBS -V`).
  - Multi-chunk `select` with `+`, bare `select=100`, unknown resource keys (`nodes=10:ppn=32`), zero resources (`ncpus=0`).
  - `#PBS -J 1-1` with `MAX_ARRAY_SUBJOBS=0`, and `#PBS -J 08-10` (octal).
  - CRLF (`\r\n`) script rejection, missing `set -u` (if enforced), `rm -v -rf`, `rm dir -rf`, `rsync --del`.
- **`agent_gate.sh`:**
  - Unset `SSH_CLIENT`.
  - Whitespace-only `SSH_ORIGINAL_COMMAND="   "`.
  - `tail -n 08` (octal leading zero).
  - Empty `RRSYNC_OPTS=()`.
  - Submitting snapshot (`$snap`) rather than mutable `$script` path.
- **`hpc_guard.py`:**
  - Multi-line Bash commands (`echo hi\nssh hpc ls`, `cd hpc_jobs\nrsync -av agent_rm.sh hpc-agent:jobs/`).
  - `autossh hpc`.
  - Wrappers with value args (`timeout 10 ssh hpc ls`, `nice -n 5 ssh hpc ls`).
  - `RSYNC_RSH="ssh -i key" rsync ...` and `RSYNC_RSH="ssh hpc" rsync ...`.
  - `rsync` with globs (`hpc_jobs/*.sh`) and trailing options (`rsync -av agent_rm.sh hpc-agent:jobs/ --exclude '*.bak'`).
  - `ls ~/.ssh` (no trailing slash) and `ssh otheruser@hpc-agent help`.
  - Uploading a non-PBS helper `.sh` script (expected behavior once decided).

---

## 6. Implementation Status

All actionable findings in Sections 1–3 and the regression tests in Section 5 have been implemented in the working tree for review via `git diff`, with two deliberate choices left to the repository owner:

- **Personal/project identifiers** (username, PBS project code, project directory names, cluster name) in `templates/agent_job_template.sh` and docs were left intact so the user's personal workflow is not disrupted; scrub them before making the repository public.
- **Container / separate-account isolation** (Section 4) is documented in `docs/threat-model.md` as an optional future step depending on HPC admin policies.

> **Note (round 2):** the identifiers listed in 3.4 have since been replaced with placeholders, and the literal values have been removed from this document.
