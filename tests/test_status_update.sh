#!/usr/bin/env bash
# Behavioural tests for scripts/storagebox/status-update.sh
# (temp log, stub sender; nothing real is touched).
#
# Covers:
#   - empty log -> UNHEALTHY "no completed pass yet", marker created
#   - log without pass lines -> no crash; weekly shows exit=none at never
#   - healthy pass -> RECOVERED notice, marker removed; silent afterwards
#   - failed pass -> UNHEALTHY naming the pair; repeats are not loud
#   - stale pass start -> UNHEALTHY "no sync pass started for"
#   - in-progress pass without a completed one: healthy only while running
#   - weekly mode always sends, with the recent pass counts
#   - a running pass never hides a failed last pass
#   - (S12-S16) an announced failure is not re-alerted while a new pass
#     re-decides it: one pause notice per pass; stale or dead passes do
#     not pause; a lock-skipped run adds nothing
#   - (S17-S19, S21, S23) pairs in the maintenance list are left out of
#     the verdict while the list is fresh; other failures still alert
#   - (S20, S22) purge and quarantine-skip lines are inert; a non-zero
#     pass with no named pairs is still a failure
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${STATUS_SCRIPT:-$SCRIPT_DIR/../scripts/storagebox/status-update.sh}"

# shellcheck source=test_helper.sh
source "$SCRIPT_DIR/test_helper.sh"

echo "========================================"
echo "StorageBox Status Tests"
echo "========================================"
echo ""

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

: > "$T/bisync.log"
cat > "$T/send.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$(printf '%s' "\$*" | tr '\n' ' ')" >> "$T/sent.txt"
EOF
chmod +x "$T/send.sh"

export STATUS_LOG="$T/bisync.log"
export STATUS_MARKER="$T/unhealthy"
export STATUS_SEND="$T/send.sh"
export STATUS_RUNNING=0
export STATUS_SNAPSHOT_BYTES=209715200
export STATUS_NOTED="$T/recheck-noted"
export STATUS_MAINT="$T/maintenance"

stamp() { date -Is; }

reset_log() { : > "$T/bisync.log"; }

pass_ok() {
    {
        echo "$(stamp) pass start"
        echo "$(stamp) pair[alpha] start regular"
        echo "$(stamp) pair[alpha] exit=0"
        echo "$(stamp) pass exit=0 failed="
    } >> "$T/bisync.log"
}

pass_fail() {
    local name="$1" code="$2"
    {
        echo "$(stamp) pass start"
        echo "$(stamp) pair[$name] start regular"
        echo "$(stamp) pair[$name] exit=$code"
        echo "$(stamp) pass exit=1 failed=$name"
    } >> "$T/bisync.log"
}

sent() { cat "$T/sent.txt" 2>/dev/null; }

sent_count() {
    if [[ -f "$T/sent.txt" ]]; then
        wc -l < "$T/sent.txt"
    else
        echo 0
    fi
}

run_mode() {
    bash "$SCRIPT" "$1" > "$T/run.out" 2>&1
}

assert_starts_with() {
    local line="$1" prefix="$2" message="$3"
    if [[ "$line" == "$prefix"* ]]; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Line starts with: ${line:0:20}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
    TESTS_RUN=$((TESTS_RUN + 1))
}

# S1: empty log -> UNHEALTHY, marker created
run_mode auto2h
assert_exit_code 0 $? "S1: auto2h on an empty log must exit 0"
assert_equals "1" "$(sent_count)" "S1: one message sent"
assert_contains "$(sent)" "UNHEALTHY" "S1: message says UNHEALTHY"
assert_contains "$(sent)" "no completed pass yet" \
    "S1: message names the reason"
assert_file_exists "$T/unhealthy" "S1: unhealthy marker created"

# S1b: log with content but no pass lines -> no crash, still unhealthy
{
    echo "$(stamp) INFO  : rclone v1.69.2 starting bisync"
    echo "$(stamp) INFO  : pair[alpha] : 1234 files to transfer"
    echo "$(stamp) INFO  : pair[alpha] : 5 files copied"
    echo "$(stamp) pair[alpha] start --resync"
} >> "$T/bisync.log"
run_mode auto2h
assert_exit_code 0 $? "S1b: auto2h on a log without pass lines must exit 0"
assert_equals "2" "$(sent_count)" "S1b: exactly one line sent"
assert_contains "$(tail -1 "$T/sent.txt")" "UNHEALTHY" \
    "S1b: message says UNHEALTHY"
assert_contains "$(tail -1 "$T/sent.txt")" "no completed pass yet" \
    "S1b: message names the reason"
rm -f "$T/unhealthy"
run_mode weekly
assert_exit_code 0 $? "S1b: weekly on a log without pass lines must exit 0"
assert_equals "3" "$(sent_count)" "S1b: weekly sends one line"
assert_contains "$(tail -1 "$T/sent.txt")" "exit=none at never" \
    "S1b: weekly reports no completed pass"
assert_contains "$(tail -1 "$T/sent.txt")" "pass started: never" \
    "S1b: weekly reports no pass start"

# S2: healthy pass -> RECOVERED, marker removed
touch "$T/unhealthy"
pass_ok
run_mode auto2h
assert_exit_code 0 $? "S2: auto2h after a healthy pass must exit 0"
assert_equals "4" "$(sent_count)" "S2: exactly one new message"
assert_contains "$(tail -1 "$T/sent.txt")" "RECOVERED" \
    "S2: new message is the RECOVERED notice"
assert_file_not_exists "$T/unhealthy" "S2: unhealthy marker removed"

# S3: healthy again -> silent
run_mode auto2h
assert_exit_code 0 $? "S3: auto2h while healthy must exit 0"
assert_equals "4" "$(sent_count)" "S3: no new message while healthy"

# S4: failed pass -> UNHEALTHY naming the failed pair
pass_fail crops 7
run_mode auto2h
assert_exit_code 0 $? "S4: auto2h after a failed pass must exit 0"
assert_equals "5" "$(sent_count)" "S4: one new message"
assert_contains "$(tail -1 "$T/sent.txt")" "UNHEALTHY" \
    "S4: message says UNHEALTHY"
assert_contains "$(tail -1 "$T/sent.txt")" "crops" \
    "S4: message names the failed pair"
assert_contains "$(tail -1 "$T/sent.txt")" "failed 1" \
    "S4: message counts the failed pair"
assert_file_exists "$T/unhealthy" "S4: unhealthy marker created"

# S5: same failed state -> one new line, without --loud
run_mode auto2h
assert_exit_code 0 $? "S5: auto2h still unhealthy must exit 0"
assert_equals "6" "$(sent_count)" "S5: exactly one new line"
assert_starts_with "$(tail -1 "$T/sent.txt")" "❌" \
    "S5: repeat alert does not start with --loud"

# S5b: third failed run -> again one new line without --loud
run_mode auto2h
assert_exit_code 0 $? "S5b: third failed run must exit 0"
assert_equals "7" "$(sent_count)" "S5b: exactly one new line"
assert_starts_with "$(tail -1 "$T/sent.txt")" "❌" \
    "S5b: repeat alert does not start with --loud"

# S6: healthy pass -> RECOVERED
pass_ok
run_mode auto2h
assert_exit_code 0 $? "S6: auto2h after a healthy pass must exit 0"
assert_equals "8" "$(sent_count)" "S6: exactly one new message"
assert_contains "$(tail -1 "$T/sent.txt")" "RECOVERED" \
    "S6: new message is the RECOVERED notice"
assert_file_not_exists "$T/unhealthy" "S6: unhealthy marker removed"

# S7: stale pass (20h old) -> UNHEALTHY "no sync pass started for"
reset_log
stale=$(date -Is -d '20 hours ago')
{
    echo "$stale pass start"
    echo "$stale pair[alpha] start regular"
    echo "$stale pair[alpha] exit=0"
    echo "$stale pass exit=0 failed="
} >> "$T/bisync.log"
run_mode auto2h
assert_exit_code 0 $? "S7: auto2h on a stale log must exit 0"
assert_equals "9" "$(sent_count)" "S7: one new message"
assert_contains "$(tail -1 "$T/sent.txt")" "UNHEALTHY" \
    "S7: message says UNHEALTHY"
assert_contains "$(tail -1 "$T/sent.txt")" "no sync pass started for" \
    "S7: message names the stale start"
assert_file_exists "$T/unhealthy" "S7: unhealthy marker created"

# S8: in progress without any completed pass
rm -f "$T/unhealthy"
reset_log
echo "$(stamp) pass start" >> "$T/bisync.log"
STATUS_RUNNING=1 run_mode auto2h
assert_exit_code 0 $? "S8a: in progress and running must exit 0"
assert_equals "9" "$(sent_count)" \
    "S8a: no message while a pass is running"
STATUS_RUNNING=0 run_mode auto2h
assert_exit_code 0 $? "S8b: in progress and not running must exit 0"
assert_equals "10" "$(sent_count)" "S8b: one new message"
assert_contains "$(tail -1 "$T/sent.txt")" "no completed pass yet" \
    "S8b: message names the reason"
assert_file_exists "$T/unhealthy" "S8b: unhealthy marker created"

# S9: weekly mode always sends
reset_log
pass_ok
run_mode weekly
assert_exit_code 0 $? "S9a: weekly on a healthy log must exit 0"
assert_equals "11" "$(sent_count)" "S9a: weekly sends one message"
assert_contains "$(tail -1 "$T/sent.txt")" "weekly" \
    "S9a: message is the weekly status"
assert_contains "$(tail -1 "$T/sent.txt")" \
    "recent passes: 1 clean / 0 failed" \
    "S9a: message reports the pass counts"
pass_fail beta 3
run_mode weekly
assert_exit_code 0 $? "S9b: weekly on a failed log must exit 0"
assert_equals "12" "$(sent_count)" "S9b: weekly sends one more message"
assert_contains "$(tail -1 "$T/sent.txt")" "UNHEALTHY" \
    "S9b: message says UNHEALTHY"
assert_contains "$(tail -1 "$T/sent.txt")" \
    "recent passes: 1 clean / 1 failed" \
    "S9b: message reports the pass counts"

# S10: a running pass must not hide a failed last pass
rm -f "$T/unhealthy"
reset_log
pass_fail crops 7
echo "$(stamp) pass start" >> "$T/bisync.log"
STATUS_RUNNING=1 run_mode auto2h
assert_exit_code 0 $? "S10: auto2h with a failed last pass must exit 0"
assert_equals "13" "$(sent_count)" "S10: one new message"
assert_contains "$(tail -1 "$T/sent.txt")" "UNHEALTHY" \
    "S10: a running pass does not hide the failure"
assert_file_exists "$T/unhealthy" "S10: unhealthy marker created"

# S11: the message lists the failed pairs
assert_contains "$(tail -1 "$T/sent.txt")" "failed pairs: crops" \
    "S11: message lists the failed pairs"

# ---------------------------------------------------------------------------
# S12-S23: stale repeats and pair maintenance (2026-12-03)
# ---------------------------------------------------------------------------

start_pass() {  # a `pass start` line, now or at a `date -d` expression
    echo "$(date -Is -d "${1:-now}") pass start" >> "$T/bisync.log"
}

fresh_sandbox() {
    reset_log
    : > "$T/sent.txt"
    rm -f "$T/unhealthy" "$T/recheck-noted" "$T/maintenance"
}

# S12: failure already announced, a new pass is running
fresh_sandbox
pass_fail models 7
touch "$T/unhealthy"
start_pass
n=$(sent_count)
STATUS_RUNNING=1 run_mode auto2h
assert_exit_code 0 $? "S12a: recheck in progress must exit 0"
assert_equals "$((n + 1))" "$(sent_count)" "S12a: exactly one new message"
assert_starts_with "$(tail -1 "$T/sent.txt")" "⏳" \
    "S12a: the repeat alert is replaced by the pause notice"
assert_contains "$(tail -1 "$T/sent.txt")" "models" \
    "S12a: the pause notice still names the failed pair"
assert_file_exists "$T/unhealthy" "S12a: still unhealthy (marker kept)"
STATUS_RUNNING=1 run_mode auto2h
assert_equals "$((n + 1))" "$(sent_count)" \
    "S12b: a second run during the same pass sends nothing"
echo "$(stamp) pair[models] exit=7" >> "$T/bisync.log"
echo "$(stamp) pass exit=1 failed=models" >> "$T/bisync.log"
STATUS_RUNNING=0 run_mode auto2h
assert_equals "$((n + 2))" "$(sent_count)" \
    "S12c: a finished pass that still fails alerts again"
assert_starts_with "$(tail -1 "$T/sent.txt")" "❌" \
    "S12c: ... as a quiet repeat"
pass_ok
run_mode auto2h
assert_equals "$((n + 3))" "$(sent_count)" "S12d: RECOVERED after a clean pass"
assert_contains "$(tail -1 "$T/sent.txt")" "RECOVERED" \
    "S12d: the message is the RECOVERED notice"
assert_file_not_exists "$T/unhealthy" "S12d: unhealthy marker removed"
assert_file_not_exists "$T/recheck-noted" "S12d: pause marker removed"

# S13: the first sighting is loud even while a pass runs, then the notice
fresh_sandbox
pass_fail models 7
start_pass
n=$(sent_count)
STATUS_RUNNING=1 run_mode auto2h
assert_equals "$((n + 1))" "$(sent_count)" "S13a: first sighting sends one message"
assert_starts_with "$(tail -1 "$T/sent.txt")" "--loud ❌" \
    "S13a: first sighting is loud although a pass runs"
STATUS_RUNNING=1 run_mode auto2h
assert_equals "$((n + 2))" "$(sent_count)" "S13b: next run sends the notice"
assert_starts_with "$(tail -1 "$T/sent.txt")" "⏳" \
    "S13b: ... the pause notice"

# S14: a running pass older than STATUS_MAX_AGE_HOURS is stale, no pause
fresh_sandbox
pass_fail models 7
touch "$T/unhealthy"
start_pass "13 hours ago"
n=$(sent_count)
STATUS_RUNNING=1 run_mode auto2h
assert_equals "$((n + 1))" "$(sent_count)" \
    "S14: a 13h-old running pass does not pause the repeats"
assert_starts_with "$(tail -1 "$T/sent.txt")" "❌" \
    "S14: ... the repeat alert goes out"

# S15: pass start logged but nothing runs (aborted) -> no pause
fresh_sandbox
pass_fail models 7
touch "$T/unhealthy"
start_pass
STATUS_RUNNING=0 run_mode auto2h
assert_starts_with "$(tail -1 "$T/sent.txt")" "❌" \
    "S15: a pass that no longer runs does not pause the repeats"

# S16: a run skipped on the flock while another pass holds it
fresh_sandbox
pass_fail models 7
touch "$T/unhealthy"
start_pass
echo "$(stamp) another bisync already running, skipping" >> "$T/bisync.log"
n=$(sent_count)
STATUS_RUNNING=1 run_mode auto2h
assert_equals "$((n + 1))" "$(sent_count)" \
    "S16a: a lock-skipped run adds no alert of its own"
assert_starts_with "$(tail -1 "$T/sent.txt")" "⏳" \
    "S16a: the pass holding the lock pauses the repeats"
fresh_sandbox
pass_ok
start_pass
echo "$(stamp) another bisync already running, skipping" >> "$T/bisync.log"
STATUS_RUNNING=1 run_mode auto2h
assert_equals "0" "$(sent_count)" "S16b: a clean pass plus a lock skip is silent"

# S17: a pair under maintenance is not a failure
fresh_sandbox
printf '# pairs under maintenance: left out of the verdict\nmodels # resync pending\n' \
    > "$T/maintenance"
pass_fail models 7
touch "$T/unhealthy"
n=$(sent_count)
run_mode auto2h
assert_exit_code 0 $? "S17a: maintenance listed must exit 0"
assert_equals "$((n + 1))" "$(sent_count)" "S17a: one new message"
assert_contains "$(tail -1 "$T/sent.txt")" "RECOVERED" \
    "S17a: a pair under maintenance is not a failure"
assert_contains "$(tail -1 "$T/sent.txt")" "maintenance" \
    "S17a: the message names the maintenance"
assert_contains "$(tail -1 "$T/sent.txt")" "models" \
    "S17a: the message names the pair"
assert_file_not_exists "$T/unhealthy" "S17a: unhealthy marker removed"
run_mode auto2h
assert_equals "$((n + 1))" "$(sent_count)" "S17b: silent afterwards"
run_mode weekly
assert_equals "$((n + 2))" "$(sent_count)" "S17c: weekly sends one message"
assert_contains "$(tail -1 "$T/sent.txt")" "state: healthy" \
    "S17c: weekly says healthy"
assert_contains "$(tail -1 "$T/sent.txt")" "maintenance" \
    "S17c: weekly lists the maintenance"

# S18: an expired maintenance list no longer exempts anything
fresh_sandbox
printf 'models\n' > "$T/maintenance"
touch -d '3 days ago' "$T/maintenance"
pass_fail models 7
n=$(sent_count)
run_mode auto2h
assert_equals "$((n + 1))" "$(sent_count)" "S18a: expired list: one message"
assert_starts_with "$(tail -1 "$T/sent.txt")" "--loud ❌" \
    "S18a: ... loud: the pair counts again"
assert_contains "$(tail -1 "$T/sent.txt")" "EXPIRED" \
    "S18a: the message says the maintenance list expired"
assert_file_exists "$T/unhealthy" "S18a: unhealthy marker created"

# S19: one real failure next to one pair under maintenance
fresh_sandbox
printf 'models\n' > "$T/maintenance"
{
    echo "$(stamp) pass start"
    echo "$(stamp) pair[archive] start regular"
    echo "$(stamp) pair[archive] exit=1"
    echo "$(stamp) pair[models] start regular"
    echo "$(stamp) pair[models] exit=7"
    echo "$(stamp) pass exit=1 failed=archive,models"
} >> "$T/bisync.log"
n=$(sent_count)
run_mode auto2h
assert_equals "$((n + 1))" "$(sent_count)" "S19a: one message"
assert_starts_with "$(tail -1 "$T/sent.txt")" "--loud ❌" \
    "S19a: the other failed pair still alerts loudly"
assert_contains "$(tail -1 "$T/sent.txt")" "failed: archive •" \
    "S19a: the reason names the real failure only"
assert_contains "$(tail -1 "$T/sent.txt")" \
    "failed pairs: archive (maintenance: models)" \
    "S19a: only the real failure is listed as failed"
assert_contains "$(tail -1 "$T/sent.txt")" "maintenance: models" \
    "S19a: models is shown as maintenance"

# S20: purge and quarantine-skip lines are inert
fresh_sandbox
{
    echo "$(stamp) purge magpie-he/venv"
    echo "2026/12/03 16:21:16 INFO  : bin/activate: Deleted"
    echo "$(stamp) purge magpie-he/venv exit=0"
    echo "$(stamp) pass start"
    echo "$(stamp) pair[crops.corrupt-20261203] skipped (corrupt-ntfs quarantine)"
    echo "$(stamp) pair[models] start --resync"
    echo "$(stamp) pair[models] exit=0"
    echo "$(stamp) pass exit=0 failed="
    echo "$(stamp) another bisync already running, skipping"
} >> "$T/bisync.log"
run_mode auto2h
assert_exit_code 0 $? "S20a: purge and skip lines must exit 0"
assert_equals "0" "$(sent_count)" \
    "S20a: purge and quarantine-skip lines keep a clean pass silent"
run_mode weekly
assert_contains "$(tail -1 "$T/sent.txt")" "state: healthy" \
    "S20b: weekly agrees"
assert_contains "$(tail -1 "$T/sent.txt")" "pairs ok 1 / failed 0" \
    "S20b: the skipped pair is neither ok nor failed"

# S21: pair names with spaces survive the failed-list split
fresh_sandbox
pass_fail "lexar - ssd material to orginize" 1
n=$(sent_count)
run_mode auto2h
assert_contains "$(tail -1 "$T/sent.txt")" \
    "reason: last pass failed: lexar - ssd material to orginize" \
    "S21a: a pair name with spaces arrives intact"
printf 'lexar - ssd material to orginize # dedup in progress\n' \
    > "$T/maintenance"
run_mode auto2h
assert_contains "$(tail -1 "$T/sent.txt")" "RECOVERED" \
    "S21b: ... and is exempted by its exact name"

# S22: a non-zero pass that names no pair is still a failure
fresh_sandbox
echo "$(stamp) pass start" >> "$T/bisync.log"
echo "$(stamp) pass exit=1 failed=" >> "$T/bisync.log"
run_mode auto2h
assert_contains "$(tail -1 "$T/sent.txt")" "UNHEALTHY" \
    "S22: a non-zero pass with no named pairs is still a failure"

# S23: a maintenance entry does not cover a longer pair name
fresh_sandbox
printf 'archive\n' > "$T/maintenance"
pass_fail archive-2026-11 1
run_mode auto2h
assert_contains "$(tail -1 "$T/sent.txt")" "UNHEALTHY" \
    "S23: 'archive' in the list does not exempt archive-2026-11"

print_test_summary
