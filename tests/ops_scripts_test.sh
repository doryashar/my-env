#!/bin/bash
# Tests for the operations scripts that came with the stealth/captcha PR and
# for the fixes made in its review.
#
#   tests/assi_gate_test.py   the escalation gate (behaviour, temp files)
#   tests/ops_tools_test.py   mirror installer, Yad2 save order, sentinel lock
#   this file                 the Hermes maintenance window and the Deskflow
#                             installer, run with fake commands
#
# Temporary directories and fake commands only: no network, no sudo, no GPU.
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$SCRIPT_DIR/.."
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAILS=0

# check NAME CONDITION [DETAIL]: CONDITION is 1 when the expectation holds
check() {
    if [[ "$2" == 1 ]]; then
        echo "$1: PASS"
    else
        echo "$1: FAIL ${3:+($3)}"
        FAILS=$((FAILS + 1))
    fi
}

# cond SHELL-TEST: 1 when the test succeeds
cond() {
    if eval "$1" > /dev/null 2>&1; then echo 1; else echo 0; fi
}

python3 "$SCRIPT_DIR/assi_gate_test.py"
python3 "$SCRIPT_DIR/ops_tools_test.py"

# --- Hermes maintenance window -------------------------------------------------
# Sessions are deleted only when the safety export before them succeeded.
echo "--- hermes maintenance window"
MH="$TMP/maint"
mkdir -p "$MH/hermes" "$MH/bin" "$MH/export"
cat > "$MH/bin/python3" <<'EOF'
#!/bin/bash
echo "python3 $*" >> "${CALLS:?}"
case "$2 $3" in   # the script calls "python3 hermes <command> ..."
    "sessions export")
        [[ "${EXPORT_FAIL:-0}" == 1 ]] && exit 1
        [[ "${EXPORT_NOFILE:-0}" == 1 ]] && exit 0
        : > "${@: -1}" ;;
    "sessions prune")
        [[ "${PRUNE_FAIL:-0}" == 1 ]] && exit 1 ;;
esac
exit 0
EOF
cat > "$MH/bin/pgrep" <<'EOF'
#!/bin/bash
[[ "${GW_UP:-1}" == 1 ]]
EOF
printf '#!/bin/bash\n' > "$MH/bin/sleep"
chmod +x "$MH/bin/"*

CALLS="$MH/calls"

run_maint() {  # extra environment assignments as arguments
    : > "$CALLS"
    rm -rf "$MH/export"
    mkdir -p "$MH/export"   # every run starts without an export file
    RC=0
    env MAINT_LOG="$MH/maint.log" MAINT_HERMES_DIR="$MH/hermes" \
        MAINT_EXPORT_DIR="$MH/export" MAINT_STATE_DB="$MH/state.db" \
        CALLS="$CALLS" PATH="$MH/bin:$PATH" "$@" \
        bash "$REPO/scripts/hermes-db-maintenance.sh" > /dev/null 2>&1 || RC=$?
}

run_maint EXPORT_FAIL=1
check "M1 a failed safety export: sessions are not pruned" \
      "$(cond "grep -q 'sessions export' '$CALLS' && ! grep -q 'sessions prune' '$CALLS'")" "$(tr '\n' ';' < "$CALLS")"
check "M1 the job exits 1" "$([[ $RC -eq 1 ]] && echo 1)" "rc=$RC"
check "M1 the gateway is started again" "$(cond "grep -q 'gateway start' '$CALLS'")"

run_maint
check "M2 a good export is followed by the prune" \
      "$(cond "grep -q 'sessions export' '$CALLS' && grep -q 'sessions prune' '$CALLS' && grep -qx 'python3 hermes sessions optimize' '$CALLS'")" "$(tr '\n' ';' < "$CALLS")"
check "M2 the job exits 0" "$([[ $RC -eq 0 ]] && echo 1)" "rc=$RC"

run_maint EXPORT_NOFILE=1
check "M3 an export that writes no file: sessions are not pruned" \
      "$(cond "grep -q 'sessions export' '$CALLS' && ! grep -q 'sessions prune' '$CALLS'")" "$(tr '\n' ';' < "$CALLS")"
check "M3 the job exits 1" "$([[ $RC -eq 1 ]] && echo 1)" "rc=$RC"

run_maint PRUNE_FAIL=1
check "M5 a failed prune is reported (exit 1)" "$([[ $RC -eq 1 ]] && echo 1)" "rc=$RC"

run_maint GW_UP=0
check "M4 a gateway that does not come back: exit 1, two start attempts" \
      "$(cond "[[ $RC -eq 1 ]] && [[ \$(grep -c 'gateway start' '$CALLS') -eq 2 ]]")" "rc=$RC, $(tr '\n' ';' < "$CALLS")"

# --- Deskflow installer --------------------------------------------------------
# Installed only when the package matches the digest the release publishes.
echo "--- deskflow installer"
DK="$TMP/desk"
mkdir -p "$DK/bin" "$DK/fix" "$DK/home"
cat > "$DK/bin/curl" <<'EOF'
#!/bin/bash
# fake curl: -fsSL [-o OUT] URL serves $FIX/<file name>; no file means 404
out=""; url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -fsSL) shift ;;
        *) url="$1"; shift ;;
    esac
done
case "$url" in
    */releases/tags/*) src="$FIX/release.json" ;;
    *) src="$FIX/$(basename "$url")" ;;
esac
[[ -f "$src" ]] || exit 22
if [[ -n "$out" ]]; then cp "$src" "$out"; else cat "$src"; fi
EOF
printf '#!/bin/bash\necho "sudo $*" >> "${SUDO_LOG:?}"\n' > "$DK/bin/sudo"
printf '#!/bin/bash\necho "${FAKE_ARCH:-amd64}"\n' > "$DK/bin/dpkg"
chmod +x "$DK/bin/"*
for c in noble trixie plucky resolute nodigest; do
    printf 'VERSION_CODENAME=%s\n' "$c" > "$DK/fix/os-$c"
done

# release "9.9.9": a good package per arch, a flatpak bundle, a package with
# no published digest and one whose file does not match its digest
GOOD="deskflow-9.9.9-debian-trixie-x86_64.deb deskflow-9.9.9-debian-trixie-aarch64.deb deskflow-9.9.9-linux-x86_64.flatpak"
for f in $GOOD deskflow-9.9.9-nodigest-x86_64.deb; do
    echo "fixture $f" > "$DK/fix/$f"
done
echo "tampered content" > "$DK/fix/deskflow-9.9.9-ubuntu-resolute-x86_64.deb"
{
    printf '{"assets":[{"name":"sums.txt","digest":null}'
    for f in $GOOD; do
        printf ',\n{"name":"%s","digest":"sha256:%s"}' "$f" "$(sha256sum < "$DK/fix/$f" | cut -d' ' -f1)"
    done
    printf ',\n{"name":"deskflow-9.9.9-nodigest-x86_64.deb","digest":null}'
    printf ',\n{"name":"deskflow-9.9.9-ubuntu-resolute-x86_64.deb","digest":"sha256:%s"}\n]}' \
        "$(printf 'the real content' | sha256sum | cut -d' ' -f1)"
} > "$DK/fix/release.json"

run_desk() {  # CODENAME [extra environment assignments]...
    local codename="$1"
    shift
    : > "$DK/sudo.log"
    RC=0
    env HOME="$DK/home" FIX="$DK/fix" SUDO_LOG="$DK/sudo.log" DESKFLOW_VER=9.9.9 \
        DESKFLOW_API_URL="https://api.test/repos/deskflow/deskflow/releases/tags/v9.9.9" \
        OS_RELEASE="$DK/fix/os-$codename" PATH="$DK/bin:$PATH" "$@" \
        bash "$REPO/scripts/deskflow/install_deskflow.sh" > "$DK/out.log" 2>&1 || RC=$?
}
SUDO_LOG="$DK/sudo.log"

run_desk trixie
check "D1 a codename with a native package: that package is installed" \
      "$(cond "grep -qE 'apt-get install -y /.*/deskflow-9.9.9-debian-trixie-x86_64.deb$' '$SUDO_LOG' && ! grep -q 'flatpak install' '$SUDO_LOG' && [[ \$RC -eq 0 ]]")" \
      "rc=$RC, $(tr '\n' ';' < "$SUDO_LOG" | cut -c1-160)"
INSTALLED=$(grep -oE 'apt-get install -y /[^ ]+' "$SUDO_LOG" | head -1 | sed 's/apt-get install -y //')
check "D1 the private download directory is removed afterwards" \
      "$([[ -n "$INSTALLED" && ! -d "$(dirname "$INSTALLED")" ]] && echo 1)" "dir: $(dirname "$INSTALLED")"

run_desk noble
check "D2 a codename without a native package: the flatpak bundle" \
      "$(cond "grep -qE 'flatpak install -y /.*/deskflow-9.9.9-linux-x86_64.flatpak$' '$SUDO_LOG' && [[ \$RC -eq 0 ]]")" \
      "rc=$RC, $(tr '\n' ';' < "$SUDO_LOG" | cut -c1-160)"

run_desk trixie FAKE_ARCH=arm64
check "D5 arm64 is asked for as aarch64 (the release's name)" \
      "$(cond "grep -qE 'apt-get install -y /.*/deskflow-9.9.9-debian-trixie-aarch64.deb$' '$SUDO_LOG' && [[ \$RC -eq 0 ]]")" \
      "rc=$RC, $(tr '\n' ';' < "$SUDO_LOG" | cut -c1-160)"

run_desk resolute
check "D3 a file that does not match its digest is not installed" \
      "$(cond "[[ \$RC -ne 0 ]] && ! grep -qE 'install -y /' '$SUDO_LOG' && grep -q 'does not match the digest' '$DK/out.log'")" \
      "rc=$RC, $(tr '\n' ';' < "$SUDO_LOG")"
check "D3 the installer says so" "$(cond "grep -q 'does not match the digest' '$DK/out.log'")"

run_desk nodigest
check "D4 a package with no published digest is not installed" \
      "$(cond "[[ \$RC -ne 0 ]] && ! grep -qE 'install -y /' '$SUDO_LOG' && grep -q 'no sha256 digest' '$DK/out.log'")" \
      "rc=$RC, $(tr '\n' ';' < "$SUDO_LOG")"

echo ""
if [[ $FAILS -gt 0 ]]; then
    echo "$FAILS failure(s) in this file"
    exit 1
fi
echo "bash checks passed"
