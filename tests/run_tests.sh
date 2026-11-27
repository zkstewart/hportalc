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
trap 'rm -rf "$T"' EXIT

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
MAX_ACTIVE_JOBS=3
READ_ROOTS=("\$STAGE_DIR" "$HOME/workdir")
EOF
mkdir -p "$HOME/agent_jobs/jobs" "$HOME/workdir" "$HOME/secret"
echo "result line" > "$HOME/workdir/result.txt"
echo "top secret" > "$HOME/secret/data.txt"
head -c 2000000 /dev/zero > "$HOME/workdir/big.bin"

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  \033[31mFAIL\033[0m %s\n%s\n' "$1" "${2:-}" | sed 's/^/        /;1s/^        //'; }

# ---------------------------------------------------------------------------
echo "check_job_script.sh"
expect_check() {   # expect_check ok|reject FIXTURE [pattern]
    local want="$1" f="$TESTS/fixtures/$2" pat="${3:-}" out rc
    out="$("$CHECKER" --config "$CONF" "$f" 2>&1)"; rc=$?
    if [[ "$want" == ok && $rc -eq 0 ]] || [[ "$want" == reject && $rc -eq 1 ]]; then
        if [[ -z "$pat" ]] || grep -q -- "$pat" <<< "$out"; then ok "$2 -> $want"; return; fi
    fi
    bad "$2 -> expected $want${pat:+ matching '$pat'} (rc=$rc)" "$out"
}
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

# ---------------------------------------------------------------------------
echo "agent_gate.sh"
cp "$TESTS"/fixtures/*.sh "$HOME/agent_jobs/jobs/"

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
expect_gate allow "help"                               "allowed commands"
expect_gate deny  "bash"                               "not an allowed command"
expect_gate deny  "rm -rf /"                           "not an allowed command"
expect_gate deny  "ls; id"                             "shell syntax"
expect_gate deny  'qstat $(id)'                        "shell syntax"
expect_gate deny  "qstat | grep x"                     "shell syntax"
expect_gate deny  "ls jobs/*.sh"                       "shell syntax"
expect_gate deny  $'help\nid'                          "multi-line"

# rsync goes to rrsync, rooted at the staging dir
expect_gate allow "rsync --server -vlogDtpre.iLsfxCIvu . jobs/"
grep -q "rrsync -no-del $HOME/agent_jobs" "$MOCK_STATE/calls.log" && ok "rrsync rooted at staging dir with -no-del" || bad "rrsync call" "$(cat "$MOCK_STATE/calls.log")"
expect_gate deny  "rsync -av /etc ."                   "only rsync transfers"

# check / qsub
expect_gate allow "check jobs/good.sh"                 "OK: name=agent_good"
expect_gate deny  "check jobs/rm_rf.sh"                "denied pattern"
expect_gate deny  "qsub jobs/rm_rf.sh"                 "failed policy checks"
expect_gate deny  "qsub /etc/hosts"                    "under .*/jobs"
expect_gate deny  "qsub ../.bashrc"                    "under .*/jobs"
ln -s "$HOME/secret/data.txt" "$HOME/agent_jobs/jobs/sneaky.sh"
expect_gate deny  "qsub jobs/sneaky.sh"                "under .*/jobs"
expect_gate deny  "qsub -l ncpus=64 jobs/good.sh"      "usage: qsub"
expect_gate deny  "qsub -I"                            "usage: qsub"
expect_gate deny  "qsub -W block=true jobs/good.sh"    "only '-W depend"
expect_gate allow "qsub jobs/good.sh"                  "^1001.mockpbs$"
grep -q "qsub $HOME/agent_jobs/jobs/good.sh" "$MOCK_STATE/calls.log" && ok "qsub got absolute script path" || bad "qsub args" "$(cat "$MOCK_STATE/calls.log")"
expect_gate allow "qsub -W depend=afterok:1001.mockpbs jobs/select_ok.sh" "^1002.mockpbs$"
grep -q "qsub -W depend=afterok:1001.mockpbs" "$MOCK_STATE/calls.log" && ok "dependency passed through" || bad "dependency" "$(cat "$MOCK_STATE/calls.log")"
[[ -f "$HOME/.agent_gate/submitted/1001.mockpbs.sh" ]] && ok "submitted script snapshot kept" || bad "snapshot missing" "$(ls -la "$HOME/.agent_gate/submitted")"
expect_gate allow "jobs"                               "1002.mockpbs"
expect_gate allow "qsub jobs/good.sh"                  "^1003.mockpbs$"
expect_gate deny  "qsub jobs/good.sh"                  "3 agent jobs already"
echo "999.mockpbs" >> "$MOCK_STATE/live"                # a job of yours not submitted via the gate

# qdel: only ledger jobs
expect_gate deny  "qdel 999.mockpbs"                   "not submitted through the gate"
expect_gate deny  "qdel notanid"                       "not a job ID"
expect_gate allow "qdel 1003.mockpbs"
expect_gate allow "qsub jobs/good.sh"                  "^1004.mockpbs$"
touch "$MOCK_STATE/qsub_fail"; sed -i '/^100[0-9]/d' "$MOCK_STATE/live"
expect_gate deny  "qsub jobs/good.sh"                  "qsub failed"
rm "$MOCK_STATE/qsub_fail"

# qstat
expect_gate allow "qstat -f 1001.mockpbs"              "mock qstat output for: -f 1001.mockpbs"
expect_gate allow "qstat -u tester"

# read commands
expect_gate allow "ls -l logs"
expect_gate allow "ls $HOME/workdir"                   "result.txt"
expect_gate deny  "ls $HOME/secret"                    "outside the read roots"
expect_gate deny  "ls /"                               "outside the read roots"
expect_gate deny  "ls -R ."                            "not allowed"
expect_gate allow "tail -n 5 $HOME/workdir/result.txt" "result line"
expect_gate allow "head -n5 $HOME/workdir/result.txt"  "result line"
expect_gate deny  "tail -n 999999 $HOME/workdir/result.txt" "-n must be"
expect_gate deny  "tail -f $HOME/workdir/result.txt"   "only -n N"
expect_gate deny  "cat $HOME/secret/data.txt"          "outside the read roots"
expect_gate deny  "cat jobs/sneaky.sh"                 "outside the read roots"
expect_gate deny  "cat ../.agent_gate/ledger.tsv"      "outside the read roots"
expect_gate deny  "cat $HOME/workdir/big.bin"          "use head or tail"
expect_gate allow "cat jobs/good.sh"                   "samtools"
expect_gate deny  "cat /etc/passwd"                    "outside the read roots"

# audit log
grep -q $'\tDENY\t' "$HOME/.agent_gate/gate.log" && grep -q $'\tALLOW\t' "$HOME/.agent_gate/gate.log" \
    && ok "audit log records ALLOW and DENY" || bad "audit log" "$(cat "$HOME/.agent_gate/gate.log")"

# misconfiguration: state dir inside stage dir
cp "$CONF" "$CONF.bak"; echo 'STATE_DIR="$STAGE_DIR/state"' >> "$CONF"
expect_gate deny  "help"                               "STATE_DIR must not be inside"
mv "$CONF.bak" "$CONF"

# ---------------------------------------------------------------------------
echo "hpc_guard.py"
mkdir -p "$T/proj/hpc_jobs"
cp "$TESTS/fixtures/good.sh" "$T/proj/hpc_jobs/agent_good.sh"
cp "$TESTS/fixtures/rm_rf.sh" "$T/proj/hpc_jobs/agent_rm.sh"
cat > "$T/guard.json" <<EOF
{"agent_alias": "hpc-agent", "allow_other_hosts": false, "gate_conf": "$CONF", "checker": "$CHECKER"}
EOF
export HPC_GUARD_CONFIG="$T/guard.json"

expect_hook() {   # expect_hook allow|block "COMMAND" [pattern]
    local want="$1" cmd="$2" pat="${3:-}" out rc
    out="$(cd "$T/proj" && python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$cmd" | python3 "$HOOK" 2>&1)"; rc=$?
    if [[ "$want" == allow && $rc -eq 0 ]] || [[ "$want" == block && $rc -eq 2 ]]; then
        if [[ -z "$pat" ]] || grep -q -- "$pat" <<< "$out"; then ok "$want: $cmd"; return; fi
    fi
    bad "expected $want: $cmd${pat:+ matching '$pat'} (rc=$rc)" "$out"
}

expect_hook allow "ls -la"
expect_hook allow "git status && echo done"
expect_hook allow "ssh hpc-agent qstat -f 1234.pbsserver"
expect_hook allow "ssh hpc-agent help"
expect_hook allow "rsync -av hpc_jobs/agent_good.sh hpc-agent:jobs/"
expect_hook allow "rsync -av hpc-agent:logs/ hpc_logs/"
expect_hook allow "rsync -av src/ dst/"
expect_hook block "rsync -av hpc_jobs/agent_rm.sh hpc-agent:jobs/"     "fail the HPC policy"
expect_hook block "rsync -av hpc_jobs/ hpc-agent:jobs/"                "agent_rm.sh"
expect_hook block "rsync -av --delete hpc_jobs/agent_good.sh hpc-agent:jobs/" "--delete"
expect_hook block "rsync -e 'ssh -i ~/.ssh/id_ed25519' x hpc-agent:jobs/" ""
expect_hook block "rsync -av x hpc:jobs/"                              "only allowed to/from hpc-agent"
expect_hook block "ssh hpc ls"                                         "only allowed via"
expect_hook block "ssh user@login.hpc.edu qsub x.sh"                   "only allowed via"
expect_hook block "ssh -o ControlPath=/tmp/x hpc-agent help"           "options are not allowed"
expect_hook block "ssh -i key hpc-agent help"                          "options are not allowed"
expect_hook block "ssh hpc-agent"                                      "interactive sessions"
expect_hook block "scp x.sh hpc-agent:jobs/"                           "use 'rsync"
expect_hook block "cat ~/.ssh/id_ed25519"                              "SSH keys"
expect_hook block "ssh-add -l"                                         "SSH keys"
expect_hook block 'bash -c "ssh hpc ls"'                               "directly"
expect_hook block 'echo $(ssh hpc ls)'                                 "plain commands"
expect_hook block "echo hi; ssh hpc rm -rf /data"                      "only allowed via"
expect_hook block "VAR=1 ssh hpc ls"                                   "only allowed via"

# ---------------------------------------------------------------------------
echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
