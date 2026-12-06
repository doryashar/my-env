# Assi Sandbox — containment plan

**Date:** 2026-12-01 · **Status:** DRAFT — awaiting Dor's approval
**Goal:** Assi's hands (every terminal command his cron agents run) execute inside a
container he cannot leave, seeing ONLY the files he needs. Even a fully
prompt-injected Assi could not read Dor's home, other projects, credentials, or
damage the host.

## Threat model

Today Assi's cron agents (watchdog, qa-loop, Assi/Peter inbox jobs) run terminal
commands as `ubuntu` — full shell, full home dir, all credentials (himalaya
config holds 3 accounts' passwords, google_token.json = Dor's Gmail token,
.env files, AiLaw/GoldenTours projects). Guardrails are PROMPT rules only.
A successful injection could exfiltrate or destroy anything `ubuntu` can reach.

## What Assi legitimately needs (the allowlist)

| Need | Source today | Sandbox location |
|---|---|---|
| wahermes workdir (events, outbox, blocklist, settings, scripts, media, reminders, pending, RSVPs) | ~/apps/wahermes | /srv/assi/wahermes (rw, moved) |
| email-agent scripts + state (check_*.py, *_state.json, email_brief) | ~/.hermes/email-agent | /srv/assi/email-agent (rw; scripts ro) |
| himalaya config — **assi account ONLY** (today: 3 accounts' passwords in one TOML) | ~/.config/himalaya/config.toml | /srv/assi/himalaya/config.toml (rw; assi-only) |
| Google token (Tasks/Calendar API, dor.yashar@gmail.com scopes) | ~/.hermes/google_token.json | /srv/assi/google/token.json (rw) |
| Vision/LLM endpoint key (z.ai) | inline in ~/.hermes/config.yaml | /srv/assi/zai_key (ro) — key moved to env file |
| GPU STT endpoint (10.147.17.2) + api.z.ai + googleapis + IMAP/SMTP + Telegram DCs (transcripts) | network | allowlisted egress (phase 2) |

Everything else — /home/ubuntu/* (projects, YasharTelegramUser, env repo,
hermes profile/skills/cron config, .env, other credentials), docker socket,
system dirs — **invisible**.

## Architecture (recommended: per-command container)

- Image `assi-box` (built once, versioned): debian-slim + python3 + himalaya
  binary + preinstalled python deps (telethon, google-auth, faster-whisper
  fallback) — no live package installs needed at runtime.
- Long-lived container `assi-box` (restart policy unless-stopped) with ONLY the
  /srv/assi/* bind mounts, `--read-only` rootfs + tmpfs /tmp, `no-new-privileges`,
  dropped capabilities, non-root UID inside.
- All Assi cron prompts change their command recipe from `python3 ~/apps/...`
  to `docker exec assi-box <cmd>` (one wrapper: `/usr/local/bin/assi-run`,
  owned root, so Assi can't edit the wrapper or docker flags).
- The BRAIN stays on the host (Hermes cron, ubuntu) — but every file/network
  touch goes through the wrapper, so the container bounds what the brain can do.
  Hermes itself (its API keys, session files, skills) is never exposed.
- wahermes daemon moves INTO the container too (systemd service running
  `docker exec -d assi-box /usr/local/bin/wahermes` or compose service) — fixes
  daemon lifecycle + sandbox in one move. Session DB (wa-store.db) rides in
  /srv/assi/wahermes — never copied to a second live client (standing law).

### Egress (phase 2, after basic sandbox is proven)

Default-deny network policy: allow IMAP/SMTP (purelymail), api.z.ai,
googleapis.com, 10.147.17.2 (STT), Telegram DCs + PyPI only during image build.
Implemented via an internal egress-proxy container or nftables rules keyed on
the container's network namespace. Phase 1 ships WITHOUT egress restriction
(network exposure is much lower risk than filesystem, and DNS/allowlist
filtering adds moving parts).

## Steps

1. Create /srv/assi/{wahermes,email-agent,himalaya,google,zai_key}; move wahermes
   (git-safe: it's not a git repo — plain move) and copy email-agent scripts
   (scripts become read-only binds; state files rw).
2. Split himalaya config: assi-only TOML for the sandbox (Peter/Gmail passwords
   never enter it).
3. Copy google_token.json + write z.ai key file; verify Tasks/Calendar calls
   work from inside.
4. Build assi-box image; systemd unit `assi-box.service` (the long-lived
   container) + `wahermes-in-box.service`.
5. Wrapper `/usr/local/bin/assi-run` (root-owned): `exec docker exec assi-box "$@"`.
6. Rewrite the 4 cron prompts' command paths (watchdog, qa-loop, Assi inbox,
   Peter inbox) to use the wrapper; the LLM instructions already use relative
   recipe names, so it's path-prefix + a "you are sandboxed, /srv/assi is your
   whole world" line.
7. Migrate wahermes systemd unit into the container; verify WhatsApp reconnect,
   outbox send, receipts, presence.
8. Verification battery (all from inside the container):
   - `ls /home/ubuntu` → permission error; `cat ~/.hermes/config.yaml` → error
   - tick runs end-to-end (extract → classify → outbox send → self-chat)
   - invite/RSVP/tasks/transcripts/vision helpers all still work
   - `docker exec` cannot escape: no docker socket inside, no privileged flags
9. Rollback: stop assi-box, point cron paths back to host, restart host wahermes
   (all state lives in /srv/assi, host-readable — zero data lock-in).

## Origin gate hardening (SHIPPED 2026-12-01 — part of the sandbox contract)

`/usr/local/bin/assi-escalation-gate` (root:root 755, sudoers: ubuntu may run
only this via `sudo`) — the escalation lane's origin decision lives HERE, not in
any prompt Assi can reach:
- Every pending escalations.json entry claiming `is_me: true` is re-verified
  against events.jsonl by `msg_id` (must exist, must be out-device/is_me).
- Verified entries get `origin_verified: true` + `verified_task` = the AUTHORITATIVE
  message text from events.jsonl (the handler executes that text, not the entry's
  task text — a fabricated task around a real Dor message is defanged).
- Unprovable entries are auto-rejected: `done: true`,
  result "נדחה: האצלה מותרת רק לבקשות מהמספר של דור עצמו".
- escalations.json ownership/mode preserved on rewrite (verified).
- Verified live: fake is_me+fake msg_id → auto-rejected; real out-device msg_id →
  stamped with the true text.
The escalation-handler prompt instructs: run the gate first, execute ONLY
origin_verified entries' verified_task, never decide origin itself.

In-sandbox hardening for this gate (build phase must include):
- events.jsonl is mounted READ-ONLY into the agent's view (the daemon writes it
  via its own uid — uid separation inside the container: daemon 10001 rw,
  agent 10002 ro). This removes the residual forge-events attack.
- The gate script stays on the HOST (root-owned), never enters the container.

## Review response (GLM 5.4 review 2026-12-01, 12 findings — plan REVISED)

1. Gate tmp symlink attack (CRITICAL) — FIXED & verified: tmp created with
   O_EXCL|O_NOFOLLOW, meta via fd ops, rename-not-follow; planted symlink →
   write refused (rc=0, entries stay unverified, fail-safe).
2. "Prompt-enforced sandbox" (CRITICAL) — ACCEPTED: a host-shell terminal can
   never be caged by a wrapper the LLM invokes. REVISED ARCHITECTURE: Assi's
   cron jobs run INSIDE the container — a containerized Hermes gateway
   (assi-box) executing the watchdog/qa-loop/inbox jobs with terminal =
   container shell (uid 10002, no docker socket, no host paths). The main
   gateway (ubuntu) keeps only the orchestrator role. Assi's outputs reach
   WhatsApp via the mounted wahermes outbox (files — no Telegram tokens needed
   inside). cron definitions for Assi's jobs live in the container gateway's
   own config; the host gateway's copies are removed to avoid double-firing.
3. Wrapper/pinning (HIGH) — moot under (2) (no docker exec path at all); the
   container itself runs --user 10002:10002, cap-drop, read-only rootfs, and
   ubuntu is REMOVED from the docker group only if Assi never needs docker ops
   (the main gateway's own docker use is unaffected by container internals).

## Effort & risk

- ~half a day. Biggest risks: himalaya config split (password quoting — known
  TOML literal gotcha), UID/permission mismatch on moved files, and any script
  with a hardcoded /home/ubuntu path (grep first: assi_*.py use absolute paths —
  parameterize BASE).
- Explicitly OUT of scope for v1: network egress filtering (phase 2), sandboxing
  the escalation-handler's full-toolset runs (it inherits the same wrapper for
  terminal commands; browser tools run on host — separate decision if Dor ever
  enables browser work for Assi).
