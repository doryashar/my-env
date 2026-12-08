# Instant zsh startup — remove Bitwarden from shell init (2026-12-06)

## Problem

Interactive zsh startup (until `.zshrc` finishes) measured at **50–64s wall**
on this box (load 26 on 2 cores). A timestamped xtrace of the full rc chain
(`~/.zshenv` → z4h → `~/.zshrc` → `~/.env.zsh` → secrets) attributes:

| Step | Time |
|---|---|
| `BW_STATUS=$(bw status --raw)` (secrets file) | 13.9s |
| `bw unlock --passwordenv BW_PASSWORD --raw` (secrets file) | 25.1s |
| everything else: z4h, ohmyzsh, env.zsh, fnm/nvm guards | ~0.2s |

The secrets file (`~/private/secrets`, symlink → `env/tmp/private/secrets`)
is sourced by `~/.env.zsh` on every shell and executes Bitwarden CLI at
source time — violating the repo principle "no side effects at source time"
(commit f3ef06ed). Non-login interactive shells (tmux panes, `-i -c`) lack
the `.zprofile` session cache and re-run the 25s unlock every time.

## Goal

Interactive shell ready in ~0.2–0.5s. **Zero `bw` invocations at shell
startup.** Vault access resolves lazily, on first use.

## Decisions (user-approved)

- Session UX: **lazy on demand** — `bw_session()` helper; no eager unlock,
  no `bw status` at startup.
- After editing the decrypted secrets copy, **the user runs envsync** to
  persist to the encrypted clone.
- Out of scope (measured harmless): z4h auto-update/install lines,
  ohmyzsh example lines, nvm/fnm guards, `.env.zsh` sourcing chain.

## Design

### 1. `bw_session()` in `functions/common_funcs`

Three-tier resolution, first vault-needing command pays at most one unlock:

1. `BW_SESSION` already set → return 0 (0 cost).
2. Fast path: grep cached `export BW_SESSION=…` from `~/.zprofile` (0600,
   pre-existing mechanism) → export → return 0. No `bw` spawned.
3. Slow path: `bw` missing → return 1. Else read `BW_PASSWORD` from
   `~/private/secrets` (fallback `"$ENV_DIR/tmp/private/secrets"`), unlock
   via `--pwfile <(printf %s …)` (password never exported, never in argv),
   cache session to `~/.zprofile` (atomic, 0600), scrub password variable.

### 2. Consumer wiring

`bw_get_secret()` calls `bw_session || return 1` before `bw get item`.
`sync_encrypted.sh` is left untouched (own deliberate unlock flow; not on
the startup path).

### 3. Secrets file edit (decrypted copy)

- Delete `BW_STATUS=$(bw status --raw)` (no shell-scope consumer).
- Delete the `.zprofile`-writing `bw unlock` line and the
  `BW_SESSION=${BW_SESSION:-$(bw unlock …)}` line.
- Keep `export BW_PASSWORD` + end-of-file `unset BW_PASSWORD` —
  `sync_encrypted.sh` depends on the export when sourced interactively.

### 4. Tests — `tests/lazy_bw_session_test.sh` (runner-wired)

Sandboxed `HOME`; `bw` mocked with a call-counting stub.

- T1: sourcing the full rc chain invokes `bw` **0 times**.
- T2: `bw_session` fast path uses the `.zprofile` cache, no `bw` call.
- T3: slow path calls `bw unlock` with the file's password and caches the
  session to the sandbox `.zprofile`.
- T4: `bw_get_secret` resolves a session on demand and returns the secret.

## Known trade-offs (kept, not worsened)

- Session token stays in `~/.zprofile` plaintext (0600) — pre-existing.
- First vault-needing command after a stale session pays the unlock.
- Stale cached session fails at consumer time; recovery is explicit:
  `unset BW_SESSION; sed -i '\|^export BW_SESSION=|d' ~/.zprofile; bw_session`
  (session validation at startup would reintroduce the `bw` cost).

## Expected outcome

~39s → ~0.2–0.5s to prompt on every shell; deterministic regression guard
via the mock `bw` call counter.
