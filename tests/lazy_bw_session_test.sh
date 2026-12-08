#!/bin/bash
# bw_session lazy resolver (functions/common_funcs): the shell startup must
# never invoke bw; vault access resolves on demand — .zprofile cache first,
# real unlock only when no cache exists.
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FAILS=0
check() {
  if [[ "$2" == 1 ]]; then echo "$1: PASS"; else
    echo "$1: FAIL ($3)"; FAILS=$((FAILS + 1)); fi
}

SBX=$(mktemp -d)
trap 'rm -rf "$SBX"' EXIT
export HOME="$SBX"
mkdir -p "$SBX/private"

# mock bw: counts every invocation, fakes the subcommands
cat > "$SBX/bw" << 'EOF'
#!/bin/bash
echo "bw $*" >> "${BW_CALLS_LOG:?}"
case "$1" in
  status) echo '{"status":"locked"}' ;;
  unlock) echo "FAKESESSION-from-unlock" ;;
  login)  echo "logged-in" ;;
  get)    echo '{"login":{"password":"S3cretValue"}}' ;;
esac
EOF
chmod +x "$SBX/bw"
export PATH="$SBX:$PATH"
export BW_CALLS_LOG="$SBX/bw_calls.log"
: > "$BW_CALLS_LOG"

# shellcheck source=/dev/null
source "$ENV_DIR/functions/common_funcs"

# sandbox controls its inputs: drop any session inherited from the
# invoking shell so tier order is actually exercised
unset BW_SESSION

# T2 fast path: .zprofile cache, zero bw calls
echo 'export BW_SESSION=FAKESESSION-cached' > "$SBX/.zprofile"
chmod 600 "$SBX/.zprofile"
bw_session
check "T2 cache path exports session" \
  "$([[ "${BW_SESSION:-}" == "FAKESESSION-cached" ]] && echo 1)" \
  "BW_SESSION=${BW_SESSION:-unset}"
check "T2 no bw spawned" \
  "$([[ ! -s "$BW_CALLS_LOG" ]] && echo 1)" "$(cat "$BW_CALLS_LOG")"

# T3 slow path: no cache, no env -> unlock with password from secrets file,
# session cached back to .zprofile
unset BW_SESSION
rm -f "$SBX/.zprofile"
cat > "$SBX/private/secrets" << 'EOF'
export BW_PASSWORD=fakepw123
export BW_CLIENTID=fakeclient
export BW_CLIENTSECRET=fakesecret
EOF
chmod 600 "$SBX/private/secrets"
rm -f "$BW_CALLS_LOG"; : > "$BW_CALLS_LOG"
umask 002
bw_session
check "T3 unlock resolves session" \
  "$([[ "${BW_SESSION:-}" == "FAKESESSION-from-unlock" ]] && echo 1)" \
  "BW_SESSION=${BW_SESSION:-unset}"
check "T3 unlock used --pwfile (password not in argv)" \
  "$(grep -q -- '--pwfile' "$BW_CALLS_LOG" && echo 1)" "$(cat "$BW_CALLS_LOG")"
check "T3 password never exported" \
  "$([[ -z "${BW_PASSWORD:-}" ]] && echo 1)" "BW_PASSWORD leaked"
check "T3 session cached to .zprofile" \
  "$(grep -q 'FAKESESSION-from-unlock' "$SBX/.zprofile" && echo 1)" \
  "$(cat "$SBX/.zprofile")"
check "T3 caller umask restored after persist" \
  "$([[ $(umask) == "0002" ]] && echo 1)" "umask=$(umask)"

# T3b no secrets file and non-tty: fails cleanly, no crash
unset BW_SESSION
rm -f "$SBX/.zprofile"
mv "$SBX/private/secrets" "$SBX/private/secrets.bak"
if bw_session 2>/dev/null; then t3b=0; else t3b=1; fi
check "T3b missing credentials -> clean failure" "$t3b" "rc=$t3b"
mv "$SBX/private/secrets.bak" "$SBX/private/secrets"

# T4 consumer: bw_get_secret resolves a session on demand
unset BW_SESSION
rm -f "$SBX/.zprofile"
rm -f "$BW_CALLS_LOG"; : > "$BW_CALLS_LOG"
val=$(bw_get_secret SOME_ITEM)
check "T4 bw_get_secret returns secret" \
  "$([[ "$val" == "S3cretValue" ]] && echo 1)" "got=$val"
check "T4 consumer triggered a session resolve" \
  "$(grep -q 'unlock' "$BW_CALLS_LOG" && echo 1)" "$(cat "$BW_CALLS_LOG")"

# T1 the full startup chain must not invoke bw at all
ENV_HOME="$SBX"; rm -f "$BW_CALLS_LOG"; : > "$BW_CALLS_LOG"
mkdir -p "$ENV_HOME/env/tmp/private" "$ENV_HOME/env/var/private" \
  "$ENV_HOME/env/functions" "$ENV_HOME/env/config" "$ENV_HOME/env/scripts/sync"
cp "$ENV_DIR/dotfiles/.env.zsh" "$ENV_HOME/.env.zsh" 2>/dev/null || true
[[ -s "$ENV_HOME/.env.zsh" ]] || check "T1 sandbox assembled" 0 ".env.zsh missing"
cp "$ENV_DIR/functions/"* "$ENV_HOME/env/functions/" 2>/dev/null || true
cp "$ENV_DIR/scripts/sync/sync_env.sh" "$ENV_HOME/env/scripts/sync/" 2>/dev/null || true
echo 'CHECK_INTERVAL_DAYS=99999' > "$ENV_HOME/env/config/repo.conf"
# the live decrypted secrets still carry source-time bw lines until task 3;
# T1 is the regression lock for that edit (skip gracefully if unreadable)
if [[ -r "$(dirname "$ENV_DIR")/private/secrets" ]]; then
  cp "$(dirname "$ENV_DIR")/private/secrets" "$SBX/private/secrets"
else
  echo "T1: live secrets unreadable - sandbox copy kept (check vacuous)" >&2
fi
# .env.zsh's secrets fallback path (the real box reaches the same file via
# the ~/private symlink)
cp "$SBX/private/secrets" "$ENV_HOME/env/var/private/secrets"
zsh -c "export HOME='$ENV_HOME'; source $ENV_HOME/.env.zsh" >/dev/null 2>&1
check "T1 rc chain spawns zero bw calls" \
  "$([[ ! -s "$BW_CALLS_LOG" ]] && echo 1)" "$(cat "$BW_CALLS_LOG")"

echo ""
if [[ $FAILS -gt 0 ]]; then echo "$FAILS failure(s)"; exit 1; fi
echo "All checks passed"
