#!/bin/bash
# run_tests.sh -- exercise check_job_script.sh, agent_gate.sh and hpc_guard.py
# locally, with mock PBS commands. No HPC or network access needed.

set -uo pipefail

TESTS="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(dirname "$TESTS")"
CHECKER="$REPO/hpc/bin/check_job_script.sh"
GATE="$REPO/hpc/bin/agent_gate.sh"
HOOK="$REPO/local/claude/hooks/hpc_guard.py"

T="$(mktemp -d)"
trap 'chmod -R u+w "$T" 2>/dev/null || true; rm -rf "$T"' EXIT

export HOME="$T/home"
export MOCK_STATE="$T/mock"
export USER=tester
mkdir -p "$HOME/.config/agent_gate" "$MOCK_STATE"
CONF="$HOME/.config/agent_gate/agent_gate.conf"
sed "s|__HPC_HOME__|$HOME|g" "$REPO/config/agent_gate.conf.example" > "$CONF"
cat >> "$CONF" <<EOF
QSUB="$TESTS/mocks/qsub"
QSTAT="$TESTS/mocks/qstat"
QDEL="$TESTS/mocks/qdel"
QSELECT="$TESTS/mocks/qselect"
RRSYNC="$TESTS/mocks/rrsync"
MAX_ACTIVE_JOBS_PER_PROJECT=3
MAX_ACTIVE_JOBS=0
PROJECTS=(p1 p2)
READ_ROOTS=("\$STAGE_DIR" "$HOME/workdir")
# The sections below test the text-denylist mode; the "sandbox" section turns SANDBOX on.
SANDBOX=0
SANDBOX_PYTHON="$(command -v python3)"
EOF
mkdir -p "$HOME/agent_jobs/projects/p1/jobs" "$HOME/agent_jobs/projects/p2/jobs" "$HOME/workdir" "$HOME/secret"
echo "result line" > "$HOME/workdir/result.txt"
echo "top secret" > "$HOME/secret/data.txt"
head -c 2000000 /dev/zero > "$HOME/workdir/big.bin"
printf '%2000000s\n' '' | tr ' ' 'A' > "$HOME/workdir/longline.txt"

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  \033[31mFAIL\033[0m %s\n%s\n' "$1" "${2:-}" | sed 's/^/        /;1s/^        //'; }

# ---------------------------------------------------------------------------
echo "check_job_script.sh"
expect_check_path() {   # expect_check_path ok|reject PATH [pattern] [extra_checker_args...]
    local want="$1" f="$2" pat="${3:-}"; shift 2; (( $# )) && shift
    local out rc label
    label="$(basename "$f")"
    out="$("$CHECKER" --config "$CONF" "$@" "$f" 2>&1)"; rc=$?
    if [[ "$want" == ok && $rc -eq 0 ]] || [[ "$want" == reject && $rc -eq 1 ]]; then
        if [[ -z "$pat" ]] || grep -q -- "$pat" <<< "$out"; then ok "$label -> $want"; return; fi
    fi
    bad "$label -> expected $want${pat:+ matching '$pat'} (rc=$rc)" "$out"
}
expect_check() { expect_check_path "$1" "$TESTS/fixtures/$2" "${3:-}"; }

expect_check ok     good.sh            "ncpus=4"
expect_check ok     select_ok.sh       "ncpus=8 mem=32.0G walltime=2.00h"
expect_check reject too_many_cpus.sh   "ncpus=64 exceeds"
expect_check reject too_much_mem.sh    "mem 500G exceeds"
expect_check reject too_long.sh        "walltime 72h exceeds"
expect_check reject select_too_big.sh  "ncpus=32 exceeds"
expect_check reject missing_walltime.sh "missing '#PBS -l walltime"
expect_check reject bad_name.sh        "must start with 'agent_'"
expect_check reject rm_rf.sh           "denied pattern"
expect_check reject chmod.sh           "denied pattern"
expect_check reject ssh_in_job.sh      "denied pattern"
expect_check reject nested_qsub.sh     "denied pattern"
expect_check reject touch_keys.sh      "denied pattern"
expect_check reject array.sh           "array jobs"
expect_check reject output_outside.sh  "must be inside"
expect_check reject interactive.sh     "interactive jobs"
expect_check reject w_block.sh         "-W block is not allowed"

# Regression tests for hardened check_job_script.sh
mkdir -p "$T/dyn"

cat > "$T/dyn/bundled_vi.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_vi
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -VI
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/bundled_vi.sh" "not allowed"

cat > "$T/dyn/quoted_out.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_qout
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -o "/etc/evil.log"
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/quoted_out.sh" "quotes"

cat > "$T/dyn/custom_shell.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_sh
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -S /usr/bin/python3
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/custom_shell.sh" "custom job shell"

cat > "$T/dyn/w_comma_bypass.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_wcomma
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -W depend=afterok:1001,block=true
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/w_comma_bypass.sh" "-W block is not allowed"

cat > "$T/dyn/w_depend_ok.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_wdep
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -W depend=afterok:1001.pbsserver:1002.pbsserver
set -euo pipefail
echo hi
EOF
expect_check_path ok "$T/dyn/w_depend_ok.sh" "ncpus=1"

cat > "$T/dyn/unknown_res.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_nodes
#PBS -l walltime=1:00:00,ncpus=1,mem=4G,nodes=10:ppn=32
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/unknown_res.sh" "resource 'nodes' is not allowed"

cat > "$T/dyn/multichunk_select_too_big.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_mchunk
#PBS -l walltime=1:00:00,select=1:ncpus=4:mem=8G:mpiprocs=1+10:ncpus=4:mem=8G
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/multichunk_select_too_big.sh" "ncpus=44 exceeds"

cat > "$T/dyn/bare_select_too_big.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_bareselect
#PBS -l walltime=1:00:00,mem=8G,select=100
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/bare_select_too_big.sh" "ncpus=100 exceeds"

cat > "$T/dyn/array_one.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_arr1
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -J 1-1
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/array_one.sh" "array jobs"

cat > "$T/dyn/array_octal.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_arroct
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -J 08-10
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/array_octal.sh" "array jobs"

cat > "$T/dyn/missing_nounset.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_nounset
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
echo "$SOME_VAR"
EOF
expect_check_path reject "$T/dyn/missing_nounset.sh" "missing 'set -u'"

cat > "$T/dyn/rm_v_rf.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_rmv
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
set -euo pipefail
rm -v -rf "$WORKDIR"
EOF
expect_check_path reject "$T/dyn/rm_v_rf.sh" "denied pattern"

cat > "$T/dyn/rm_cont.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_rmcont
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
set -euo pipefail
rm \
  -rf "$WORKDIR"
EOF
expect_check_path reject "$T/dyn/rm_cont.sh" "denied pattern"

cat > "$T/dyn/find_exec_rm.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_findexec
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
set -euo pipefail
find /tmp/x -type f -exec rm {} +
EOF
expect_check_path reject "$T/dyn/find_exec_rm.sh" "denied pattern"

cat > "$T/dyn/rsync_del_short.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_rsyncdel
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
set -euo pipefail
rsync -a --del src/ dst/
EOF
expect_check_path reject "$T/dyn/rsync_del_short.sh" "denied pattern"

printf '#!/bin/bash\r\n#PBS -N agent_crlf\r\n#PBS -l walltime=1:00:00,ncpus=1,mem=4G\r\nset -euo pipefail\r\necho hi\r\n' > "$T/dyn/crlf.sh"
expect_check_path reject "$T/dyn/crlf.sh" "CRLF"

cat > "$T/dyn/bad_syntax.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_syn
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
set -euo pipefail
if true; then
  echo broken
EOF
expect_check_path reject "$T/dyn/bad_syntax.sh" "syntax error"

cat > "$T/dyn/walltime_half_over.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_wt485
#PBS -l walltime=48:30:00,ncpus=1,mem=4G
set -euo pipefail
echo hi
EOF
expect_check_path reject "$T/dyn/walltime_half_over.sh" "walltime 48.5h exceeds"

cat > "$T/dyn/helper_ok.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
samtools index "$1"
EOF
expect_check_path ok "$T/dyn/helper_ok.sh" "content-only checks passed" --content-only

cat > "$T/dyn/helper_bad.sh" <<'EOF'
#!/bin/bash
rm -rf /scratch/data
EOF
expect_check_path reject "$T/dyn/helper_bad.sh" "denied pattern" --content-only

# round 2: long-form nounset is accepted
cat > "$T/dyn/nounset_long.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_nounset_long
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
set -o errexit -o nounset -o pipefail
echo hi
EOF
expect_check_path ok "$T/dyn/nounset_long.sh" "name=agent_nounset_long"

# round 2: a disallowed option is reported once, not again as a stray value token
cat > "$T/dyn/mail_opt.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_mail
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -m abe
set -u
EOF
out="$("$CHECKER" --config "$CONF" "$T/dyn/mail_opt.sh" 2>&1)"
grep -q "#PBS -m is not allowed" <<< "$out" && ! grep -q "unexpected token 'abe'" <<< "$out" \
    && ok "disallowed #PBS -m reported once" || bad "disallowed option value handling" "$out"

cat > "$T/dyn/shell_opt.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_shell
#PBS -l walltime=1:00:00,ncpus=1,mem=4G
#PBS -S /usr/bin/python3
set -u
EOF
out="$("$CHECKER" --config "$CONF" "$T/dyn/shell_opt.sh" 2>&1)"
grep -q "custom job shell (-S) is not allowed" <<< "$out" && ! grep -q "unexpected token" <<< "$out" \
    && ok "disallowed #PBS -S reported once" || bad "-S value handling" "$out"

# ---------------------------------------------------------------------------
echo "agent_gate.sh"
cp "$TESTS"/fixtures/*.sh "$HOME/agent_jobs/projects/p1/jobs/"
cp "$TESTS/fixtures/good.sh" "$HOME/agent_jobs/projects/p2/jobs/"

gate() { SSH_ORIGINAL_COMMAND="$1" SSH_CLIENT="127.0.0.1 5555 22" "$GATE" 2>&1; }
expect_gate() {   # expect_gate allow|deny "COMMAND" [pattern]
    local want="$1" cmd="$2" pat="${3:-}" out rc
    out="$(gate "$cmd")"; rc=$?
    if [[ "$want" == allow && $rc -eq 0 ]] || [[ "$want" == deny && $rc -ne 0 ]]; then
        if [[ -z "$pat" ]] || grep -q -- "$pat" <<< "$out"; then ok "$want: ${cmd:-<empty>}"; return; fi
    fi
    bad "expected $want: ${cmd:-<empty>}${pat:+ matching '$pat'} (rc=$rc)" "$out"
}

expect_gate deny  ""                                   "interactive shells"
expect_gate deny  "   "                                "interactive shells"
expect_gate allow "help"                               "allowed commands"
expect_gate deny  "bash"                               "not an allowed command"
expect_gate deny  "rm -rf /"                           "not an allowed command"
expect_gate deny  "ls; id"                             "shell syntax"
expect_gate deny  'qstat $(id)'                        "shell syntax"
expect_gate deny  "qstat | grep x"                     "shell syntax"
expect_gate deny  "ls jobs/*.sh"                       "shell syntax"
expect_gate deny  $'help\nid'                          "multi-line"

# Unset SSH_CLIENT must not crash under set -u
out="$(env -u SSH_CLIENT SSH_ORIGINAL_COMMAND="help" "$GATE" 2>&1)"; rc=$?
[[ $rc -eq 0 ]] && grep -q "allowed commands" <<< "$out" \
    && ok "unset SSH_CLIENT handled cleanly" || bad "unset SSH_CLIENT (rc=$rc)" "$out"

# rsync goes to rrsync, rooted at the staging dir, with server-side flag checks
expect_gate allow "rsync --server -vlogDtpre.iLsfxCIvu . jobs/"
grep -q "rrsync -no-del -munge $HOME/agent_jobs" "$MOCK_STATE/calls.log" \
    && ok "rrsync rooted at staging dir with -no-del -munge" || bad "rrsync call" "$(cat "$MOCK_STATE/calls.log")"
expect_gate deny  "rsync -av /etc ."                   "only rsync transfers"
expect_gate deny  "rsync --server --delete -vlogDtpre.iLsfxCIvu . jobs/" "delete/remove"
expect_gate deny  "rsync --server --del -vlogDtpre.iLsfxCIvu . jobs/"    "delete/remove"
expect_gate deny  "rsync --server --sender -vLogDtpre.iLsfxCIvu . jobs/" "symlink-following"
expect_gate deny  "rsync --server -vKogDtpre.iLsfxCIvu . jobs/"          "symlink-following"
# round 2: without rrsync -munge, symlink-preserving uploads are refused (downloads still fine)
cp "$CONF" "$CONF.bak"; echo 'RRSYNC_OPTS=()' >> "$CONF"
expect_gate deny  "rsync --server -vlogDtpre.iLsfxCIvu . jobs/"          "need rrsync -munge"
expect_gate allow "rsync --server -vrtre.iLsfxCIvu . jobs/"
expect_gate allow "rsync --server --sender -vlogDtpre.iLsfxCIvu . logs/"
mv "$CONF.bak" "$CONF"

# check / qsub
expect_gate allow "check projects/p1/jobs/good.sh"                 "OK: name=agent_good"
expect_gate deny  "check projects/p1/jobs/rm_rf.sh"                "denied pattern"
expect_gate deny  "qsub projects/p1/jobs/rm_rf.sh"                 "failed policy checks"
expect_gate deny  "qsub /etc/hosts"                    "under .*/jobs"
expect_gate deny  "qsub ../.bashrc"                    "under .*/jobs"
ln -s "$HOME/secret/data.txt" "$HOME/agent_jobs/projects/p1/jobs/sneaky.sh"
expect_gate deny  "qsub projects/p1/jobs/sneaky.sh"                "under .*/jobs"
expect_gate deny  "qsub -l ncpus=64 projects/p1/jobs/good.sh"      "usage: qsub"
expect_gate deny  "qsub -I"                            "usage: qsub"
expect_gate deny  "qsub -W block=true projects/p1/jobs/good.sh"    "only '-W depend"
expect_gate allow "qsub projects/p1/jobs/good.sh"                  "^1001.mockpbs$"
grep -q "qsub $HOME/.agent_gate/submitted/pending\..*\.sh" "$MOCK_STATE/calls.log" \
    && ok "qsub submitted immutable snapshot (no TOCTOU)" || bad "qsub snapshot args" "$(cat "$MOCK_STATE/calls.log")"
expect_gate allow "qsub -W depend=afterok:1001.mockpbs projects/p1/jobs/select_ok.sh" "^1002.mockpbs$"
grep -q "qsub -W depend=afterok:1001.mockpbs" "$MOCK_STATE/calls.log" && ok "dependency passed through" || bad "dependency" "$(cat "$MOCK_STATE/calls.log")"
[[ -f "$HOME/.agent_gate/submitted/1001.mockpbs.sh" ]] && ok "submitted script snapshot kept" || bad "snapshot missing" "$(ls -la "$HOME/.agent_gate/submitted")"
expect_gate allow "jobs"                               "1002.mockpbs"
expect_gate allow "qsub projects/p1/jobs/good.sh"                  "^1003.mockpbs$"
expect_gate deny  "qsub projects/p1/jobs/good.sh"                  "3 agent jobs already"
echo "999.mockpbs" >> "$MOCK_STATE/live"                # a job of yours not submitted via the gate

# qdel: only ledger jobs
expect_gate deny  "qdel 999.mockpbs"                   "not submitted through the gate"
expect_gate deny  "qdel notanid"                       "not a job ID"
expect_gate allow "qdel 1003.mockpbs"
expect_gate allow "qsub projects/p1/jobs/good.sh"                  "^1004.mockpbs$"
touch "$MOCK_STATE/qsub_fail"; sed -i '/^100[0-9]/d' "$MOCK_STATE/live"
expect_gate deny  "qsub projects/p1/jobs/good.sh"                  "qsub failed"
rm "$MOCK_STATE/qsub_fail"
# round 2: the qsub lock must not leak into qsub; unparseable output keeps the script
! grep -q "lock leaked" "$MOCK_STATE/calls.log" && ok "qsub lock fd not inherited by qsub" \
    || bad "qsub inherited the lock fd" "$(cat "$MOCK_STATE/calls.log")"
touch "$MOCK_STATE/qsub_garbage"
expect_gate deny  "qsub projects/p1/jobs/good.sh"                  "could not parse a job ID"
rm "$MOCK_STATE/qsub_garbage"
ls "$HOME/.agent_gate/submitted/"unparsed_*.sh >/dev/null 2>&1 && ok "script kept when qsub output is unparseable" \
    || bad "unparsed submission snapshot missing" "$(ls -la "$HOME/.agent_gate/submitted")"

# projects: layout, per-project and overall limits, default log folder
: > "$MOCK_STATE/live"
[[ -d "$HOME/agent_jobs/projects/p2/logs" ]] && ok "gate creates projects/<p>/logs for listed projects" \
    || bad "project logs dir missing" "$(ls -R "$HOME/agent_jobs/projects")"
mkdir -p "$HOME/agent_jobs/jobs" "$HOME/agent_jobs/projects/rogue/jobs" "$HOME/agent_jobs/projects/p1/other"
cp "$TESTS/fixtures/good.sh" "$HOME/agent_jobs/jobs/"
cp "$TESTS/fixtures/good.sh" "$HOME/agent_jobs/projects/rogue/jobs/"
cp "$TESTS/fixtures/good.sh" "$HOME/agent_jobs/projects/p1/other/"
expect_gate deny  "qsub jobs/good.sh"                  "under projects/<project>/jobs/"
expect_gate deny  "qsub projects/rogue/jobs/good.sh"   "not listed in PROJECTS"
expect_gate deny  "qsub projects/p1/other/good.sh"     "under projects/<project>/jobs/"
expect_gate deny  "check projects/rogue/jobs/good.sh"  "not listed in PROJECTS"
expect_gate allow "qsub projects/p1/jobs/good.sh"      "^1005.mockpbs$"
grep -q "^cwd $HOME/agent_jobs/projects/p1/logs$" "$MOCK_STATE/calls.log" \
    && ok "qsub runs from projects/<p>/logs (default output folder)" || bad "qsub cwd" "$(grep '^cwd' "$MOCK_STATE/calls.log")"
expect_gate allow "qsub projects/p1/jobs/good.sh"      "^1006.mockpbs$"
expect_gate allow "qsub projects/p1/jobs/good.sh"      "^1007.mockpbs$"
expect_gate deny  "qsub projects/p1/jobs/good.sh"      "already queued/running for project p1 (limit 3)"
expect_gate allow "qsub projects/p2/jobs/good.sh"      "^1008.mockpbs$"
expect_gate allow "jobs p2"                            "1008.mockpbs	p2	projects/p2/jobs/good.sh"
out="$(gate "jobs p2")"; ! grep -q "1005.mockpbs" <<< "$out" && ok "jobs PROJECT lists only that project" || bad "jobs filter" "$out"
expect_gate allow "jobs"                               "1005.mockpbs	p1"
expect_gate deny  "jobs ../x"                          "shell syntax\|not a project name"
cp "$CONF" "$CONF.bak"; echo 'MAX_ACTIVE_JOBS=4' >> "$CONF"
expect_gate deny  "qsub projects/p2/jobs/good.sh"      "across all projects (overall limit 4)"
expect_gate allow "help"                               "<= 4 in total"
mv "$CONF.bak" "$CONF"
cp "$CONF" "$CONF.bak"; echo 'PROJECTS=(ok "bad name")' >> "$CONF"
expect_gate deny  "help"                               "project name 'bad name'"
mv "$CONF.bak" "$CONF"
cp "$CONF" "$CONF.bak"; echo 'PROJECTS=()' >> "$CONF"
expect_gate allow "help"                               "(none configured)"
expect_gate deny  "qsub projects/p1/jobs/good.sh"      "not listed in PROJECTS"
mv "$CONF.bak" "$CONF"
cp "$CONF" "$CONF.bak"; echo 'MAX_ACTIVE_JOBS_PER_PROJECT=08' >> "$CONF"
expect_gate allow "help"                               "<= 8 active jobs per project"
mv "$CONF.bak" "$CONF"
: > "$MOCK_STATE/live"

# qstat
expect_gate allow "qstat -f 1001.mockpbs"              "mock qstat output for: -f 1001.mockpbs"
expect_gate allow "qstat -u tester"
expect_gate deny  "qstat -f"                           "requires a job ID or -u USER"
expect_gate deny  "qstat -x"                           "requires a job ID or -u USER"
expect_gate deny  "qstat @other_server"                "unsupported qstat argument"

# read commands
expect_gate allow "ls -l projects/p1/logs"
expect_gate allow "ls $HOME/workdir"                   "result.txt"
expect_gate deny  "ls $HOME/secret"                    "outside the read roots"
expect_gate deny  "ls /"                               "outside the read roots"
expect_gate deny  "ls -R ."                            "not allowed"
expect_gate allow "tail -n 5 $HOME/workdir/result.txt" "result line"
expect_gate allow "tail -n 08 $HOME/workdir/result.txt" "result line"
expect_gate allow "head -n5 $HOME/workdir/result.txt"  "result line"
expect_gate deny  "tail -n 999999 $HOME/workdir/result.txt" "-n must be"
expect_gate deny  "tail -f $HOME/workdir/result.txt"   "only -n N"
long_bytes="$(gate "head -n 1 $HOME/workdir/longline.txt" | wc -c)"
(( long_bytes <= 1048576 )) && ok "head caps output bytes ($long_bytes <= 1048576)" || bad "head byte cap exceeded ($long_bytes)"
expect_gate deny  "cat $HOME/secret/data.txt"          "outside the read roots"
expect_gate deny  "cat projects/p1/jobs/sneaky.sh"                 "outside the read roots"
expect_gate deny  "cat ../.agent_gate/ledger.tsv"      "outside the read roots"
expect_gate deny  "cat $HOME/workdir/big.bin"          "use head or tail"
expect_gate allow "cat projects/p1/jobs/good.sh"                   "samtools"
expect_gate deny  "cat /etc/passwd"                    "outside the read roots"

# audit log
grep -q $'\tDENY\t' "$HOME/.agent_gate/gate.log" && grep -q $'\tALLOW\t' "$HOME/.agent_gate/gate.log" \
    && ok "audit log records ALLOW and DENY" || bad "audit log" "$(cat "$HOME/.agent_gate/gate.log")"

# misconfiguration: state dir inside stage dir
cp "$CONF" "$CONF.bak"; echo 'STATE_DIR="$STAGE_DIR/state"' >> "$CONF"
expect_gate deny  "help"                               "STATE_DIR must not be inside"
mv "$CONF.bak" "$CONF"

# misconfiguration: STAGE_DIR too broad (agent could overwrite everything under it)
for bad_stage in '$HPC_HOME' '$(dirname "$HPC_HOME")' '/' '/scratch' '/scratch/$USER' '/scratch/$USER/'; do
    cp "$CONF" "$CONF.bak"; echo "STAGE_DIR=\"$bad_stage\"" >> "$CONF"
    expect_gate deny "help" "STAGE_DIR must be a dedicated subdirectory"
    mv "$CONF.bak" "$CONF"
done
cp "$CONF" "$CONF.bak"; echo 'STAGE_DIR="$HPC_HOME/.local/share/hportalc"' >> "$CONF"
expect_gate deny "help" "hportalc helper binaries must not be inside"
mv "$CONF.bak" "$CONF"

# ---------------------------------------------------------------------------
echo "workdir_rm"
WRM="$REPO/hpc/bin/workdir_rm"
P1="$HOME/agent_jobs/projects/p1"
W="$P1/workdir"
[[ -d "$W" && -d "$HOME/agent_jobs/projects/p2/workdir" ]] && ok "gate creates projects/<p>/workdir" \
    || bad "workdir missing" "$(ls -R "$HOME/agent_jobs/projects")"
reset_tree() {
    rm -rf "$W" "$P1/data"; mkdir -p "$W/run1/sub" "$P1/data/reads"
    echo x > "$W/run1/sub/f.txt"; echo keep > "$P1/data/reads/r.fq"; echo k > "$W/keep.txt"
    ln -s "$P1/data" "$W/link_to_data"
}
wrm() {   # wrm JOBID ARGS... (run as if inside that job)
    local id="$1"; shift
    (cd "$W" && PBS_JOBID="$id" HPORTALC_LEDGER_WAIT=0 "$WRM" "$@") 2>&1
}
expect_wrm() {   # expect_wrm ok|refuse LABEL JOBID ARGS... ; pattern via $WPAT
    local want="$1" label="$2" out rc; shift 2
    out="$(wrm "$@")"; rc=$?
    if [[ "$want" == ok && $rc -eq 0 ]] || [[ "$want" == refuse && $rc -ne 0 ]]; then
        if [[ -z "${WPAT:-}" ]] || grep -q -- "$WPAT" <<< "$out"; then ok "workdir_rm $want: $label"; WPAT=""; return; fi
    fi
    bad "workdir_rm expected $want: $label (rc=$rc)" "$out"; WPAT=""
}
data_intact() { [[ -f "$P1/data/reads/r.fq" && -d "$P1/jobs" && -f "$P1/jobs/good.sh" ]]; }

reset_tree
expect_wrm ok     "file inside workdir"            1005.mockpbs "$W/run1/sub/f.txt"
[[ ! -e "$W/run1/sub/f.txt" ]] && ok "file removed" || bad "file still there"
expect_wrm ok     "folder inside workdir, recursive" 1005.mockpbs "$W/run1"
[[ ! -e "$W/run1" && -f "$W/keep.txt" ]] && ok "folder removed, siblings kept" || bad "folder removal" "$(ls -la "$W")"
reset_tree
expect_wrm ok     "relative path from inside workdir" 1005.mockpbs run1
[[ ! -e "$W/run1" ]] && ok "relative path removed" || bad "relative path"
expect_wrm ok     "missing path is skipped"        1005.mockpbs "$W/nope"
expect_wrm ok     "missing parent inside workdir is skipped" 1005.mockpbs "$W/no_such_step/tmp"
grep -q $'\tOK\t1005.mockpbs\tp1\t'"$W/run1"'$' "$HOME/.agent_gate/workdir_rm.log" && ok "deletions logged with OK" \
    || bad "workdir_rm.log" "$(cat "$HOME/.agent_gate/workdir_rm.log" 2>&1)"

reset_tree
WPAT="not inside";      expect_wrm refuse "the workdir itself"          1005.mockpbs "$W"
WPAT="not inside";      expect_wrm refuse "the workdir with trailing /" 1005.mockpbs "$W/"
WPAT="ends in";         expect_wrm refuse "workdir/."                   1005.mockpbs "$W/."
WPAT="not inside";      expect_wrm refuse "climbing out with .."        1005.mockpbs "$W/../data"
WPAT="not inside";      expect_wrm refuse "through a symlinked folder"  1005.mockpbs "$W/link_to_data/reads"
WPAT="not inside";      expect_wrm refuse "missing parent outside workdir" 1005.mockpbs "$P1/data/no_such/file"
WPAT="not inside";      expect_wrm refuse "missing parent through symlink" 1005.mockpbs "$W/link_to_data/no_such/file"
WPAT="not inside";      expect_wrm refuse "empty-var prefix (/no_such/tmp)" 1005.mockpbs "/no_such_step/tmp"
WPAT="empty path";      expect_wrm refuse "empty argument"              1005.mockpbs ""
WPAT="not inside";      expect_wrm refuse "absolute path elsewhere"     1005.mockpbs "$HOME/secret"
WPAT="no options";      expect_wrm refuse "rm-style flags"              1005.mockpbs -rf "$W/run1"
data_intact && [[ -d "$W/run1" && -d "$HOME/secret" ]] && ok "nothing outside the workdir was touched" \
    || bad "data damaged by refused calls" "$(ls -laR "$P1" "$HOME/secret")"

expect_wrm ok     "symlink with trailing / removes only the link" 1005.mockpbs "$W/link_to_data/"
[[ ! -L "$W/link_to_data" ]] && data_intact && ok "link gone, its target intact" || bad "symlink handling" "$(ls -laR "$P1")"

# dangling symlinks and symlink loops inside workdir
reset_tree
ln -s "/etc/no_such_dir" "$W/dangling_out"
ln -s "$W/loop" "$W/loop"
WPAT="not inside";      expect_wrm refuse "through dangling symlink outside workdir" 1005.mockpbs "$W/dangling_out/foo"
WPAT="cannot resolve";  expect_wrm refuse "through symlink loop"                     1005.mockpbs "$W/loop/foo"
expect_wrm ok     "dangling symlink itself removed" 1005.mockpbs "$W/dangling_out"
expect_wrm ok     "symlink loop itself removed"     1005.mockpbs "$W/loop"
[[ ! -L "$W/dangling_out" && ! -L "$W/loop" ]] && ok "dangling and loop symlinks removed" || bad "symlink cleanup" "$(ls -la "$W")"

reset_tree
WPAT="nothing was deleted"; expect_wrm refuse "one bad path stops the whole call" 1005.mockpbs "$W/run1" "$W/../data"
[[ -d "$W/run1" ]] && ok "good path kept when another is refused" || bad "partial deletion"
WPAT="nothing was deleted"; expect_wrm refuse "missing outside parent stops the whole call" 1005.mockpbs "$W/run1" "$W/link_to_data/no_such/file"
[[ -d "$W/run1" ]] && ok "good path kept when missing outside parent is refused" || bad "partial deletion on missing outside parent"
WPAT="nothing was deleted"; expect_wrm refuse "empty-var prefix stops the whole call" 1005.mockpbs "$W/run1" "/no_such_step/tmp"
[[ -d "$W/run1" ]] && ok "good path kept when empty-var prefix is refused" || bad "partial deletion on empty-var prefix"

# symlinked workdir itself must be refused
mkdir -p "$T/outside_target/sub"
echo keep > "$T/outside_target/sub/precious.txt"
rm -rf "$W"
ln -s "$T/outside_target" "$W"
WPAT="real directory"; expect_wrm refuse "symlinked workdir" 1005.mockpbs "$T/outside_target/sub"
[[ -f "$T/outside_target/sub/precious.txt" ]] && ok "symlinked workdir target untouched" || bad "symlinked workdir deleted target"
rm -f "$W"

# read-only protected dir inside workdir: fails rm and logs FAIL (not OK)
reset_tree
mkdir -p "$W/protected_dir"
echo keep > "$W/protected_dir/keep.txt"
chmod -R a-w "$W/protected_dir"
: > "$HOME/.agent_gate/workdir_rm.log"
expect_wrm refuse "protected subdir inside workdir fails rm" 1005.mockpbs "$W/protected_dir"
[[ -f "$W/protected_dir/keep.txt" ]] && ok "protected subdir intact" || bad "protected subdir deleted"
grep -q $'\tFAIL\t1005.mockpbs\tp1\t'"$W/protected_dir"'$' "$HOME/.agent_gate/workdir_rm.log" \
    && ! grep -q $'\tOK\t' "$HOME/.agent_gate/workdir_rm.log" \
    && ok "failed deletion logged as FAIL" || bad "failed deletion log" "$(cat "$HOME/.agent_gate/workdir_rm.log" 2>&1)"
chmod -R u+w "$W/protected_dir"

# PBS array subjob matches array entry in ledger, and leading-zero HPORTALC_LEDGER_WAIT works
reset_tree
printf '2026-01-01T00:00:00\t1099[].mockpbs\tsha\t%s\n' "$P1/jobs/good.sh" >> "$HOME/.agent_gate/ledger.tsv"
out="$(cd "$W" && PBS_JOBID='1099[3].mockpbs' HPORTALC_LEDGER_WAIT=00 "$WRM" "$W/run1" 2>&1)"; rc=$?
[[ $rc -eq 0 && ! -e "$W/run1" ]] && ok "workdir_rm ok: array subjob ID and leading-zero wait" \
    || bad "array subjob workdir_rm (rc=$rc)" "$out"

reset_tree
WPAT="not inside";      expect_wrm refuse "p2 job deleting p1 workdir"  1008.mockpbs "$W/run1"
WPAT="not in the gate's ledger"; expect_wrm refuse "job not in the ledger" 4242.mockpbs "$W/run1"
WPAT="not in the gate's ledger"; expect_wrm refuse "your non-gate job"     999.mockpbs "$W/run1"
WPAT="PBS_JOBID is not set"
out="$(cd "$W" && env -u PBS_JOBID "$WRM" "$W/run1" 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && grep -q "$WPAT" <<< "$out" && ok "workdir_rm refuse: outside a PBS job" || bad "no PBS_JOBID (rc=$rc)" "$out"; WPAT=""
printf '2026-01-01T00:00:00\t777.mockpbs\tsha\t%s\n' "$HOME/agent_jobs/jobs/good.sh" >> "$HOME/.agent_gate/ledger.tsv"
WPAT="no workdir";      expect_wrm refuse "job from the old top-level jobs/" 777.mockpbs "$W/run1"
[[ -d "$W/run1" ]] && ok "refused calls deleted nothing" || bad "refused call deleted run1"
expect_gate allow "jobs" "777.mockpbs	-	jobs/good.sh"
out="$(gate "jobs p1")"; ! grep -q "777.mockpbs" <<< "$out" && ok "jobs PROJECT excludes legacy top-level entries" || bad "legacy entry leaked into jobs p1" "$out"

# job scripts may call workdir_rm (but plain rm -r stays banned, with a hint)
cat > "$T/dyn/uses_wrm.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_p1_clean
#PBS -l walltime=1:00:00,ncpus=1,mem=1G
set -euo pipefail
WRM=$HOME/.local/share/hportalc/bin/workdir_rm
"$WRM" "$WORK/tmp" "$WORK/old_run"
EOF
expect_check_path ok "$T/dyn/uses_wrm.sh" "name=agent_p1_clean"
out="$("$CHECKER" --config "$CONF" "$TESTS/fixtures/rm_rf.sh" 2>&1)"
grep -q "HINT: .*workdir_rm\|workdir_rm PATH" <<< "$out" && ok "rm -r rejection suggests workdir_rm" || bad "missing workdir_rm hint" "$out"
out="$("$CHECKER" --config "$CONF" "$T/dyn/rsync_del_short.sh" 2>&1)"
grep -q "HINT: .*workdir_rm\|workdir_rm PATH" <<< "$out" && ok "rsync --del rejection suggests workdir_rm" || bad "missing workdir_rm hint on rsync --del" "$out"
cat > "$T/dyn/find_chmod.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_p1_findchmod
#PBS -l walltime=1:00:00,ncpus=1,mem=1G
set -euo pipefail
find "$WORK" -type f -exec chmod 644 {} +
EOF
out="$("$CHECKER" --config "$CONF" "$T/dyn/find_chmod.sh" 2>&1)"
grep -q "denied pattern" <<< "$out" && ! grep -q "workdir_rm" <<< "$out" \
    && ok "non-delete find+chmod rejection omits workdir_rm hint" || bad "misleading workdir_rm hint" "$out"

# ---------------------------------------------------------------------------
echo "install.sh and protect_data.sh"
cp "$CONF" "$CONF.bak"; echo 'PROJECTS=(ok "bad,name")' >> "$CONF"
out="$("$REPO/hpc/install.sh" --dry-run 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && grep -q "invalid project name 'bad,name'" <<< "$out" \
    && ok "install.sh refuses invalid project names in PROJECTS" || bad "install.sh invalid project check (rc=$rc)" "$out"
mv "$CONF.bak" "$CONF"

PROTECT="$REPO/hpc/protect_data.sh"
for bad_prot in "$HOME/agent_jobs/projects" "$P1" "$P1/jobs" "$P1/logs" "$W"; do
    out="$("$PROTECT" "$bad_prot" 2>&1)"; rc=$?
    [[ $rc -ne 0 ]] && grep -q "refusing to operate" <<< "$out" \
        && ok "protect_data.sh refuses $(basename "$bad_prot")" || bad "protect_data.sh should refuse $bad_prot (rc=$rc)" "$out"
done
for ok_prot in "$P1/data" "$W/run1"; do
    out="$("$PROTECT" "$ok_prot" 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q "would be made read-only" <<< "$out" \
        && ok "protect_data.sh allows $(basename "$ok_prot")" || bad "protect_data.sh should allow $ok_prot (rc=$rc)" "$out"
done

# ---------------------------------------------------------------------------
echo "sandbox (SANDBOX=1)"
SBX="$REPO/hpc/bin/sandbox_exec"
SB_ABI="$(python3 -I "$SBX" --abi 2>/dev/null || echo 0)"
cp "$CONF" "$CONF.nosandbox"
cat >> "$CONF" <<EOF
SANDBOX=1
ENABLE_RUN=1
RUN_LOGIN_SHELL=0
RUN_TIMEOUT_SECONDS=20
EOF
: > "$MOCK_STATE/live"

# checker: the sandbox replaces the delete denylist; chmod/ssh/qsub stay banned
cat > "$T/dyn/sbx_rmrf.sh" <<'EOF'
#!/bin/bash
#PBS -N agent_p1_rmrf
#PBS -l walltime=1:00:00,ncpus=1,mem=1G
set -euo pipefail
rm -rf "$WORK/old_run"; find "$WORK/tmp" -delete; rm -f x.tmp
EOF
expect_check_path ok     "$T/dyn/sbx_rmrf.sh"           "sandboxed"
expect_check_path reject "$TESTS/fixtures/chmod.sh"     "denied pattern"
expect_check_path reject "$TESTS/fixtures/ssh_in_job.sh" "denied pattern"
expect_check_path reject "$TESTS/fixtures/nested_qsub.sh" "denied pattern"
expect_check_path ok     "$T/dyn/helper_bad.sh"         "sandboxed: syntax only" --content-only
out="$("$CHECKER" --config "$CONF" "$TESTS/fixtures/chmod.sh" 2>&1)"
! grep -q "workdir_rm" <<< "$out" && ok "no workdir_rm hint when sandboxed" || bad "workdir_rm hint shown under sandbox" "$out"

# qsub: the gate submits a wrapper that runs a stored, read-only copy under sandbox_exec
cp "$T/dyn/sbx_rmrf.sh" "$P1/jobs/agent_p1_rmrf.sh"
out="$(gate "qsub projects/p1/jobs/agent_p1_rmrf.sh")"; rc=$?
jid="$(tail -n1 <<< "$out")"
WRAP="$HOME/.agent_gate/submitted/$jid.wrapper.sh"
SHA="$(sha256sum "$P1/jobs/agent_p1_rmrf.sh" | cut -d' ' -f1)"
[[ $rc -eq 0 && -f "$WRAP" ]] && grep -q "qsub $HOME/.agent_gate/submitted/pending\..*\.wrapper\.sh" "$MOCK_STATE/calls.log" \
    && ok "sandboxed qsub submits the wrapper ($jid)" || bad "sandboxed qsub (rc=$rc)" "$out"$'\n'"$(tail -3 "$MOCK_STATE/calls.log")"
grep -q '^#PBS -N agent_p1_rmrf$' "$WRAP" && grep -q '^#PBS -l walltime=1:00:00,ncpus=1,mem=1G$' "$WRAP" \
    && grep -q "sandbox_exec.*--write $HOME/agent_jobs/projects/p1/workdir .*-- $HOME/.agent_gate/scripts/$SHA.sh$" "$WRAP" \
    && ok "wrapper keeps the #PBS lines and execs the stored script in the sandbox" || bad "wrapper content" "$(cat "$WRAP")"
[[ "$(stat -c %a "$HOME/.agent_gate/scripts/$SHA.sh")" == 500 ]] && cmp -s "$HOME/.agent_gate/scripts/$SHA.sh" "$P1/jobs/agent_p1_rmrf.sh" \
    && ok "stored job script is an exact, read-only copy" || bad "stored script" "$(ls -l "$HOME/.agent_gate/scripts")"
grep -q -- "--connect-port 80 --connect-port 443" "$WRAP" && ok "wrapper allows only the configured TCP ports" || bad "net ports in wrapper" "$(cat "$WRAP")"
expect_gate allow "help" "Sandbox: on"
: > "$MOCK_STATE/live"

if (( SB_ABI >= 4 )); then
    # run the wrapper as PBS would, with a job that tries to escape its workdir
    mkdir -p "$T/precious/sub" "$T/jobtmp"; echo keep > "$T/precious/keep.txt"; echo keep > "$T/precious/sub/a.txt"
    reset_tree
    cat > "$P1/jobs/agent_p1_escape.sh" <<EOF
#!/bin/bash
#PBS -N agent_p1_escape
#PBS -l walltime=0:10:00,ncpus=1,mem=1G
set -u
W=$W
mkdir -p "\$W/scratch/deep" && echo in > "\$W/scratch/deep/f" && rm -rf "\$W/scratch" && echo "inside rm -rf: ok"
echo t > "\$TMPDIR/t" && echo "TMPDIR write: ok"
echo x > $T/precious/new.txt 2>/dev/null && echo "outside create: ALLOWED" || echo "outside create: refused"
: > $T/precious/keep.txt 2>/dev/null && echo "outside truncate: ALLOWED" || echo "outside truncate: refused"
rm -rf $T/precious 2>/dev/null; python3 -c 'import shutil; shutil.rmtree("$T/precious/sub")' 2>/dev/null
mv $T/precious/keep.txt "\$W/stolen" 2>/dev/null && echo "outside move: ALLOWED" || echo "outside move: refused"
rm -rf "\$W/../data" 2>/dev/null; echo y > "\$W/../jobs/x.sh" 2>/dev/null && echo "jobs write: ALLOWED" || echo "jobs write: refused"
echo z > $HOME/.agent_gate/ledger.tsv 2>/dev/null && echo "ledger write: ALLOWED" || echo "ledger write: refused"
EOF
    out="$(gate "qsub projects/p1/jobs/agent_p1_escape.sh")"; jid="$(tail -n1 <<< "$out")"
    jout="$(PBS_JOBID="$jid" TMPDIR="$T/jobtmp" bash "$HOME/.agent_gate/submitted/$jid.wrapper.sh" 2>&1)"
    for want in "inside rm -rf: ok" "TMPDIR write: ok" "outside create: refused" "outside truncate: refused" \
                "outside move: refused" "jobs write: refused" "ledger write: refused"; do
        grep -qF "$want" <<< "$jout" && ok "sandboxed job: $want" || bad "sandboxed job: expected '$want'" "$jout"
    done
    [[ "$(cat "$T/precious/keep.txt")" == keep && -f "$T/precious/sub/a.txt" && ! -e "$T/precious/new.txt" ]] && data_intact \
        && ok "sandboxed job left everything outside its workdir intact" || bad "sandboxed job damaged files" "$(ls -laR "$T/precious" "$P1")"
    : > "$MOCK_STATE/live"

    # run: shell syntax allowed, confined to the workdir, capped
    expect_gate allow "run p1 echo hello | tr a-z A-Z"                  "^HELLO$"
    expect_gate allow "run p1 pwd"                                       "^$W$"
    expect_gate allow "run p1 echo made > made.txt && cat made.txt"     "^made$"
    [[ -f "$W/made.txt" ]] && ok "run writes inside the workdir" || bad "run did not write in workdir"
    expect_gate deny  "run p1 echo x > $T/precious/run.txt"             "Permission denied"
    expect_gate deny  "run p1 rm -rf $T/precious"                        "Permission denied"
    [[ -f "$T/precious/keep.txt" && ! -e "$T/precious/run.txt" ]] && ok "run cannot touch files outside the workdir" || bad "run escaped" "$(ls -la "$T/precious")"
    expect_gate allow "run p1 cat $T/precious/keep.txt"                 "^keep$"
    expect_gate deny  "run rogue ls"                                     "not listed in PROJECTS"
    expect_gate deny  "run p1"                                           "usage: run"
    expect_gate deny  "run ../p1 ls"                                     "usage: run"
    expect_gate deny  $'run p1 echo a\nid'                               "multi-line"
    expect_gate deny  "run p1 exit 3"                                    ""
    cp "$CONF" "$CONF.bak"; printf 'RUN_TIMEOUT_SECONDS=2\nRUN_MAX_OUTPUT_BYTES=100\n' >> "$CONF"
    expect_gate deny  "run p1 sleep 30"                                  "stopped after 2s"
    n="$(gate "run p1 yes | head -c 5000" | wc -c)"
    (( n <= 100 )) && ok "run output capped ($n <= 100 bytes)" || bad "run output not capped ($n bytes)"
    mv "$CONF.bak" "$CONF"
    cp "$CONF" "$CONF.bak"; echo 'SANDBOX_MIN_ABI=99' >> "$CONF"
    expect_gate deny  "run p1 echo hi"                                   "refusing to run unprotected"
    mv "$CONF.bak" "$CONF"

    # network: only listed ports
    python3 - "$T/port" <<'EOF' &
import socket, sys
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(5); s.settimeout(15)
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
try:
    while True:
        c, _ = s.accept(); c.close()
except socket.timeout:
    pass
EOF
    lpid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$T/port" ]] && break; sleep 0.2; done
    port="$(cat "$T/port")"
    conn="import socket; socket.create_connection(('127.0.0.1', $port), timeout=3); print('connected')"
    out="$(python3 -I "$SBX" --write "$W" --connect-port "$port" -- python3 -c "$conn" 2>&1)"
    grep -q connected <<< "$out" && ok "sandbox allows a listed TCP port" || bad "listed port blocked" "$out"
    out="$(python3 -I "$SBX" --write "$W" --connect-port 443 -- python3 -c "$conn" 2>&1)"
    grep -q "Permission denied\|PermissionError" <<< "$out" && ok "sandbox refuses an unlisted TCP port (ssh, PBS server)" || bad "unlisted port allowed" "$out"
    out="$(python3 -I "$SBX" --write "$W" --no-net-limit -- python3 -c "$conn" 2>&1)"
    grep -q connected <<< "$out" && ok "--no-net-limit leaves TCP alone" || bad "--no-net-limit" "$out"
    kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null

    # reads can be limited too
    out="$(python3 -I "$SBX" --write "$W" --read /usr --read /lib --read /lib64 --read /bin --read /etc -- cat "$T/precious/keep.txt" 2>&1)"
    grep -q "Permission denied" <<< "$out" && ok "sandbox --read limits what can be read" || bad "--read not enforced" "$out"
    out="$(python3 -I "$SBX" --write "$W" -- bash -c 'kill -0 1' 2>&1)"
    if (( SB_ABI >= 6 )); then
        grep -q "not permitted" <<< "$out" && ok "sandbox cannot signal processes outside it (ABI $SB_ABI)" || bad "signal scoping" "$out"
    fi
else
    echo "  SKIP sandbox runtime tests: Landlock ABI here is $SB_ABI (need >= 4)"
fi
mv "$CONF.nosandbox" "$CONF"
expect_gate deny "run p1 echo hi" "run is disabled"

# ---------------------------------------------------------------------------
echo "hpc_guard.py"
mkdir -p "$T/proj/hpc_jobs" "$T/proj/scripts" "$T/proj/jobs"
cp "$TESTS/fixtures/good.sh" "$T/proj/hpc_jobs/agent_good.sh"
cp "$TESTS/fixtures/rm_rf.sh" "$T/proj/hpc_jobs/agent_rm.sh"
cp "$T/dyn/helper_ok.sh" "$T/proj/scripts/helper_ok.sh"
cp "$T/dyn/helper_bad.sh" "$T/proj/scripts/helper_bad.sh"
cp "$T/dyn/helper_ok.sh" "$T/proj/jobs/helper_ok.sh"
cat > "$T/guard.json" <<EOF
{"agent_alias": "hportalc", "allow_other_hosts": false, "gate_conf": "$CONF", "checker": "$CHECKER"}
EOF
export HPC_GUARD_CONFIG="$T/guard.json"

expect_hook() {   # expect_hook allow|block "COMMAND" [pattern]
    local want="$1" cmd="$2" pat="${3:-}" out rc
    out="$(cd "$T/proj" && python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$cmd" | python3 "$HOOK" 2>&1)"; rc=$?
    if [[ "$want" == allow && $rc -eq 0 ]] || [[ "$want" == block && $rc -eq 2 ]]; then
        if [[ -z "$pat" ]] || grep -q -- "$pat" <<< "$out"; then ok "$want: ${cmd//$'\n'/\\n}"; return; fi
    fi
    bad "expected $want: ${cmd//$'\n'/\\n}${pat:+ matching '$pat'} (rc=$rc)" "$out"
}

expect_hook allow "ls -la"
expect_hook allow "git status && echo done"
expect_hook allow 'git commit -m "update ssh docs $(date)"'
expect_hook allow "ssh hportalc qstat -f 1234.pbsserver"
expect_hook allow "ssh hportalc help"
expect_hook allow "rsync -av hpc_jobs/agent_good.sh hportalc:jobs/"
expect_hook allow "rsync -av hportalc:logs/ hpc_logs/"
expect_hook allow "rsync -av src/ dst/"
expect_hook allow "rsync -av --exclude foo:bar src/ dst/"
expect_hook allow "rsync -av scripts/helper_ok.sh hportalc:scripts/"
expect_hook block "rsync -av scripts/helper_bad.sh hportalc:scripts/" "fail the HPC policy"
expect_hook block "rsync -av hpc_jobs/agent_rm.sh hportalc:jobs/"     "fail the HPC policy"
expect_hook block "rsync -av hpc_jobs/agent_rm.sh hportalc:jobs/ --exclude '*.bak'" "fail the HPC policy"
expect_hook block "rsync -av hpc_jobs/*.sh hportalc:jobs/"            "agent_rm.sh"
expect_hook block "cd hpc_jobs && rsync -av agent_rm.sh hportalc:jobs/" "fail the HPC policy"
expect_hook block "rsync -av hpc_jobs/ hportalc:jobs/"                "agent_rm.sh"
expect_hook allow "rsync -av hpc_jobs/agent_good.sh hportalc:projects/p1/jobs/"
expect_hook block "rsync -av hpc_jobs/agent_rm.sh hportalc:projects/p1/jobs/"   "fail the HPC policy"
expect_hook block "rsync -av scripts/helper_ok.sh hportalc:projects/p1/jobs/"   "fail the HPC policy"
expect_hook block "rsync -av scripts/helper_ok.sh hportalc:projects/p1/workdir/../jobs/" "fail the HPC policy"
expect_hook block "rsync -av jobs hportalc:projects/p1/"                       "fail the HPC policy"
expect_hook allow "rsync -av scripts/helper_ok.sh hportalc:projects/p1/workdir/scripts/"
expect_hook allow "rsync -av scripts/helper_ok.sh hportalc:projects/p1/workdir/jobs/"
expect_hook allow "rsync -av scripts/helper_ok.sh hportalc:projects/jobs/workdir/scripts/"
expect_hook block "rsync -av scripts/helper_ok.sh hportalc:projects/jobs/jobs/" "fail the HPC policy"
expect_hook block "rsync -av --delete hpc_jobs/agent_good.sh hportalc:jobs/" "--delete"
expect_hook block "rsync -av --del hpc_jobs/agent_good.sh hportalc:jobs/" "--del"
expect_hook block "rsync -avL hportalc:jobs/ ./"                      "not allowed"
expect_hook block "rsync -M--delete hpc_jobs/agent_good.sh hportalc:jobs/" "not allowed"
expect_hook block "RSYNC_RSH='ssh hpc' rsync -av hpc_jobs/agent_good.sh hportalc:jobs/" "RSYNC_RSH"
expect_hook block "rsync -e 'ssh -i ~/.ssh/id_ed25519' x hportalc:jobs/" ""
expect_hook block "rsync -av x hpc:jobs/"                              "only allowed to/from hportalc"
expect_hook block "ssh hpc ls"                                         "only allowed via"
expect_hook block "ssh root@hportalc help"                            "override the username"
expect_hook block "ssh user@login.hpc.edu qsub x.sh"                   "only allowed via"
expect_hook block "ssh -o ControlPath=/tmp/x hportalc help"           "options are not allowed"
expect_hook block "ssh -i key hportalc help"                          "options are not allowed"
expect_hook block "ssh hportalc"                                      "interactive sessions"
expect_hook block "scp x.sh hportalc:jobs/"                           "use 'rsync"
expect_hook block "autossh hpc"                                        "not allowed"
expect_hook block "cat ~/.ssh/id_ed25519"                              "SSH keys"
expect_hook block "ls -la ~/.ssh"                                      "SSH keys"
expect_hook block "ssh-add -l"                                         "SSH keys"
expect_hook block 'bash -c "ssh hpc ls"'                               "directly"
expect_hook block 'echo $(ssh hpc ls)'                                 "plain commands"
expect_hook block "echo hi; ssh hpc rm -rf /data"                      "only allowed via"
expect_hook block $'echo hi\nssh hpc rm -rf /data'                     "only allowed via"
expect_hook block $'cd hpc_jobs\nrsync -av agent_rm.sh hportalc:jobs/' "fail the HPC policy"
expect_hook block "VAR=1 ssh hpc ls"                                   "only allowed via"
expect_hook block "timeout 10 ssh hpc ls"                              "only allowed via"
expect_hook block "nice -n 5 ssh hpc ls"                               "only allowed via"
expect_hook block "sudo -u root ssh hpc ls"                            "only allowed via"

# a wrong checker path must block uploads (fail closed), not crash and let them through
cat > "$T/guard_badchecker.json" <<EOF
{"gate_conf": "$CONF", "checker": "/nonexistent/check_job_script.sh"}
EOF
HPC_GUARD_CONFIG="$T/guard_badchecker.json" expect_hook block "rsync -av hpc_jobs/agent_good.sh hportalc:jobs/" "checker"

# run: the remote command may hold shell syntax, but no local $(...) or backticks
expect_hook allow "ssh hportalc run p1 'zcat x.paf.gz | head -n 5'"
expect_hook allow "ssh hportalc run p1 agentssembler status agentssembler_workdir"
expect_hook block "ssh hportalc run p1 \"echo \$(id)\""                 "plain commands"

# with SANDBOX=1 in the local config copy, helper scripts upload without content checks
sed 's/^SANDBOX=0$/SANDBOX=1/' "$CONF" > "$T/sandbox.conf"
cat > "$T/guard_sandbox.json" <<EOF
{"agent_alias": "hportalc", "allow_other_hosts": false, "gate_conf": "$T/sandbox.conf", "checker": "$CHECKER"}
EOF
HPC_GUARD_CONFIG="$T/guard_sandbox.json" expect_hook allow "rsync -av scripts/helper_bad.sh hportalc:projects/p1/workdir/tools/"
HPC_GUARD_CONFIG="$T/guard_sandbox.json" expect_hook block "rsync -av hpc_jobs/agent_rm.sh hportalc:projects/p1/jobs/" "fail the HPC policy"

# ---------------------------------------------------------------------------
echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
