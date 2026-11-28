# Review round 2: response to `REVIEW.md`

Written by the original implementor after checking the `neon-review` changes
(commit `656cc67`). Every finding was checked against the code, and the suspicious
ones were reproduced with probes. All 144 tests on the branch passed before my
changes; 152 pass after them.

## Verdict

**I agree with almost all of the review.** Several findings were real bugs in my
original code, not just hardening:

- **1.1 multi-line commands bypassing the hook.** Confirmed: `echo hi⏎ssh hpc …` was allowed.
- **1.3 check-then-submit race.** Confirmed: the gate checked one file and submitted it by path, so it could change in between. Submitting the snapshot is the right fix.
- **1.4 `#PBS` parsing bypasses.** Bundled flags, quoted values and comma-joined `-W` values all got through. Moving to an allowlist is the right design.
- **2.2 `set -u` / octal-number edge cases.** `tail -n 08` was wrongly denied with a bash arithmetic error (it failed closed rather than crashing, but it was still a bug).
- **2.4 hook parser gaps.** Wrappers with values, `RSYNC_RSH`, `user@hpc-agent`, and invalid JSON failing open.

The implementation of those fixes is sound. Below are the places where I disagree,
where the fix introduced a new problem, or where a caveat was missing. Items marked
**Fixed** are in my commit on this branch.

## New problems in the round-1 changes

### A. The qsub lock leaks into `qsub` itself (Fixed)

The new `flock` opens fd 9 and then runs `qsub` with it still open. Any process
that `qsub` leaves running keeps holding the lock. PBS Pro's qsub can leave a
background helper process (its "qsub daemon"), and if that helper doesn't close the
fds it inherited, every later submission waits 30 s and then fails with "timed out
waiting for qsub lock". Reproduced with a mock `qsub` that leaves a background
process: the second submission blocked for the full lifetime of that process.

**Fix:** run `qsub` and `qselect` with `9>&-`. Regression test added. I confirmed
it fails without the fix.

### B. A submitted job's script can be lost (Fixed)

If `qsub` succeeds but prints something that isn't a job ID, the new `EXIT` trap
deletes the snapshot. The job may well be queued, but it is not in the ledger, and
now the exact script it ran isn't kept either. The original code kept the copy.

**Fix:** keep it as `submitted/unparsed_<time>_<sha>.sh` and log the path. Test added.

## Disagreements and missing caveats

### C. Symlinks with old Perl `rrsync` (1.2, partly fixed)

I agree with `-munge` and with filtering `-L`/`-K`. But the documented fallback for
old Perl `rrsync` (`RRSYNC_OPTS=()`) still leaves the attack that 1.2 itself
described. An uploaded symlink such as `logs/agent_x.o1234 -> ~/.bashrc` (job IDs
are predictable) makes PBS write job output through it. Filtering `-L`/`-K` doesn't
help, because the agent's normal `rsync -av` includes `-l`.

**Fix:** when `RRSYNC_OPTS` doesn't include `-munge`, the gate refuses uploads that
preserve symlinks and tells the agent to use `rsync -rt`. Downloads are unaffected.
Tests and a note in `docs/hpc-setup.md` added.

### D. Pointing `STAGE_DIR` at the work directory (2.1, doc caveat added)

Option A from 2.1 is fine, and it matches what the owner asked for. The new docs
didn't say that everything in `STAGE_DIR` becomes overwritable by upload
(`-no-del` blocks deletion, not overwrite). If someone points it at e.g.
`/scratch/.../human/` (the parent of `assembly/`, `hic/`, …), the agent could
overwrite input data.

**Change:** `docs/hpc-setup.md` now says `STAGE_DIR` must be a new, dedicated
directory, not a parent of inputs.

### E. Containers as an isolation option (§4, doc caveat added)

Running jobs inside an Apptainer container only isolates them if the *gate*
enforces it. The agent writes the job script, so it can simply leave the wrapper out. Added that
caveat to `docs/threat-model.md`. Enforcing it (a fixed wrapper job that runs the
agent's payload inside the container) is a sensible future step, but not
implemented.

### F. Small checker issues (Fixed)

- **`set -o errexit -o nounset` was rejected** as missing `set -u` (only
  `set -o nounset` directly after `set` matched). This is a common long form, so the regex now accepts
  `-u` / `-o nounset` anywhere among `set`'s arguments.
- **Disallowed options were reported twice.** `#PBS -m abe` gave "-m is not allowed" *and*
  "unexpected token 'abe'". The value token is now skipped.

## Agreed, but left as is (owner's call)

- **Blocking `rm -f` (2.3).** Keeping it blocked and documenting
  `rm file || true` is reasonable. Requiring `set -u` is the better defence against
  `rm -rf $NOT_A_REAL_VARIABLE` anyway, because it also covers `mv`, `>` and `cp`.
- **`#PBS -m`/`-M` (mail) not allowlisted.** Harmless to allow `-m` with values
  `[aben]`, but the conservative default is fine. Add `m` to `ALLOWED_PBS_OPTS` if
  you want job emails.
- **`set -u` position isn't checked.** A `set -u` after the dangerous line, or a
  `set +u` left on, still passes. This is acceptable for a speed bump.
- **`jobfs` is allowlisted but uncapped.** It's site-specific (NCI). Cap it or drop it
  from `ALLOWED_RESOURCES` once the HPC's resource names are known.
- **Helper scripts uploaded outside `jobs/`** get content-only checks locally, and no
  checks on the HPC side. That's consistent with "the denylist is a speed bump". The
  real protection is still read-only inputs.
- **Personal identifiers (3.4).** Done in a follow-up commit: usernames, the project
  code, project paths and the cluster name are now placeholders (`CHANGE_ME`,
  `<HPC_USER>`, `/path/to/hportalc`, `pbsserver`). Earlier commits still contain
  them; publish a fresh history if the repo goes public.

## Still to verify on the real HPC (adds to `docs/rollout-plan.md`)

- Whether PBS Pro's `qsub` on this cluster leaves a helper process running, and whether
  `qsub` from a forced-command session can reach the server.
- The `rrsync` version, and therefore whether `-munge` is available (it decides
  between `rsync -av` and `rsync -rt` for the agent).
- Whether `flock` works on the home filesystem (it's skipped if `flock` is
  missing; on NFS it's usually emulated with POSIX locks).
