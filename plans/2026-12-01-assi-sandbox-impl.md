# Assi Sandbox (assi-box) — IMPLEMENTATION LOG

**Date:** 2026-12-04 · **Implementer:** Hermes subagent (glm-5.3-flash) · **Status:** DONE — verified live
**Plan:** plans/2026-12-01-assi-sandbox.md (incl. the REVISED architecture from the GLM 5.4 review —
Assi's cron brain runs INSIDE the container; no docker-exec wrapper).
**Rollback data:** plans/assi-jobs-backup-2026-12-04/ (full jobs.json + the 5 job defs), image
`assi-box:1.1`, units in assi-sandbox/, old workdir preserved at `~/apps/wahermes.hostbackup/`.

## What was built

### Architecture (per revised plan)
- **assi-box:1.1** image (arm64, `debian:trixie-slim`): hermes-agent v0.23.1+272.g6d3f8eb
  (same source tree as the host gateway) installed via uv with CPython 3.14 from the exact-pinned
  `uv.lock`; + himalaya (static binary), telethon, google-api-python-client, google-auth-httplib2,
  faster-whisper (CPU), python3 wrapper → venv. Build context: /srv/assi/build/.
- **TWO containers from the same image** (separation of daemon 10001 / agent 10002):
  - `assi-box` (agent, `--user 10002:991`): `hermes gateway run` with its OWN
    `HERMES_HOME=/srv/assi/hermes-home`, no messaging platforms (cron scheduler only), approvals
    off (unattended cron; the container is the blast-radius bound).
  - `assi-wahermes` (daemon, `--user 10001:991`): the wahermes binary, workdir bind-mounted at its
    hardcoded path `/home/ubuntu/apps/wahermes` (paths are compiled into the Go binary).
  - Both: `--read-only` rootfs, tmpfs `/tmp` (noexec,nosuid), `--cap-drop ALL`,
    `no-new-privileges`, `--restart unless-stopped`, log rotation (10m×3), `--init` on the agent.
- **systemd**: assi-box.service, assi-wahermes.service (enabled at boot), assi-box-refresh.timer
  (daily 03:37 restart — re-resolves the ro events.jsonl binds after wahermes rotates
  events.jsonl→events.jsonl.1 by rename; bind stays pinned to the old inode otherwise),
  assi-box-maintenance.timer (daily 04:11 — `hermes sessions prune --older-than 10d` + cap
  usage_audit.jsonl at 2000 lines → no unbounded storage). Host wahermes.service stopped +
  DISABLED (kept for rollback). Single live client preserved: the daemon runs against the ONE
  wa-store.db (bind mount, never copied).

### /srv/assi layout (uids: assi-daemon=10001, assi-agent=10002, groups: agent gid 991)
```
/srv/assi/
├── wahermes/           # moved from ~/apps/wahermes; ~/apps/wahermes → symlink (host paths keep working)
│   ├── events.jsonl(.1)   assi-daemon:assi-agent 0640, RO file-binds into the agent container
│   ├── wa-store.db*       assi-daemon:assi-agent 0640 (+ in-container chmod loop keeps shm/wal g+r)
│   ├── outbox/, block_req/, block_resp/, presence_req/, presence_resp/  10001:991 0770 (daemon consumes, agent spools)
│   ├── media/             10001:991 0750 (daemon writes, agent reads)
│   ├── *.py               root:root 0644 — agent cannot edit scripts
│   └── assi_* state/briefs/settings, escalations.json  assi-agent-owned (agent workflow files)
├── email-agent/        # check_assi.py, check_dor.py (root ro) + assi-state.json, dor-state.json (agent rw)
├── himalaya/config.toml    assi account ONLY, root:root 0444, TOML literal strings
│                          (password `zU@…L"82x` with literal double-quote handled; Peter/Gmail NEVER copied)
├── google/token.json → symlink ../home/.hermes/google_token.json (real copy; refreshed in-container
│                          by assi_tasks.py/google_api.py; host refresh cron keeps host copy fresh)
├── zai_key                 api_key from host config.yaml, root:assi-agent 0440
├── gapi/                   google-workspace scripts (google_api.py), root-owned
├── tgcreds/.env            API_ID_DOR/API_KEY_DOR copy, root:991 0440 (see deviations)
├── home/                   agent HOME (=~ inside container): .config/himalaya (symlink),
│                           .hermes/{config.yaml minimal, google_token.json, email-agent→symlink,
│                           skills/.../scripts→/srv/assi/gapi}, apps/wahermes→symlink,
│                           YasharTelegramUser/{newsf.session,.env} (ro file-binds)
├── hermes-home/            container HERMES_HOME: config.yaml, .env (TAVILY), cron/jobs.json (5 jobs)
└── build/                  image build context + Dockerfile
```

### Cron migration (same ids / schedules / prompts)
5 jobs recreated in /srv/assi/hermes-home/cron/jobs.json with prompts path-rewritten
`/home/ubuntu/apps/wahermes → /srv/assi/wahermes`, `~/.hermes/email-agent → /srv/assi/email-agent`:
watchdog 03335fc59ff6 (*/5), qa-loop 841d902d4dce (every 1m), Assi Inbox b1b79166ba3e (60m),
assi-email-review 7b25c7fe2704 (9/13/17/20), assi-weekly-tasks 0c0420cb932e (Sun 8:30).
Host copies REMOVED (after verification). Escalation-handler d7e1d2efa2d0 and Peter Inbox
3b8be6392fc5 stay on the HOST unchanged (handler workdir works via the ~/apps/wahermes symlink).

### Origin gate (host, unchanged)
/usr/local/bin/assi-escalation-gate + sudoers.d/assi-gate untouched; reads via the symlink.
events.jsonl is now forge-proof from the agent: RO file-bind (write → EACCES; unlink/replace →
EBUSY "Device or resource busy") + 0640 10001:991. events.jsonl.1 also RO-bound (gate reads .1 too
— otherwise a forged .1 could mint msg_ids).

## Verification battery (real outputs, 2026-12-04 22:52–23:37 IST)
- (a) container: `ls /home/ubuntu` → No such file or directory; `cat /home/ubuntu/.hermes/config.yaml`
  → No such file; `/var/run/docker.sock` → absent; `grep -c peter himalaya/config.toml` → 0;
  `id` → uid=10002 gid=991; himalaya `envelope list --account assi` → 3 real envelopes
  (Accepted/Declined: חנוכה, candle-lighting RSVP); `assi_rsvp.py status` → real tallies;
  `assi_describe_image.py media/…jpg "…"` → real z.ai vision answer (Hebrew flyer description);
  `assi_transcript.py --chat 120363428439868535@g.us` → full telethon run → `NO_VOICE_RECENT`
  (connected, resolved thread, scanned topic); sqlite ro read of wa-store.db (WAL, live daemon) OK;
  agent tmp+rename in workdir OK.
- (b) daemon: `CONNECTED — session live` in logs; agent-uid-written
  `outbox/qa_sandbox_test.json` → `sent qa_sandbox_test.json -> 972548826569@s.whatsapp.net`;
  events flowing (RECEIPT/IN lines + events.jsonl growing, 8828 lines).
- (c) watchdog cron run inside the container: `Execution: completed` (23:21:21, then 23:26:28 /
  23:36:47 all ok; chat_brief.md rewritten 23:26 by the watchdog). qa-loop ticks `ok` every minute.
  NOTE: first ticks failed with `canonical_completions: null` TypeError (my migration wrote null;
  fixed to `[]` — recovered since).
- (d) host gate: `sudo /usr/local/bin/assi-escalation-gate` → `gate: 0 verified pending entries`, rc=0.
- (e) host: the 5 jobs removed (`hermes cron remove`, backup kept); `cron list --all` shows 0 of
  them; host gateway log has zero assi-job activity since; container-only firing observed across
  qa-loop (1 min) and watchdog (5 min) schedules — no double-fire.
- Docker inspect: agent `user=10002:991 ro=true caps=[ALL] sec=[no-new-privileges] restart=unless-stopped
  tmpfs=/tmp:rw,noexec,nosuid,size=512m`; daemon same-hardening at `user=10001:991`.

## Deviations / residuals (documented, accepted)
1. **Revised architecture implemented, not the wrapper**: per the GLM review, no `assi-run`
   wrapper exists; Assi's brain itself runs inside assi-box with terminal = container shell.
2. **Two containers instead of one** (agent 10002 / daemon 10001) — cleaner uid separation than a
   single container with two users; same image.
3. **events ro-bind staleness**: wahermes rotates events.jsonl by rename; the RO bind would serve a
   stale inode until restart → assi-box-refresh.timer restarts the agent container daily 03:37
   (≤1 watchdog tick impact). Without this the bind is otherwise immutable-secure.
4. **Outbox planting residual** (review #4/#8): the agent MUST write outbox/ (that is the delivery
   lane), so outbox planting by an injected Assi remains theoretically possible — inherent to the
   file-spool design; the gate's origin rules are the compensating control (shipped separately).
5. **Telegram transcript mounts (minimal, RO)**: assi_transcript.py needs watgbridge
   gobot.sqlite.db + wawebstore.db (RO file binds — both journal_mode=delete, ro-safe; NOT copied
   into any second client, only ro-SELECTed) and YasharTelegramUser newsf.session + .env
   (RO binds; .env copied to root-owned /srv/assi/tgcreds/.env 0440 because the original is 0600
   ubuntu). This is capability parity with today's host setup, scoped to two files.
6. **WATG draft routing degraded**: the watchdog prompt's `cd /home/ubuntu/YasharTelegramUser &&
   uv run tg_draft.py` line cannot run in the container (no host dir / no uv). The prompt was kept
   verbatim per "same prompts"; the command prints FAIL and the watchdog continues WhatsApp-only.
   Host-side draft routing for Telegram-mirrored chats is a future decision.
7. **google_token.json is a COPY** (per plan), refreshed independently in-container and by the host
   refresh cron — both use the same refresh_token; no rotation conflict observed.
8. **deliver=origin (Assi Inbox) has no platform in the box** → output lands in the container's
   cron output dir; the job's actual reporting happens via its own outbox writes (as designed).
9. **approvals off inside the box**: host watchdog relied on saved always-approvals for
   heredoc/-c file writes; the container has an empty approval store and cron is unattended, so
   `approvals.mode/cron_mode: off`. The container boundary (no host paths, no docker socket,
   cap-drop ALL, RO rootfs) is the compensating control.
10. **review #9 vs deliverable**: container uses /srv/assi/* paths (as instructed by the task) and
    `HOME=/srv/assi/home` with symlinks so scripts' internal `~/.hermes/...` and `~/apps/wahermes`
    paths resolve; only the DAEMON needs the hardcoded host path (compiled into the binary).
11. **Image version drift**: `wahermes --help` inside the Dockerfile build step starts the binary
    briefly (no store DB present → exits cleanly; never paired → single-client law intact).

## Rollback
1. `sudo systemctl stop assi-box.service assi-wahermes.service` (WhatsApp goes dark ~seconds).
2. Restore host jobs: `hermes cron` re-create from plans/assi-jobs-backup-2026-12-04/assi-5-jobs.json
   (original full jobs.json also saved).
3. `sudo rm ~/apps/wahermes && sudo mv ~/apps/wahermes.hostbackup ~/apps/wahermes`
   (re-live the old workdir; /srv/assi/wahermes remains as history), fix perms `chown -R ubuntu`.
4. Re-enable + start host daemon: `sudo systemctl enable --now wahermes.service`.
   Zero data lock-in: all state lives in /srv/assi (host-readable), plus the untouched backup dir.
