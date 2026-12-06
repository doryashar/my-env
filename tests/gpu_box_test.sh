#!/bin/bash
# bench_power_ab.sh: the crash-safety 450W cap must be restored even when the
# script is killed mid-run (SIGTERM/SIGINT) — otherwise the RTX 5090 sits at
# the 575W crash-risk limit indefinitely (the exact Xid-79 mode the cap exists
# to prevent). Uses fake nvidia-smi/llama-bench on PATH; never touches a GPU.
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAKEBIN="$TMP/bin"; mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/nvidia-smi" << 'EOF'
#!/bin/bash
case "$1" in
  -pm) ;;
  -pl) echo "$2" >> "${NSMI_LOG:?}" ;;
  --query-gpu=*) echo "450W" ;;
esac
EOF
cat > "$FAKEBIN/llama-bench" << EOF
#!/bin/bash
echo started >> "$TMP/bench-ran.log"   # proves the env-overridable BENCH ran
sleep 5        # long enough for the test to SIGTERM mid-run
echo "fake bench line"
EOF
chmod +x "$FAKEBIN/nvidia-smi" "$FAKEBIN/llama-bench"

FAILS=0
check() {
    if [[ "$2" == 1 ]]; then echo "$1: PASS"; else echo "$1: FAIL ($3)"; FAILS=$((FAILS + 1)); fi
}

export NSMI_LOG="$TMP/nsmi.log"
BENCH="$FAKEBIN/llama-bench" MODEL="$TMP/model.gguf" OUT="$TMP/bench.txt" \
    PATH="$FAKEBIN:$PATH" bash "$SCRIPT_DIR/../scripts/gpu-box/bench_power_ab.sh" \
    > /dev/null 2>&1 &
PID=$!
# wait until the script has flipped to 575W (inside the second bench)
for i in $(seq 1 100); do
    grep -q 575 "$NSMI_LOG" 2>/dev/null && break
    sleep 0.2
done
kill -TERM "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true

LAST=$(tail -n 1 "$NSMI_LOG" 2>/dev/null || echo "none")
check "F0 fake bench actually ran (env overrides honored by script)" \
    "$([[ -s "$TMP/bench-ran.log" ]] && echo 1)" "bench-ran.log missing/empty"
check "F1 env-overridable BENCH/MODEL/OUT honored (run got to 575W)" \
    "$(grep -q 575 "$NSMI_LOG" && echo 1)" "log: $(cat "$NSMI_LOG" 2>/dev/null | tr '\n' ' ')"
check "F2 last flip after SIGTERM is 450 (trap restore)" \
    "$([[ "$LAST" == "450" ]] && echo 1)" "last=$LAST, log=$(cat "$NSMI_LOG" 2>/dev/null | tr '\n' ' ')"

echo ""
if [[ $FAILS -gt 0 ]]; then
    echo "$FAILS failure(s)"
    exit 1
fi
echo "All checks passed"
