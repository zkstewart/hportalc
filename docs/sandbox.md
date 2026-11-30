# The sandbox: jobs and `run` can write only inside their workdir

The gate starts every agent job, and every `run` command, under `sandbox_exec`.
It uses the Linux kernel's
[Landlock](https://docs.kernel.org/userspace-api/landlock.html) feature to limit
what the command, and everything it starts, can change, read and connect to:

| | Allowed | Refused |
|---|---|---|
| Create, write, truncate, rename, delete | inside `projects/<project>/workdir/`; a job's `$TMPDIR`/`$PBS_JOBFS`; `/dev` (for `/dev/null`); anything in `SANDBOX_JOB_WRITE_EXTRA` | everywhere else: inputs in `data/`, other projects, `jobs/` and `logs/`, your home, the gate's config, ledger and scripts |
| Read and run programs | `SANDBOX_READ_ROOTS` (system folders, the cluster's software, your tool folders), `STAGE_DIR`, `READ_ROOTS`, the writable folders, and the stored job scripts | everything else: other scratch folders, the rest of your home, other users' data |
| TCP | jobs: connections to `SANDBOX_NET_PORTS` (default 80 and 443, for downloads); `run`: none | every other port, including ssh (22) and the PBS server, so a job cannot reach the login node or submit jobs from outside the sandbox |
| Signals (Landlock ABI 6+) | processes inside the sandbox | processes outside it |

The kernel enforces this, whatever does the deleting: `rm -rf`, Python's
`shutil.rmtree`, `find -delete`, a tool's own clean-up, or a variable that was
empty. A refused write fails with `Permission denied`. The sandbox cannot be
lifted from inside, and `sandbox_exec` sets `no_new_privs`, so setuid programs
can't step outside it either.

## What this means for job scripts and uploads

- **Job scripts have no command denylist.** `rm -rf`, `find -delete` and `chmod`
  are allowed. `ssh` and `qsub` need no ban: with no TCP to their ports, they fail.
- **`#PBS -o`/`-e` are rejected.** PBS writes those files itself, outside the
  sandbox, so they could land anywhere. Output always goes to
  `projects/<project>/logs/`.
- **Only job scripts are checked before upload.** The local hook checks `.sh`
  files bound for `projects/<project>/jobs/` (and any `agent_*.sh`). Other files,
  such as a pipeline repository's own scripts, upload as they are.
- **The `run` verb** (`ENABLE_RUN=1`, the default) runs a short shell command on the login
  node: `ssh hportalc run PROJECT 'zcat x.paf.gz | head'`. It starts in
  `projects/PROJECT/workdir/`, may write only there, has no TCP, runs at nice 19,
  and is capped by `RUN_TIMEOUT_SECONDS`, `RUN_CPU_SECONDS` (per process),
  `RUN_MEM_GB` (per process) and `RUN_MAX_OUTPUT_BYTES`. Only one runs at a time
  per project. Its memory cap limits reserved address space, which
  multithreaded libraries grow with the core count, so `run` sets
  `OMP_NUM_THREADS`, `OPENBLAS_NUM_THREADS` and `MKL_NUM_THREADS` to 1 unless they are
  already set. Raise `RUN_MEM_GB` if a tool still fails to start. It is for the things that take seconds, such as a pipeline's
  `status`/`decide` commands, `head` of a gzipped file or a quick count. Real
  work still goes in jobs.

## How a job is wrapped

At `qsub`, after the usual checks, the gate:

1. stores an exact copy of the script as `~/.agent_gate/scripts/<sha256>.sh`
   (mode 500, outside `STAGE_DIR`: neither uploads nor jobs can change it);
2. writes a wrapper: `#!/bin/bash`, the script's own `#PBS` lines, then
   `exec sandbox_exec --write <workdir> --write-env TMPDIR ... -- <stored script>`;
3. submits the wrapper, and keeps it as `~/.agent_gate/submitted/<jobid>.wrapper.sh`.

The stored script runs with its own `#!` line (for example `#!/bin/bash -l`), so
login-profile tools are on `PATH` as before. `XDG_CACHE_HOME` and
`MPLCONFIGDIR` point at `<workdir>/.cache` when unset, because the home
directory isn't writable. Tools that insist on writing to `~` print a warning or
fail. Add a folder to `SANDBOX_JOB_WRITE_EXTRA` only if you must.

**Temporary files.** `/tmp` is not writable. A job keeps the scheduler's
`$TMPDIR` (writable through `--write-env TMPDIR`); `run`, and a job whose
`$TMPDIR` is unset or not writable, get `<workdir>/.tmp` instead (`--tmp-dir`).
So `sort`, Python's `tempfile` and the like work without flags. Java ignores
`TMPDIR` and uses `/tmp`, so `sandbox_exec` adds `-Djava.io.tmpdir=$TMPDIR` to
`JAVA_TOOL_OPTIONS` unless that already sets `java.io.tmpdir`. Java then prints
`Picked up JAVA_TOOL_OPTIONS: ...` on stderr, which is harmless. (Without this,
a Java tool that writes temporary files fails with `java.io.IOException:
Permission denied` from `File.createTempFile`.)
A login profile that sets `TMPDIR` itself overrides this; unset it there, or set
it again in the job.

**Login-profile noise.** A site profile can print the same lines in every login
shell (on aqua, three `ssh-oscar.sh ... Permission denied` lines, since the
sandbox stops it touching the SSH folder, and a login banner). `run` drops
output lines matching `RUN_OUTPUT_FILTER` (extended regexes in
`agent_gate.conf`; empty by default, aqua's patterns in the example). Job logs
are not filtered.

## Requirements and checks

- Landlock ABI **4 or newer** (Linux 6.7, or a distribution kernel with it
  backported; RHEL 9.6+ ships ABI 6) on the **compute nodes**, and on the
  **login node** for `run`. `hpc/install.sh` reports the login node's ABI. For a
  compute node, submit a one-line job, or look at the first line of a sandboxed
  job's output: a node without it stops the job at once, with
  `sandbox_exec: this kernel's Landlock ABI is ...; refusing to run unprotected`.
- A system Python 3.6+ (`SANDBOX_PYTHON`, default `/usr/bin/python3`). It is
  run with `-I`, so `PYTHONPATH` and the current directory can't change it.
- `timeout` and `nice` (coreutils) on the login node, for `run`.

## What it does not cover

- **Permission, ownership, timestamp and extended-attribute changes** outside the
  workdir (`chmod`, `touch -d`, `setfacl`). Landlock doesn't restrict those.
  None of them deletes data, and a sandboxed job still can't write where it
  has changed permissions.
- **Whatever the read roots contain.** Keep `SANDBOX_READ_ROOTS` to system and
  tool folders. A tool that fails with `Permission denied` on a read usually
  needs its folder added there.
- **UDP and other non-TCP traffic.** Landlock limits TCP only. DNS still works.
- **Everything inside the workdir.** A job can wipe its own project's workdir.
  Copy out, or protect with `protect_data.sh`, results that matter.
- **Jobs submitted without the gate**, such as your own: they aren't wrapped.
