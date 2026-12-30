#!/bin/bash
# opencode.db prune window (2026-12-30, approved by Dor).
# Stops opencode -> deletes sessions older than 30d (events + cascade)
# -> checkpoint + VACUUM -> integrity check. Backup (online .backup)
# must already exist at ~/backups/opencode/opencode-20261230.db.
LOG="${OC_LOG:-/home/ubuntu/.hermes/cache/opencode-prune.log}"
DB="${OC_DB:-/home/ubuntu/.local/share/opencode/opencode.db}"
BACKUP="${OC_BACKUP:-/home/ubuntu/backups/opencode/opencode-20261230.db}"
DAYS="${OC_DAYS:-30}"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }
mkdir -p "$(dirname "$LOG")"
log "=== opencode prune window start (>${DAYS}d) ==="
df -h / >> "$LOG" 2>&1
ls -lh "$DB" >> "$LOG" 2>&1

[ -f "$BACKUP" ] || { log "ABORTED: no backup at $BACKUP"; exit 1; }
log "backup present: $(du -h "$BACKUP" | cut -f1)"

log "stopping opencode"
pkill -x opencode 2>/dev/null
for _ in $(seq 1 15); do pgrep -x opencode >/dev/null || break; sleep 2; done
if pgrep -x opencode >/dev/null; then
  log "opencode still alive after SIGTERM, SIGKILL"
  pkill -9 -x opencode 2>/dev/null
  sleep 5
fi
if pgrep -x opencode >/dev/null; then
  log "ABORTED: opencode still running"; exit 1
fi
log "opencode stopped"

CUTOFF=$(python3 -c "import time; print(int((time.time() - $DAYS*86400)*1000))")
log "cutoff (ms epoch) = $CUTOFF"
sqlite3 "$DB" <<SQL >> "$LOG" 2>&1
PRAGMA foreign_keys=ON;
BEGIN IMMEDIATE;
DELETE FROM event WHERE aggregate_id IN (SELECT id FROM session WHERE time_created < $CUTOFF);
DELETE FROM event_sequence WHERE aggregate_id IN (SELECT id FROM session WHERE time_created < $CUTOFF);
DELETE FROM session WHERE time_created < $CUTOFF;
COMMIT;
PRAGMA wal_checkpoint(TRUNCATE);
SQL
[ $? -eq 0 ] || { log "ABORTED: delete failed"; exit 1; }
log "delete done; VACUUM"
sqlite3 "$DB" "VACUUM;" >> "$LOG" 2>&1 || log "WARNING: VACUUM failed"
log "integrity check"
timeout 900 sqlite3 "$DB" "PRAGMA integrity_check;" >> "$LOG" 2>&1 || log "WARNING: integrity check failed/timed out"
ls -lh "$DB" >> "$LOG" 2>&1
df -h / >> "$LOG" 2>&1
log "=== opencode prune window end ==="
