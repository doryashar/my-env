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
# stateful fake: reports the last limit it accepted.
# NSMI_IGNORE names a value this "card" refuses (the limit then stays as it was).
case "$1" in
  -pm) ;;
  -pl) echo "$2" >> "${NSMI_LOG:?}"
       [ "$2" = "${NSMI_IGNORE:-}" ] || echo "$2" > "${NSMI_STATE:?}" ;;
  --query-gpu=*) cat "${NSMI_STATE:?}" 2>/dev/null || echo 450 ;;
esac
EOF
# "no inference server is running": the test must not depend on this machine
printf '#!/bin/bash\nexit 1\n' > "$FAKEBIN/pgrep"
chmod +x "$FAKEBIN/pgrep"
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
export NSMI_STATE="$TMP/nsmi.state"
echo 450 > "$NSMI_STATE"  # the card starts at the crash-safety cap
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

# F3: a limit the card does not accept must abort the run. Before, both legs
# silently ran at the same power and the result looked valid.
N0=$(wc -l < "$TMP/bench-ran.log")
echo 450 > "$TMP/state3"
RC3=0
BENCH="$FAKEBIN/llama-bench" MODEL="$TMP/model.gguf" OUT="$TMP/bench-ignore.txt" \
    NSMI_LOG="$TMP/nsmi3.log" NSMI_STATE="$TMP/state3" NSMI_IGNORE=575 \
    PATH="$FAKEBIN:$PATH" bash "$SCRIPT_DIR/../scripts/gpu-box/bench_power_ab.sh" \
    > /dev/null 2>&1 || RC3=$?
check "F3 unapplied limit aborts the run (exit 1)" "$([[ $RC3 -eq 1 ]] && echo 1)" "rc=$RC3"
check "F3 the abort names the limit that did not apply" \
    "$(grep -q "reads '450' after setting 575W" "$TMP/bench-ignore.txt" && echo 1)" \
    "out: $(tail -2 "$TMP/bench-ignore.txt" | tr '\n' ' ')"
check "F3 the second leg never ran at an unapplied limit" \
    "$([[ $(wc -l < "$TMP/bench-ran.log") -eq $((N0 + 1)) ]] && echo 1)" \
    "bench ran $(($(wc -l < "$TMP/bench-ran.log") - N0)) more time(s), expected 1"

# F4: setup_power_limit.sh writes its argument into a root unit: numbers only
SETUP="$SCRIPT_DIR/../scripts/gpu-box/setup_power_limit.sh"
for bad in '450; touch PWNED' abc 50 999; do
  RC4=0
  bash "$SETUP" "$bad" > /dev/null 2>&1 || RC4=$?
  check "F4 setup_power_limit refuses '$bad'" "$([[ $RC4 -eq 2 ]] && echo 1)" "rc=$RC4"
done

echo ""
if [[ $FAILS -gt 0 ]]; then
    echo "$FAILS failure(s)"
    exit 1
fi
echo "All checks passed"
