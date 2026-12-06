#!/bin/bash
# Hermes state.db maintenance window (2026-12-04, approved by Dor, run 04:00).
# Stops gateway -> exports safety JSONL -> optimize-storage -> prune >90d
# -> optimize (FTS merge + VACUUM) -> restarts gateway. Fully detached.
#
# Sessions are deleted only when the safety export before it succeeded and
# wrote its file. A failure up to that point leaves the database as it was.
# Exit 0 when the window completed and the gateway is back up, 1 otherwise
# (a cron job that exits 1 shows up as a failing job in the log sentinel).
# The paths can be set from the environment (tests/ops_scripts_test.sh).
LOG="${MAINT_LOG:-/home/ubuntu/.hermes/cache/db-maintenance.log}"
HERMES="${MAINT_HERMES_DIR:-/home/ubuntu/.hermes/hermes-agent}"
EXPORT_DIR="${MAINT_EXPORT_DIR:-/home/ubuntu/.hermes/backups/session-export-20261204}"
STATE_DB="${MAINT_STATE_DB:-/home/ubuntu/.hermes/state.db}"
EXPORT_FILE="$EXPORT_DIR/old-sessions.jsonl"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

start_gateway() {
    log "starting gateway"
    python3 hermes gateway start >> "$LOG" 2>&1
    sleep 15
    if pgrep -f "gateway run" > /dev/null; then
        log "gateway RUNNING"
        return 0
    fi
    log "gateway NOT detected - retrying start"
    python3 hermes gateway start >> "$LOG" 2>&1
    sleep 15
    if pgrep -f "gateway run" > /dev/null; then
        log "gateway RUNNING (retry)"
        return 0
    fi
    log "gateway STILL DOWN - MANUAL ACTION NEEDED"
    return 1
}

# Give up before the prune: nothing has been deleted; put the gateway back.
abort() {
    log "ABORTED: $* — the database was not pruned"
    start_gateway || exit 1
    log "=== maintenance window end (aborted) ==="
    exit 1
}

mkdir -p "$(dirname "$LOG")"
log "=== maintenance window start ==="
df -h / >> "$LOG"

cd "$HERMES" || { log "FATAL: no hermes dir"; exit 1; }

log "stopping gateway"
python3 hermes gateway stop >> "$LOG" 2>&1 || log "gateway stop returned $?"
sleep 10

# Safety net: export sessions older than 90d to JSONL (kept locally; StorageBox keeps DB tars anyway)
mkdir -p "$EXPORT_DIR" || abort "cannot create $EXPORT_DIR"
log "exporting sessions older than 90d"
python3 hermes sessions export --format jsonl --older-than 90d "$EXPORT_FILE" >> "$LOG" 2>&1 \
  || abort "session export failed"
[ -f "$EXPORT_FILE" ] || abort "session export wrote no file"
log "export exit=0 size=$(du -sh "$EXPORT_DIR" 2>/dev/null | cut -f1)"

log "optimize-storage (FTS v23 compact layout)"
python3 hermes sessions optimize-storage >> "$LOG" 2>&1 || abort "optimize-storage failed"
log "optimize-storage exit=0"

log "prune sessions older than 90d (ended-only)"
python3 hermes sessions prune --older-than-days 90 --yes >> "$LOG" 2>&1
rc=$?
log "prune exit=$rc"
if [ "$rc" -ne 0 ]; then
    start_gateway || true
    log "=== maintenance window end (prune failed) ==="
    exit 1
fi

log "optimize (FTS merge + VACUUM)"
python3 hermes sessions optimize >> "$LOG" 2>&1 \
  || log "WARNING: optimize failed (exit $?) — sessions were already pruned"

ls -lh "$STATE_DB" >> "$LOG" 2>&1
df -h / >> "$LOG"

start_gateway || { log "=== maintenance window end (gateway down) ==="; exit 1; }
log "=== maintenance window end ==="
