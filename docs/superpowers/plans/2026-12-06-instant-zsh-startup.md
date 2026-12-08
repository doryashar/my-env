# Instant zsh startup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Zero `bw` invocations at shell startup; vault access resolves lazily via `bw_session()` (~39s → ~0.2–0.5s to prompt).

**Architecture:** Three-tier lazy session resolver in `functions/common_funcs` (set → `.zprofile` cache → on-demand unlock reading credentials from the secrets file at use time), wired into `bw_get_secret`; the decrypted secrets file loses its source-time `bw` executions.

**Tech Stack:** Bash-compatible zsh shell functions, `bw` CLI, repo test harness (`tests/run_all_tests.sh`, shared style of `tests/*_test.sh`).

## Global Constraints

- Shell libs stay bash+zsh compatible (`sync_encrypted.sh` sources `common_funcs` with bash).
- Credentials never exported to the interactive session by `bw_session` (one-shot env prefixes / `--pwfile` process substitution only).
- Spec: `docs/superpowers/specs/2026-12-06-instant-zsh-startup-design.md`.
- Tests in `./tests`, runner-wired; every task red-green (TDD).
- 2-space indent, lines < 80 chars in shell code.
- Secrets VALUES must never appear in the plan, code, test files, or commit messages.

---

### Task 1: `bw_session()` + `bw_get_secret()` wiring

**Files:**
- Modify: `functions/common_funcs` (after `bw_get_secret`, around line 92)
- Test: `tests/lazy_bw_session_test.sh` (new)

**Interfaces:**
- Produces: `bw_session()` — returns 0 and exports `BW_SESSION` on success, 1 on failure; `bw_get_secret <item>` unchanged signature, now session-resolving.

- [ ] **Step 1: Write the failing tests** (T2 fast path, T3 slow path, T4 consumer)

Create `tests/lazy_bw_session_test.sh`:

```bash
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
cat > "$SBX/private/secrets" << 'EOF'
export BW_PASSWORD=fakepw123
export BW_CLIENTID=fakeclient
export BW_CLIENTSECRET=fakesecret
EOF
chmod 600 "$SBX/private/secrets"
rm -f "$BW_CALLS_LOG"; : > "$BW_CALLS_LOG"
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

# T3b no secrets file and non-tty: fails cleanly, no crash
unset BW_SESSION
mv "$SBX/private/secrets" "$SBX/private/secrets.bak"
if bw_session 2>/dev/null; then t3b=0; else t3b=1; fi
check "T3b missing credentials -> clean failure" "$t3b" "rc=$t3b"
mv "$SBX/private/secrets.bak" "$SBX/private/secrets"

# T4 consumer: bw_get_secret resolves a session on demand
unset BW_SESSION
rm -f "$BW_CALLS_LOG"; : > "$BW_CALLS_LOG"
val=$(bw_get_secret SOME_ITEM)
check "T4 bw_get_secret returns secret" \
  "$([[ "$val" == "S3cretValue" ]] && echo 1)" "got=$val"
check "T4 consumer triggered a session resolve" \
  "$(grep -q 'unlock' "$BW_CALLS_LOG" && echo 1)" "$(cat "$BW_CALLS_LOG")"

echo ""
if [[ $FAILS -gt 0 ]]; then echo "$FAILS failure(s)"; exit 1; fi
echo "All checks passed"
```

- [ ] **Step 2: Run to verify RED**

Run: `bash tests/lazy_bw_session_test.sh`
Expected: FAIL — `bw_session: command not found`.

- [ ] **Step 3: Implement `bw_session` + wire `bw_get_secret`**

In `functions/common_funcs`, directly ABOVE `bw_get_secret()` add:

```bash
#########################################################################
# Resolve a usable BW_SESSION lazily — never called at shell startup.
# Tiers: already set -> cached in ~/.zprofile -> real unlock. Credentials
# are read from the secrets file at use time and are never exported.
#
bw_session() {
  [[ -n "${BW_SESSION:-}" ]] && return 0

  # fast path: cached session from the login-shell cache (0600)
  if [[ -r "$HOME/.zprofile" ]]; then
    local cached
    cached=$(grep -E '^export BW_SESSION=[A-Za-z0-9+/=_-]+$' \
      "$HOME/.zprofile" 2>/dev/null | cut -d= -f2- | tail -n 1)
    if [[ -n "$cached" ]]; then
      export BW_SESSION="$cached"
      return 0
    fi
  fi

  command -v bw >/dev/null 2>&1 || return 1

  # slow path: credentials from the secrets file, one-shot only
  local secrets="${SECRETS_FILE:-$HOME/private/secrets}"
  [[ -r "$secrets" ]] || return 1
  local pw
  pw=$(grep -E '^export BW_PASSWORD=' "$secrets" | cut -d= -f2- | tail -n 1)
  [[ -n "$pw" ]] || return 1

  export BW_SESSION=$(bw unlock --pwfile <(printf %s "$pw") --raw 2>/dev/null)

  # vault logged out entirely? one apikey login, then unlock again
  if [[ -z "${BW_SESSION:-}" ]]; then
    local cid csec
    cid=$(grep -E '^export BW_CLIENTID=' "$secrets" | cut -d= -f2- | tail -n 1)
    csec=$(grep -E '^export BW_CLIENTSECRET=' "$secrets" | cut -d= -f2- | tail -n 1)
    [[ -n "$cid" && -n "$csec" ]] || return 1
    BW_CLIENTID="$cid" BW_CLIENTSECRET="$csec" \
      bw login --apikey --raw >/dev/null 2>&1 || return 1
    export BW_SESSION=$(bw unlock --pwfile <(printf %s "$pw") --raw 2>/dev/null)
  fi
  [[ -n "${BW_SESSION:-}" ]] || return 1

  # persist for future shells (same cache file the old eager path used)
  local zf="$HOME/.zprofile"
  umask 077
  { [[ ! -f "$zf" ]] || grep -vE '^export BW_SESSION=' "$zf" > "$zf.tmp";
    echo "export BW_SESSION=$BW_SESSION" >> "$zf.tmp"; } 2>/dev/null \
    && mv -f "$zf.tmp" "$zf" && chmod 600 "$zf" 2>/dev/null
  return 0
}

#########################################################################
# Fetch a secret from the Bitwarden vault by item name.
```

And change `bw_get_secret`'s first line from

```bash
bw get item "$1" 2>/dev/null | jq -r 'if .type == 2 then .notes else .login.password end'
```

to

```bash
bw_session || return 1
bw get item "$1" 2>/dev/null | jq -r 'if .type == 2 then .notes else .login.password end'
```

- [ ] **Step 4: Run to verify GREEN**

Run: `bash tests/lazy_bw_session_test.sh`
Expected: `All checks passed`, exit 0.

- [ ] **Step 5: Commit**

```bash
git add functions/common_funcs tests/lazy_bw_session_test.sh
git commit -m "bw: lazy bw_session resolver — no vault calls at shell startup"
```

---

### Task 2: Startup-clean regression test + runner wiring

**Files:**
- Test: `tests/lazy_bw_session_test.sh` (append T1)
- Modify: `tests/run_all_tests.sh` (six places, same pattern as `gpu_box`)

**Interfaces:**
- Consumes: `bw_session` (Task 1).
- Produces: runner suite `lazy_bw_session`.

- [ ] **Step 1: Append T1 to the test** (before the summary block)

```bash
# T1 the full startup chain must not invoke bw at all
ENV_HOME="$SBX"; rm -f "$BW_CALLS_LOG"; : > "$BW_CALLS_LOG"
mkdir -p "$ENV_HOME/env/tmp/private" "$ENV_HOME/env/var/private" \
  "$ENV_HOME/env/functions" "$ENV_HOME/env/config" "$ENV_HOME/env/scripts/sync"
cp "$ENV_DIR/.env.zsh" "$ENV_HOME/.env.zsh" 2>/dev/null || true
cp "$ENV_DIR/functions/"* "$ENV_HOME/env/functions/" 2>/dev/null || true
cp "$ENV_DIR/scripts/sync/sync_env.sh" "$ENV_HOME/env/scripts/sync/" 2>/dev/null || true
echo 'CHECK_INTERVAL_DAYS=99999' > "$ENV_HOME/env/config/repo.conf"
# .env.zsh's secrets fallback path (the real box reaches the same file via
# the ~/private symlink)
cp "$SBX/private/secrets" "$ENV_HOME/env/var/private/secrets"
zsh -c "export HOME='$ENV_HOME'; source $ENV_HOME/.env.zsh" >/dev/null 2>&1
check "T1 rc chain spawns zero bw calls" \
  "$([[ ! -s "$BW_CALLS_LOG" ]] && echo 1)" "$(cat "$BW_CALLS_LOG")"
```

Note: `.env.zsh` must NOT itself invoke bw even while the real secrets file
still contains the old lines — but until Task 3 lands, the copied secrets
file still has them, so T1 fails now (RED). This is the intended sequence:
T1 is the regression lock for Task 3's secrets edit.

- [ ] **Step 2: Run to verify RED**

Run: `bash tests/lazy_bw_session_test.sh`
Expected: `T1 rc chain spawns zero bw calls: FAIL` (old secrets lines call bw).

- [ ] **Step 3: Wire the suite into the runner** (six places, mirroring `gpu_box`)

In `tests/run_all_tests.sh`:
1. case options line: add `|lazy_bw_session` before `|docker`
2. flags init: `run_lazy_bw_session=0` after `run_gpu_box=0`
3. `all)` list: `run_lazy_bw_session=1` after `run_gpu_box=1`
4. case entries: `lazy_bw_session)  run_lazy_bw_session=1 ;;` after `gpu_box)`
5. dispatch block after the gpu_box one:

```bash
if [[ $run_lazy_bw_session -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Lazy BW Session" "$SCRIPT_DIR/lazy_bw_session_test.sh" "$suite_counter"
fi
```

6. help text: `echo "  lazy_bw_session         bw stays out of shell startup"`

- [ ] **Step 4: Run suite via runner**

Run: `bash tests/run_all_tests.sh --only lazy_bw_session 2>&1 | tail -8`
Expected: suite runs; T1 still FAIL (Task 3 not applied) — acceptable
interim state; T2-T4 PASS.

- [ ] **Step 5: Commit**

```bash
git add tests/lazy_bw_session_test.sh tests/run_all_tests.sh
git commit -m "tests: lazy_bw_session suite + runner wiring (startup bw ban)"
```

---

### Task 3: Secrets file edit + end-to-end verification

**Files:**
- Modify: `~/private/secrets` (= `env/tmp/private/secrets`, decrypted copy;
  user re-encrypts via envsync afterwards)

**Interfaces:**
- Consumes: nothing new; removes the source-time `bw` executions that
  `BW_STATUS=` / the two unlock lines performed.

- [ ] **Step 1: Edit the decrypted secrets copy** — delete these lines,
  keep everything else byte-identical:

- line `BW_STATUS=$(bw status --raw)`
- the `if [[ $BW_STATUS == …` / `bw login --apikey --raw` / `elif` /
  `touch ~/.zprofile …` / `fi` block (5 lines)
- the line `export BW_SESSION=${BW_SESSION:-$(bw unlock --passwordenv BW_PASSWORD --raw)}`

Keep: `export BW_CLIENTID`, `export BW_CLIENTSECRET`, `export BW_PASSWORD`,
`# export BW_SESSION=…` comment, `unset BW_PASSWORD BW_CLIENTSECRET BW_CLIENTID`,
and every static secret below line 15.

- [ ] **Step 2: Verify T1 flips GREEN**

Run: `bash tests/lazy_bw_session_test.sh`
Expected: `All checks passed` (T1 now passes with the real secrets copy).

- [ ] **Step 3: Measure after**

```bash
for i in 1 2 3; do timeout 30 /usr/bin/time -f "run$i: %es" zsh -i -c exit 2>&1 | tail -1; done
```
Expected: sub-second to low single digits under load (was 38–64s).

- [ ] **Step 4: Full suite sanity**

Run: `bash tests/run_all_tests.sh --skip-docker 2>&1 | tail -12`
Expected: no new failures vs the pre-change baseline.

- [ ] **Step 5: Remind the user to run `envsync`** to persist the secrets
  change into the encrypted clone. Do NOT run it for them (user decision).

- [ ] **Step 6: Commit** (secrets file is gitignored — nothing to commit for
  it; the code+tests landed in Tasks 1–2)

```bash
git status --short   # expect clean of new changes
```
