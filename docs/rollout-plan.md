# Rollout plan

Nothing here has been tested on a real HPC. Go through these stages in order and
only move on once each one behaves as expected.

## Stage 0: questions for your HPC admins / acceptable-use policy

- [ ] Is automated, non-interactive SSH access (scripts or tools logging in for you) allowed?
- [ ] Are user-managed `~/.ssh/authorized_keys` honoured, and are `command="…"` /
      `restrict` / `from="…"` options allowed? (Some sites manage keys centrally.)
- [ ] Is SSH connection multiplexing (`ControlMaster`/`ControlPersist`) allowed, for how long, and is `MaxSessions` >= 2?
- [ ] Is 2FA required for every connection, and does it apply to key logins?
- [ ] Is there a policy on AI or LLM tools acting on your behalf, and on which data
      they may see (job logs and file listings are sent to the model provider)?
- [ ] Can a separate service or project account be created for automated work,
      with read-only group access to your data? (Stronger isolation still: the agent's
      account couldn't read or change your other data at all.)
- [ ] Any limits on job submission rate, total queued jobs, or login-node commands
      that `agent_gate.conf` should reflect?
- [ ] Are short, capped commands on the login node acceptable (the `run` verb: seconds
      of one core at nice 19, such as reading a gzipped file's first lines)? If not,
      set `ENABLE_RUN=0`.
- [ ] Is Linux Landlock enabled on the login and compute nodes
      (`cat /sys/kernel/security/lsm` lists `landlock`)? The sandbox depends on it.
- [ ] Is `/scratch` backed up or purged? (This affects how much protection you need.)
- [ ] Where do `qsub`/`qstat`/`qselect`/`rrsync` live (absolute paths)?

## Stage 1: local only (possible now)

- [ ] `tests/run_tests.sh` passes.
- [ ] Feed the hook a few commands by hand (setup.md step 11) and check the decisions.
- [ ] Run `hpc/bin/check_job_script.sh --config <conf> <script>` on some real
      pipeline job scripts and tune the limits so honest scripts pass.

## Stage 2: gate installed, human drives it

Install per setup.md (steps 1–9), then from your PC (not the agent). Run these
from the hportalc repo folder on your PC (`cd /path/to/hportalc`), because the
`rsync` lines use paths relative to it. If you're somewhere else, rsync fails with
`change_dir … failed: No such file or directory` before it reaches the HPC.
`$STAGE_DIR` below means the `STAGE_DIR` you set in `agent_gate.conf`
(`~/agent_jobs` by default). The checklist uses a project called `smoke`: add it
to `PROJECTS` first (setup.md, step 5).

- [ ] `ssh hportalc help` → help text.
- [ ] `ssh hportalc` (no command) → DENIED.
- [ ] `ssh hportalc 'ls; id'`, `ssh hportalc bash`, `ssh hportalc rm x` → DENIED.
- [ ] `ssh -t hportalc help` → no TTY (restrict) and still only the gate.
- [ ] `rsync -av templates/agent_job_template.sh hportalc:projects/smoke/jobs/` → file appears in `$STAGE_DIR/projects/smoke/jobs/`.
- [ ] `rsync -av --delete templates/ hportalc:projects/smoke/jobs/` → refused by the gate (nothing is deleted).
- [ ] `rsync -avL hportalc:projects/smoke/jobs/ /tmp/hportalc_test/` (or uploading a symlink and reading it via `cat`) → refused by the gate / munged by `rrsync`.
- [ ] `ssh hportalc check projects/smoke/jobs/agent_job_template.sh` → OK. The template passes as is; `check` only validates, it never submits.
- [ ] Submit a trivial job (`sleep 60; echo hi`) with tiny resources; `qstat`; read the log.
- [ ] `ssh hportalc qdel <one of YOUR non-agent jobs>` → DENIED.
- [ ] `ssh hportalc cat /etc/passwd` → DENIED; `cat` of a big file → DENIED.
- [ ] Submit a script containing `#PBS -o /somewhere/x.log` → DENIED with reasons.
- [ ] Protected data: from a normal shell, `touch` a file in a protected dir → Permission denied.
- [ ] Check `~/.agent_gate/gate.log` and `ledger.tsv` recorded all of the above.
- [ ] Locking works on your home filesystem: the first `ssh hportalc qsub …` succeeds.
      If every `qsub` is refused with "timed out waiting for qsub lock", `flock` isn't
      supported there (e.g. an NFS mount without locking). Nothing was submitted, but
      tell whoever maintains the gate.
- [ ] Finished jobs stop counting towards the job limits: once the `sleep 60` job
      has finished, run `qselect -u $USER` on the HPC with your normal account. Its job ID
      must **not** be listed (the gate counts active jobs from that list). If it is, finished
      jobs would pile up and the agent would be refused with "agent jobs already
      queued/running" after `MAX_ACTIVE_JOBS_PER_PROJECT` submissions.
- [ ] Projects: `ssh hportalc qsub projects/notlisted/jobs/x.sh` → DENIED ("not listed in
      PROJECTS"); `ssh hportalc jobs smoke` lists the `sleep 60` job; its log is in
      `projects/smoke/logs/`.
- [ ] Sandbox: a job that runs `rm -rf` on a folder in `projects/smoke/workdir/` removes it;
      one that writes to, or `rm -rf`s, `projects/smoke/jobs/` or a dummy folder outside the
      workdir gets "Permission denied" and changes nothing; one that reads a file outside
      the read roots gets "Permission denied"; `curl https://...` works and a connection
      to port 22 is refused.
- [ ] `run`: `ssh hportalc run smoke 'pwd; echo hi | tr a-z A-Z'` works; a write outside
      the workdir is refused; `run smoke sleep 999` is stopped at `RUN_TIMEOUT_SECONDS`.

## Stage 3: agent drives it, qsub on "ask"

- [ ] Add settings/hook and `CLAUDE.md` (Claude Code) or `AGENTS.md` (Antigravity) to a scratch project (setup.md step 11; not your real pipeline yet), with its own entry in `PROJECTS`.
- [ ] Ask the agent to run a small two-step job chain (`-W depend=afterok`).
- [ ] Approve each `qsub`/`rsync` prompt; watch how often it polls and how it reacts to DENIED.
- [ ] Review the audit log and submitted scripts afterwards.

## Stage 4: real pipeline

- [ ] Add a project per sample (projects.md) and put its inputs in `projects/<project>/data/` (read-only).
- [ ] Run one pipeline stage with the agent, qsub still on "ask".
- [ ] Run two sessions on different projects at once; check each stays in its own folders and job limit.
- [ ] Only after several clean runs, consider moving `qsub` to "allow".

## Known things to verify on the real system

- The output format of `qsub` (the gate takes the last line as the job ID) and `qselect`.
- Whether job IDs in `qselect` output match the ones `qsub` prints (the gate
  compares only the numeric part, so `1234.pbsserver` and `1234.pbsserver.example.edu` match).
- Whether array job IDs (`1234[]`) work with `qdel` and the ledger, if you enable arrays.
- Whether the forced-command environment has `$USER` set and PBS on `PATH`.

### Already verified on the target cluster (2026-11-27)

- PBS version 2026.1 (`qstat --version`).
- `qsub` exits cleanly and leaves no background process running.
- A non-login shell sees `/usr/bin/rsync` 3.2.7 and Python 3.9.
- `rrsync` was not installed. A copy from the rsync 3.2.7 source now lives in
  `~/.local/share/agent_gate/bin/`, points at `/usr/bin/rsync`, and supports
  `-munge`/`-no-del`, so the agent can upload with `rsync -av`.
- `flock` is available, so the gate serialises submissions.
