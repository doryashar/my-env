#!/bin/bash
# Structural tests for assi-sandbox systemd units.
# The audit trim (assi-box-maintenance.service) rewrites usage_audit.jsonl
# IN PLACE: `mv` of a root-run tmp file replaces the inode with a root:root
# file and breaks the container-user (uid 10002) writer's appends after the
# first trim. `cat tmp > F` truncates + rewrites in place, preserving the
# inode and its owner.
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT="$SCRIPT_DIR/../assi-sandbox/assi-box-maintenance.service"

FAILS=0
check() {
    local name="$1" cond="$2"
    if [[ $cond == 1 ]]; then
        echo "$name: PASS"
    else
        echo "$name: FAIL"
        FAILS=$((FAILS + 1))
    fi
}

TRIM=$(grep 'usage_audit' "$UNIT" || true)

check "G1 trim ExecStart exists" "$([[ -n "$TRIM" ]] && echo 1)"
check "G2 trim caps at 2000 lines" "$([[ "$TRIM" == *'tail -n 2000'* ]] && echo 1)"
check "G3 trim does NOT mv tmp over the live file" \
    "$([[ "$TRIM" != *'mv "$F.tmp" "$F"'* ]] && echo 1)"
check "G4 trim rewrites in place via cat (inode + owner preserved)" \
    "$([[ "$TRIM" == *'cat "$F.tmp" > "$F"'* ]] && echo 1)"

echo ""
if [[ $FAILS -gt 0 ]]; then
    echo "$FAILS failure(s)"
    exit 1
fi
echo "All checks passed"
