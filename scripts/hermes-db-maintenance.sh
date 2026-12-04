#!/bin/bash
# Hermes state.db maintenance window (2026-12-04, approved by Dor, run 04:00).
# Stops gateway -> exports safety JSONL -> optimize-storage -> prune >90d
# -> optimize (FTS merge + VACUUM) -> restarts gateway. Fully detached.
LOG=/home/ubuntu/.hermes/cache/db-maintenance.log
HERMES=/home/ubuntu/.hermes/hermes-agent
EXPORT_DIR=/home/ubuntu/.hermes/backups/session-export-20261204

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

log "=== maintenance window start ==="
df -h / >> "$LOG"

cd "$HERMES" || { log "FATAL: no hermes dir"; exit 1; }

log "stopping gateway"
python3 hermes gateway stop >> "$LOG" 2>&1
sleep 10

# Safety net: export sessions older than 90d to JSONL (kept locally; StorageBox keeps DB tars anyway)
mkdir -p "$EXPORT_DIR"
log "exporting sessions older than 90d"
python3 hermes sessions export --format jsonl --older-than 90d "$EXPORT_DIR/old-sessions.jsonl" >> "$LOG" 2>&1
log "export exit=$? size=$(du -sh "$EXPORT_DIR" 2>/dev/null | cut -f1)"

log "optimize-storage (FTS v23 compact layout)"
python3 hermes sessions optimize-storage >> "$LOG" 2>&1
log "optimize-storage exit=$?"

log "prune sessions older than 90d (ended-only)"
python3 hermes sessions prune --older-than-days 90 --yes >> "$LOG" 2>&1
log "prune exit=$?"

log "optimize (FTS merge + VACUUM)"
python3 hermes sessions optimize >> "$LOG" 2>&1
log "optimize exit=$?"

ls -lh /home/ubuntu/.hermes/state.db >> "$LOG"
df -h / >> "$LOG"

log "starting gateway"
python3 hermes gateway start >> "$LOG" 2>&1
sleep 15
if pgrep -f "gateway run" > /dev/null; then
    log "gateway RUNNING"
else
    log "gateway NOT detected - retrying start"
    python3 hermes gateway start >> "$LOG" 2>&1
    sleep 15
    pgrep -f "gateway run" > /dev/null && log "gateway RUNNING (retry)" || log "gateway STILL DOWN - MANUAL ACTION NEEDED"
fi
log "=== maintenance window end ==="
