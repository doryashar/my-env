#!/usr/bin/env python3
"""log-sentinel — recurrent error watcher for OCI: docker containers, Hermes cron
jobs, systemd units. no_agent cron job; empty stdout = silence.

Modes: check (every 15 min — prints CRITICAL alerts) | digest (daily 09:00 —
prints accumulated MINOR errors).

Dedup: signature = sha1(source + normalized message). Same signature stays
silent for COOLDOWN_H hours unless its count doubles (escalation line).
First run seeds silently (records existing errors, alerts nothing).
"""
import fcntl, hashlib, json, os, re, subprocess, sys, time

MODE = "digest" if sys.argv[1:2] == ["digest"] else "check"
STATE_FILE = os.environ.get("LOG_SENTINEL_STATE") or \
    os.path.expanduser("~/.hermes/cron/log-sentinel-state.json")
COOLDOWN_H = 24
WINDOW_MIN = 16            # logs window per tick (>= cadence 15)
MAX_LINES_PER_SRC = 200    # blowup guard
MISSED_CRON_MIN = 30       # next_run_at overdue by this = alert

CRIT_RE = re.compile(r"Traceback|FATAL|\bpanic\b|\bOOM\b|out of memory|OutOfMemory|MemoryError|\bKilled\b|level=fatal|exited prematurely"
                     r"|no writable volumes|not enough data nodes", re.I)
MINOR_RE = re.compile(r"level=error|ERROR|\berror\b|failed|exception", re.I)
# noise never worth reporting (verified harmless)
IGNORE_RE = re.compile(
    r"no such file or directory.*nginx\.tmp"      # caddy/nginx tmp races
    r"|client.*reset by peer.*reading header"     # internet scanner noise on caddy
    r"|TLS handshake error.*no application protocol"  # scanners probing caddy
    r"|http: TLS handshake error"
    r"|\bTask \S+\[[0-9a-f-]+\] succeeded in [\d.]+s: "  # celery success lines contain "'errors': 0"
    r"|successfully completed with \d+ successful tasks and 0 failed"  # meilisearch per-batch success INFO
    r"|^[IWD]\d{4} .*\b(assign count|topo failed to pick)", re.I)  # seaweedfs glog-INFO "failed" verbosity lines
UNIT_IGNORE_RE = re.compile(
    r"session \d+ opened|pam_unix"
    r"|Invalid user|Connection closed|Did not receive identification|Unable to negotiate"
    r"|Disconnected from|Received disconnect"
    r"|maximum authentication attempts exceeded"
    r"|kex_exchange_identification", re.I)   # ssh scanner noise

# Per-container minor-noise suppression (Dor-approved noise decisions).
# Applied ONLY to classify()==minor results — CRIT always wins first (a sloppy
# scoped pattern must never silence a Traceback on that container).
SCOPED_MINOR_IGNORE = {
    "ailaw-review-pg": re.compile(       # GLM review-pipeline test DB (2026-12-04)
        r"relation \"core_[a-z_]+\" does not exist"          # queried pre-migration
        r"|current transaction is aborted"                    # cascade of the above
        r"|database \"(?:test_)?gate(?:_batch)?\" already exists"  # pipeline create/drop cycle
        r"|duplicate key.*uq_idempotency_user_key"       # idempotency race in test DB
        r"|storage\.ensure_bucket_failed", re.I),  # via storage.ensure_bucket_failed (dotted)
    "pr1078-test-pg": re.compile(            # PR test DB: same pre-migration noise
        r"relation \"core_[a-z_]+\" does not exist"
        r"|current transaction is aborted", re.I),
}

# review-pg statement-echo drop (2026-12-05): postgres (log_min_error_statement=error)
# echoes every failed statement, and the app's request_logging INSERT into
# core_system_log_systemlog fails on the test DB (pre-migration). The ERROR line is
# already minor-suppressed above, but its STATEMENT: echo contains the literal word
# "traceback" as a COLUMN NAME -> CRIT_RE matched -> 443 false crits in one sweep.
# Drop that echo pre-classify, scoped to THIS container AND this exact table only —
# never a real Traceback, and any other container logging the same text still crits.
REVIEW_PG_STMT_ECHO_RE = re.compile(r'STATEMENT:\s+INSERT INTO "core_system_log_systemlog"')


# Test-DB containers whose pre-migration statement echoes carry the literal
# "traceback" column name (see above). pr1078-test-pg emits byte-identical
# lines to ailaw-review-pg; any other container still crits on the same text.
STMT_ECHO_CONTAINERS = {"ailaw-review-pg", "pr1078-test-pg"}


def is_review_pg_stmt_echo(name, line):
    return name in STMT_ECHO_CONTAINERS and bool(REVIEW_PG_STMT_ECHO_RE.search(line))

# --- staging nightly-window fixture noise (2026-12-06 digest review) ---
# The nightly AiLaw test suite runs ~00:55-01:30 UTC against
# docker:ailaw-staging-postgres-1 and floods the DIGEST with Django fixture
# error signatures ("current transaction is aborted" x82, duplicate key
# core_tenants_tenant_schema_name_key x65, "deadlock detected" x4 on
# 2026-12-06). Mechanism CHOSEN (mirrors the review-pg SCOPED_MINOR_IGNORE
# precedent, deliberately): run_digest() prints the top-15 accumulated minor
# signatures sorted by count and has NO per-container quota, so merely
# "counting as minor" would still rank these signatures #1-#3 and evict real
# ones into the (+N more) bucket. They must therefore NOT accumulate at all
# inside the window — the same drop style as review-pg. WINDOW-SCOPED, not
# container-wide: outside 00:50-01:35 UTC the same patterns keep FULL normal
# behavior (crit still crits). The window is judged on the sweep's sample
# time (now) — matching the 16m logs window; a sweep straddling the window
# edge may suppress partially, acceptable for fixture noise. Because the
# sweep applies this only when classify() already said "minor", a fixture
# line embedding a real Traceback still crits even inside the window
# (CRIT-first intact), and other containers are never touched.
STAGING_NIGHTLY_CONTAINER = "ailaw-staging-postgres-1"
STAGING_NIGHTLY_IGNORE_RE = re.compile(
    r"current transaction is aborted"                          # fixture error cascade
    r"|duplicate key .*core_tenants_tenant_schema_name_key"    # fixture unique violation
    r"|\bdeadlock detected\b", re.I)
STAGING_WINDOW_START_MIN = 50   # 00:50 UTC
STAGING_WINDOW_END_MIN = 95     # 01:35 UTC


def in_staging_nightly_window(ts=None):
    t = time.gmtime(now() if ts is None else ts)
    m = t.tm_hour * 60 + t.tm_min
    return STAGING_WINDOW_START_MIN <= m <= STAGING_WINDOW_END_MIN


def is_staging_nightly_noise(name, line, ts=None):
    return (name == STAGING_NIGHTLY_CONTAINER
            and in_staging_nightly_window(ts)
            and bool(STAGING_NIGHTLY_IGNORE_RE.search(line)))


# --- pg statement-echo CONTINUATION fold (2026-12-06 digest review) ---
# The guard above drops the STATEMENT: prefix line, but postgres emits a
# multi-line statement as ONE log frame: embedded newlines surface as raw
# continuation lines (e.g. the app's message-field text
# 'raise ValueError("invalid page range [1, 99]...")' inside the INSERT),
# which classify as minor and pollute the digest (+20 more bucket).
# Mechanism CHOSEN — stateful fold around the dropped echo, NOT the tight
# stateless-regex alternative (drop r'raise ValueError\(' /
# r'RETURNING "core_system_log_systemlog"' on the two pg containers): the
# tight alternative would ALSO swallow a REAL app traceback's own
# 'raise ValueError(...)' body line on these containers, and a real
# traceback not inside a postgres echo must keep critting via its header.
# The fold marks only lines ADJACENT to a dropped STATEMENT echo:
#   forward  — raw continuation lines of the same multi-line statement,
#              until the next timestamp-prefixed postgres entry (capped);
#   backward — the DETAIL/HINT/CONTEXT/QUERY detail lines of the same error
#              event (they precede STATEMENT chronologically; the ERROR line
#              itself stops the walk and keeps its own classification).
# A traceback with no dropped echo before it is never marked, so an app
# traceback still crits. The set is rebuilt per container sweep (reset per
# container by construction). Both pg containers are listed so the fold
# machinery covers ailaw-review-pg AND ailaw-staging-postgres-1; the
# TRIGGER (a dropped STATEMENT prefix line) stays review-pg-scoped per the
# 2026-12-05 precedent — staging's in-window fixture noise is handled by
# the window rule above, and outside the window staging keeps full normal
# behavior.
PG_STMT_FOLD_CONTAINERS = {"ailaw-review-pg", "ailaw-staging-postgres-1", "pr1078-test-pg"}
PG_NEW_ENTRY_RE = re.compile(r"^\d{4}-\d{2}-\d{2} [\d:.]+")   # next log entry's prefix
PG_DETAIL_LINE_RE = re.compile(r"\b(DETAIL|HINT|CONTEXT|QUERY):\s")
STMT_FOLD_BACK_CAP = 20    # DETAIL/HINT/CONTEXT block of a single error event
STMT_FOLD_FWD_CAP = 200    # multi-line statement continuation cap


def pg_stmt_fold_indices(name, lines):
    """Indices of lines belonging to a dropped STATEMENT echo — empty unless
    the echo guard actually dropped a prefix line for this container."""
    drop = set()
    if name not in PG_STMT_FOLD_CONTAINERS:
        return drop
    for i, ln in enumerate(lines):
        if not is_review_pg_stmt_echo(name, ln):
            continue
        drop.add(i)
        j = i + 1   # forward: raw continuation lines of the multi-line statement
        while j < len(lines) and j - i <= STMT_FOLD_FWD_CAP \
                and not PG_NEW_ENTRY_RE.match(lines[j]):
            drop.add(j)
            j += 1
        j = i - 1   # backward: DETAIL/HINT/CONTEXT lines of the same error event
        while j >= 0 and i - j <= STMT_FOLD_BACK_CAP \
                and PG_DETAIL_LINE_RE.search(lines[j]):
            drop.add(j)
            j -= 1
    return drop

# assi-box tool-error routing (owner decision 2026-12): the LLM agent inside
# assi-box fails its OWN exploratory shell/python commands ~2-5/day and always
# self-recovers — those lines (which embed Tracebacks) must NOT alert. They are
# aggregated into state['agent_review_queue'] and reviewed periodically by
# agent_log_reviewer.py (LLM verdict; prints only real issues). OTHER
# containers' Tracebacks keep full crit behavior, and an assi-box Traceback NOT
# inside a tool_executor warning keeps normal crit behavior too.
AGENT_ERR_RE = re.compile(r"agent\.tool_executor.*returned error", re.I)
AGENT_QUEUE_CAP = 200
AGENT_FLOOD_THRESHOLD = 40   # >this many arrivals in 1h (or queue at cap) = flood crit

JOURNAL_UNITS = ["newsfeeder.service", "docker.service", "ssh.service"]


def now(): return time.time()


def load_state_raw():
    with open(STATE_FILE) as f:
        return json.load(f)          # raises FileNotFoundError / JSONDecodeError


def load_state():
    try:
        return load_state_raw()
    except FileNotFoundError:
        return {}                    # first run — no state yet, normal
    except Exception as ex:
        # corrupt/unreadable state: quarantine + say so ONCE. A silent {}
        # here would invisibly wipe agent_review_queue, cooldowns and the
        # wedge latch (and _save_state's "never silently drop" fallback is
        # blind to reads that already failed at load time).
        try:
            os.replace(STATE_FILE, STATE_FILE + ".corrupt")
        except OSError:
            pass
        print(f"[log_sentinel] load_state: state file unreadable ({ex!r}); "
              f"quarantined to {STATE_FILE}.corrupt — starting fresh",
              file=sys.stderr)
        return {}


def save_state(st):
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f, ensure_ascii=False)
    os.replace(tmp, STATE_FILE)


def normalize(line):
    s = re.sub(r"\d{4}-\d{2}-\d{2}[T ][\d:.]+(Z|[+-]\d{2}:?\d{2})?", "", line)
    s = re.sub(r"\d+\.\d+\.\d+\.\d+(:\d+)?", "IP", s)
    s = re.sub(r"\b[0-9a-f]{8,}\b", "HEX", s)          # hex ids / uuids -> dedupable
    s = re.sub(r"\d+", "N", s)
    return s.strip()[:160]


def classify(line):
    if CRIT_RE.search(line):
        return "crit"
    if IGNORE_RE.search(line):
        return None
    if MINOR_RE.search(line):
        return "minor"
    return None


# --- stale-window watermark (2026-12-06): counts/escalations must be driven by
# NEW matches only. The sweep re-reads the same 16m window every 15m tick, so
# every old line re-matched each tick and inflated the signature's cumulative
# count until "escalate when count doubled" re-fired on old news (observed:
# x3 burst -> 'x6 (escalating — count doubled)' hours later, zero new events).
# Mechanism: the docker sweep runs `docker logs -t` and a per-source watermark
# state['last_line_ts'][source] records the newest docker stamp already
# processed. -t stamps only the FIRST line of each frame, so a forward pass
# propagates each frame's stamp to its unstamped continuation lines (Traceback
# bodies, pg DETAIL blocks) until the next stamp — without propagation those
# lines would fall back to "untimestamped" and be re-recorded/re-digested
# every tick, the exact bug class this fixes. The watermark is derived from
# DOCKER stamps ONLY: a date-like token inside the log body (pg/assi-box app
# stamps, message text) must never become one — a past date would drop the
# line forever, a future date would poison the watermark, trip the now()+300
# reset every tick and re-count the whole window on every sweep. A line whose
# (frame or inherited) stamp is <= the watermark was already processed by an
# earlier sweep and never reaches record(); the watermark advances to the
# newest DOCKER stamp SEEN even for dropped/ignored lines; a watermark in the
# future (host clock jumped back) resets so the sweep can never go blind.
# KNOWN GAP (inherent to stamp-based dedup): a backward clock step < 300s does
# NOT trip the reset, so lines stamped <= wm during the step are dropped for
# the step's duration (at most one ~16m window); a step > 5 min trips the
# reset and costs one full-window re-count (a seed tick — see record's
# bump_new below).
DOCKER_TS_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2}T[\d:.]+(?:Z|[+-]\d{2}:?\d{2})?)(?=\s|$)")


def parse_docker_ts(line):
    """Epoch seconds of the line's `docker logs -t` RFC3339 stamp, else None.
    DOCKER stamps ONLY — deliberately no app-stamp fallback (see above)."""
    m = DOCKER_TS_RE.match(line)
    if not m:
        return None
    s = re.sub(r"(\.\d{6})\d+", r"\1", m.group(1))  # fromisoformat caps at 6 frac digits
    try:
        from datetime import datetime, timezone as tz
        t = datetime.fromisoformat(s.replace("Z", "+00:00"))
        if t.tzinfo is None:
            t = t.replace(tzinfo=tz.utc)   # naive stamps are UTC (missed-cron rule)
        return t.timestamp()
    except ValueError:
        return None


def strip_docker_ts(line):
    """Display/ingest form: drop the `docker logs -t` stamp and exactly ONE
    space, restoring the byte-identical pre-(-t) line for alert/digest text,
    agent-queue dedup keys and every downstream regex. (lstrip would also eat
    the app line's OWN leading spaces and silently change signatures.)"""
    m = DOCKER_TS_RE.match(line)
    if not m:
        return line
    rest = line[m.end():]
    return rest[1:] if rest.startswith(" ") else rest


def run(cmd, timeout=60):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                          errors="replace")   # never crash on non-UTF-8 container output


class Sentinel:
    def __init__(self):
        self.st = load_state()
        self.first_run = not self.st.get("initialized")   # explicit flag, NOT sigs-emptiness
        self.sigs = self.st.setdefault("sigs", {})
        self.restarts = self.st.setdefault("restarts", {})
        self.st.setdefault("consec_fails", 0)
        self.fails = 0          # sources that failed this tick
        self.total = 0          # all source checks this tick
        self.crit_out = []      # lines to print now
        pc = self.st.get("pending_crit")
        if pc:                  # crits recorded before a mid-sweep kill — re-emit, don't lose
            self.crit_out.extend(pc)
            self.st["pending_crit"] = []
        self.src_crit_budget = {}  # per-source crit cap against dedup-bypass spam
        self.tick_new = {}     # per-sig NEW matches this tick — escalation honesty
        self.last_line_ts = self.st.setdefault("last_line_ts", {})  # per-source watermark
        self.agent_q = list(self.st.get("agent_review_queue") or [])  # assi-box tool errors (in-memory VIEW)
        self.pending_agent_adds = []  # new queue entries this tick — merged into the DISK queue at save
        self.digest_accum = self.st.setdefault("digest", {})  # minor sigs pending digest

    # --- assi-box agent tool-error queue (never alerts directly — see AGENT_ERR_RE)
    def queue_agent_error(self, line):
        # head+tail cap: a bare [:300] prefix cap merges two DIFFERENT errors
        # sharing a long prefix AND cuts off the exception text at the END of
        # the line — keep head + tail instead (total still <= 300 chars). The
        # capped line stays the dedup key.
        ln = line.strip()
        if len(ln) > 300:
            ln = ln[:200] + " ... " + ln[-90:]
        # arrivals: EVERY call counts (dedup hit or new) — a stuck loop repeats
        # one identical line, so queue ENTRIES stay flat while arrivals explode.
        arr = self.st.setdefault("agent_arrivals", [])
        arr.append(now())
        self.st["agent_arrivals"] = [t for t in arr if t > now() - 3600]  # trailing hour only
        for e in self.agent_q:      # repeat inside the log window: keep first-seen ts
            if e.get("line") == ln:
                e["count"] = e.get("count", 1) + 1   # recurrence — the reviewer sees it
                e["last_ts"] = now()                 # most recent occurrence
                return
        entry = {"ts": now(), "src": "assi-box", "line": ln, "count": 1}
        self.pending_agent_adds.append(entry)
        self.agent_q.append(entry)   # in-memory view only — same-tick dedup hits see it

    def _save_state(self):
        # agent_review_queue is DISK-WINS: agent_log_reviewer.py clears the
        # queue on disk mid-tick; writing our stale in-memory copy back would
        # resurrect cleared entries (queue never drains -> false flood crit
        # hourly). Every save reloads the DISK queue and merges only this
        # tick's pending additions (dedup by ts+line, cap drop-oldest).
        try:
            disk = load_state_raw()   # raising read — see the fallback below
        except Exception as ex:
            # never silently drop prior entries on a read/parse error — fall
            # back to the in-memory queue + pending adds and say so once
            print(f"[log_sentinel] _save_state: state read failed ({ex!r}); "
                  f"falling back to in-memory agent queue", file=sys.stderr)
            disk = {"agent_review_queue": list(self.agent_q)}
        merged = list(disk.get("agent_review_queue") or [])
        # carry this tick's recurrence bumps (count/last_ts from dedup hits in
        # queue_agent_error) into the disk entries — the disk-wins rebuild
        # alone would reset every count to 1 and the reviewer would see
        # count=1 forever
        try:
            inmem = {(e.get("ts"), e.get("line")): e for e in self.agent_q}
            for e in merged:
                k = (e.get("ts"), e.get("line"))
                m = inmem.get(k)
                if m and (m.get("count", 1) > e.get("count", 1)
                          or (m.get("last_ts") or 0) > (e.get("last_ts") or 0)):
                    e["count"] = max(e.get("count", 1), m.get("count", 1))
                    e["last_ts"] = max(e.get("last_ts") or 0, m.get("last_ts") or 0)
            seen = {(e.get("ts"), e.get("line")) for e in merged}
            for e in self.pending_agent_adds:
                k = (e.get("ts"), e.get("line"))
                if k not in seen:
                    merged.append(e)
                    seen.add(k)
        except Exception as ex:
            # malformed disk queue must never break the crit path after
            # crit_out.append (pending_crit invariant) — fall back to
            # in-memory queue + pending adds
            print(f"[log_sentinel] _save_state: agent queue merge failed ({ex!r}); "
                  f"falling back to in-memory agent queue", file=sys.stderr)
            merged = list(self.agent_q) + [e for e in self.pending_agent_adds
                                           if (e.get("ts"), e.get("line")) not in
                                           {(x.get("ts"), x.get("line")) for x in self.agent_q}]
        if len(merged) > AGENT_QUEUE_CAP:
            del merged[:len(merged) - AGENT_QUEUE_CAP]   # drop oldest
        self.st["agent_review_queue"] = merged
        self.agent_q = merged
        self.pending_agent_adds = []   # persisted — don't re-add on the next save
        save_state(self.st)

    def agent_flood_valve(self):
        # silent-outage valve: if assi-box degrades (every tool call failing),
        # the queue fills silently and entries evict past the cap with NO alert
        # for up to an hour of ticks. A flood must surface as a crit — through
        # the normal record() path (budget/dedup/pending_crit all apply), at
        # most once per hour (latch) so a sustained flood doesn't spam.
        # Counts ARRIVALS (every queue_agent_error call), not queue entries: a
        # stuck loop repeating one identical line only ever makes ONE entry.
        cutoff = now() - 3600
        arrivals = sum(1 for t in self.st.get("agent_arrivals", []) if t > cutoff)
        # cap check reads the DISK queue length: a reviewer clear after the
        # baseline save leaves a stale full in-memory view that would fire a
        # spurious cap crit
        try:
            disk_qlen = len(load_state().get("agent_review_queue") or [])
        except Exception:
            disk_qlen = len(self.agent_q)   # read failed — in-memory is the best estimate
        distinct = sum(1 for e in self.agent_q if e.get("ts", 0) > cutoff)
        if arrivals <= AGENT_FLOOD_THRESHOLD and disk_qlen < AGENT_QUEUE_CAP:
            return
        latch = self.st.get("agent_flood_crit_at") or 0
        if now() - latch < 3600:
            return
        n_out = len(self.crit_out)
        self.record("docker:assi-box", "crit",
                    f"assi-box agent error flood: {arrivals} arrivals/{distinct} distinct "
                    f"in the last hour (queue {disk_qlen}/{AGENT_QUEUE_CAP}) "
                    f"— agent may be stuck/degraded")
        # latch only if the crit was actually EMITTED (crit_out grew): if
        # record() suppressed it (dedup cooldown, crit budget, first-run
        # seed), re-try next tick instead of latching the valve silent 1h
        if len(self.crit_out) > n_out:
            self.st["agent_flood_crit_at"] = now()

    # --- dedup decision. CRIT: cooldown + escalation -> immediate print.
    #     MINOR: never printed, always accumulated for the digest.
    # bump_new=False — seed/reset tick (first sweep of a source, or right
    #             after a future-stamp reset): the whole 16m window
    #             legitimately enters the counts, but it is NOT new news —
    #             without this, a deploy or a clock reset could fire a
    #             one-off false "count doubled" escalation on pre-existing
    #             lines. The tick_new>0 escalation guard only has teeth if
    #             these ticks leave tick_new at 0.
    def record(self, source, severity, line, bump_new=True):
        sig = hashlib.sha1((source + normalize(line)).encode()).hexdigest()[:16]
        e = self.sigs.get(sig) or {"count": 0, "first": now(), "last_alert": 0, "sev": severity}
        prev_alert_count = e.get("alerted_at_count", 0)
        e["count"] += 1
        if bump_new:
            self.tick_new[sig] = self.tick_new.get(sig, 0) + 1
        e["last"] = now()
        e["sev"] = severity

        if severity == "minor":
            if self.first_run:
                e["last_alert"] = now()          # seed quietly
                e["alerted_at_count"] = e["count"]
            else:
                acc = self.digest_accum.get(sig)
                self.digest_accum[sig] = {"source": source, "line": line.strip()[:200],
                                          "count": (acc["count"] if acc else 0) + 1,
                                          "first": acc["first"] if acc else e["first"]}
            self.sigs[sig] = e
            return

        # --- crit path ---
        out = None
        if not self.first_run:
            budget = self.src_crit_budget.get(source, 0)
            if budget >= 3:
                # budget-dropped crits are NEVER lost: count + land in the digest
                self.sigs[sig] = e
                acc = self.digest_accum.get(f"crit-budget:{sig}")
                self.digest_accum[f"crit-budget:{sig}"] = {
                    "source": f"crit-overflow {source}", "line": line.strip()[:200],
                    "count": (acc["count"] if acc else 0) + 1,
                    "first": acc["first"] if acc else e["first"]}
                return
            cooled = now() - e["last_alert"] > COOLDOWN_H * 3600
            # DOUBLING is computed on GENUINE counts only: counts grow solely
            # via sweep-recorded matches, and the escalation additionally
            # requires the CURRENT tick to have added genuinely-new matches
            # for THIS sig (seed/reset ticks bump count but NOT tick_new).
            # A re-read of old lines can never re-fire "count doubled" again.
            doubled = (e["count"] >= max(2, prev_alert_count * 2)
                       and self.tick_new.get(sig, 0) > 0)
            if cooled or (doubled and now() - e["last_alert"] > 3600):
                mark = "🔴"
                rep = f"{mark} **{source}** ×{e['count']}"
                if e["last_alert"] and doubled:
                    # cumulative ×N is fine to show; the doubling behind it is genuine
                    rep += f" (escalating — count doubled, +{self.tick_new.get(sig, 0)} new)"
                rep += f"\n`{line.strip()[:220]}`"
                out = rep
                self.src_crit_budget[source] = budget + 1
        if out:
            e["last_alert"] = now()
            e["alerted_at_count"] = e["count"]
            self.crit_out.append(out)
            self.st["pending_crit"] = list(self.crit_out)   # a kill after this must not lose it
            self._save_state()
        elif self.first_run:
            e["last_alert"] = now()              # seed quietly
            e["alerted_at_count"] = e["count"]
        self.sigs[sig] = e

    def tick_ok(self):
        self.total += 1

    def tick_fail(self):
        self.total += 1
        self.fails += 1

    # ---------- sources ----------
    def check_docker(self):
        self.tick_new = {}   # per-sig NEW-match counts live for exactly one tick — reset HERE
        try:
            ps = run(["docker", "ps", "--format", "{{.Names}}"])
            if ps.returncode != 0:
                raise RuntimeError(ps.stderr.strip()[:120])
            names = [n for n in ps.stdout.splitlines() if n.strip()]
            since = f"{WINDOW_MIN}m"
            ids = run(["docker", "ps", "-q"]).stdout.split()
            insp = run(["docker", "inspect", "-f", "{{.Name}}|{{.RestartCount}}"] + ids)
            cur = {}
            for ln in insp.stdout.splitlines():
                name, cnt = ln.strip().lstrip("/").split("|")
                cur[name] = int(cnt)
            # restart deltas (skip first-run baseline)
            if not self.first_run:
                for name, cnt in cur.items():
                    prev = self.restarts.get(name, cnt)
                    if cnt > prev:
                        self.record("docker", "crit",
                                    f"container {name} restarted {cnt - prev} time(s) (total {cnt})")
            self.restarts.clear()
            self.restarts.update(cur)
            if not self.first_run:
                for name in set(self.st.get("last_running", [])) - set(cur):
                    # own source per container — a shared 'docker' source would let the
                    # 3-alert budget swallow restart alerts (and even the wedge crit)
                    self.record(f"docker-exit:{name}", "minor",
                                f"container {name} is no longer running (exited, no restart policy)")
            self.st["last_running"] = list(cur)
            self.st["pending_crit"] = list(self.crit_out)   # survive mid-sweep kill
            self._save_state()   # persist baseline BEFORE the slow log sweep (timeout-safe)
            t0 = now()
            timeouts = 0
            tmo = 25
            # wedge latch: abandoned docker-logs streams leak in dockerd and made it
            # daemon-wide wedged once — skip the log sweep while latched, but probe
            # a canary each tick to unlatch early once the daemon recovered
            if self.st.get("docker_logs_wedged_at") and \
                    now() - self.st["docker_logs_wedged_at"] < 4 * 3600:
                canary = None
                try:
                    canary = run(["docker", "logs", "--tail", "1",
                                  names[0] if names else "latch-probe"], timeout=5)
                except Exception:
                    canary = None
                if canary is not None and canary.returncode == 0:
                    self.st["docker_logs_wedged_at"] = 0   # recovered — unlatch, sweep normally
                else:
                    self.record("sentinel", "minor",
                                "docker logs sweep skipped — wedge latch active (dockerd log subsystem)")
                    return
            self.st["docker_logs_wedged_at"] = 0
            processed = 0
            for name in names:
                processed += 1
                if now() - t0 > 150:   # aggregate sweep deadline — never blow the job timeout
                    self.record("sentinel", "minor",
                                f"logs sweep deadline hit — {processed - 1}/{len(names)} containers "
                                f"scanned, remaining skipped this tick")
                    break
                try:
                    lg = run(["docker", "logs", "-t", "--since", since,
                              "--tail", "2000", name], timeout=tmo)
                except subprocess.TimeoutExpired as e:
                    timeouts += 1
                    if timeouts > 3:
                        # daemon-level wedge: repeated abandoned log streams LEAK in dockerd
                        # and make it worse — latch + stop hitting it, say so once
                        self.st["docker_logs_wedged_at"] = now()
                        self.record("docker", "crit",
                                    "docker logs hangs on >3 containers — dockerd log subsystem is "
                                    "wedged; skipping remaining log reads for 4h "
                                    "(fix: sudo systemctl restart docker)")
                        break
                    tmo = 8   # after the first hang: fail fast on subsequent containers
                    # one hung container must not abort the whole sweep
                    # report the ACTUAL expired timeout for THIS container
                    # (first hang is 25s; e.timeout carries it — tmo above is
                    # already the fail-fast value for the NEXT container)
                    self.record(f"docker:{name}", "crit",
                                f"docker logs hangs on container {name} (timed out "
                                f"{getattr(e, 'timeout', tmo)}s even for --tail) — "
                                f"container stdio wedged; restart usually fixes")
                    # salvage whatever output arrived before the kill — the
                    # SAME filter+watermark helper as the normal sweep path,
                    # or a wedged container's salvaged tail would re-record
                    # every tick (and the watermark would never advance)
                    if e.stdout or e.stderr:
                        self.sweep_lines(name, ((e.stdout or b"") + (e.stderr or b"")).decode(
                                "utf-8", errors="replace").splitlines())
                    continue
                except Exception as e2:
                    self.record(f"docker:{name}", "minor",
                                f"docker logs failed on {name}: {type(e2).__name__}")
                    continue
                self.sweep_lines(name, (lg.stdout + lg.stderr).splitlines())
            self.tick_ok()
        except Exception as e:
            self.tick_fail()
            self.record("docker", "crit", f"sentinel could not inspect docker: {type(e).__name__} {e}")

    # --- stale-window sweep (2026-12-06): filter + record + watermark advance
    # for ONE container's log lines. Shared by the normal sweep path AND the
    # TimeoutExpired salvage path (see above). Ingest rule: the -t stamp is
    # stripped HERE, right after stamp extraction, so EVERY downstream regex
    # (classify/IGNORE, SCOPED_MINOR_IGNORE, is_review_pg_stmt_echo,
    # AGENT_ERR_RE, staging noise, pg fold) sees the exact pre-(-t) line
    # format — no regex had to be taught the prefix.
    def sweep_lines(self, name, lines):
        src = f"docker:{name}"
        prev_wm = self.last_line_ts.get(src, 0)
        reset = prev_wm > now() + 300   # future stamp: clock jumped back — re-open the window
        wm = 0 if reset else prev_wm
        # seed/reset tick (first sweep per source, or the reset above): the
        # whole window is legitimately counted but is NOT new news — record()
        # must not bump tick_new, or a deploy/reset could fire a one-off
        # false "count doubled" escalation (see record's bump_new).
        bump_new = wm != 0
        # forward pass: `docker logs -t` stamps only the FIRST line of each
        # frame; propagate each frame's docker stamp to the unstamped
        # continuation lines that follow it, until the next stamp. A
        # Traceback body can then neither fall back to "untimestamped ->
        # re-recorded every tick" nor pick up a bogus date-like token from
        # the log body as its watermark stamp.
        disp = []   # pre-(-t) line format, byte-identical ingest for everything downstream
        eff = []    # per-line effective stamp: the frame's docker stamp, or inherited
        newest = 0  # watermark advances ONLY on real docker stamps
        cur = None
        for ln in lines:
            ts = parse_docker_ts(ln)
            if ts is not None:
                cur = ts
                if ts > newest:
                    newest = ts
            eff.append(cur)
            disp.append(strip_docker_ts(ln))
        fold = pg_stmt_fold_indices(name, disp)   # empty unless a stmt echo was dropped
        matched = 0
        for i in range(len(lines) - 1, -1, -1):  # newest FIRST: a flood can't push crits out of the cap
            if matched >= MAX_LINES_PER_SRC:
                break
            d = disp[i]
            ets = eff[i]
            if ets is not None and ets <= wm:
                continue   # seen in an earlier sweep (incl. frame continuations) — never re-recorded
            if i in fold:
                continue   # belongs to an already-dropped statement echo (continuation fold)
            if is_review_pg_stmt_echo(name, d):
                continue   # column-name "traceback" in a stmt echo, not a real Traceback
            sev = classify(d)
            if name == "assi-box" and AGENT_ERR_RE.search(d):
                self.queue_agent_error(d)   # agent self-friction -> review queue, not alert
                continue
            if sev == "minor" and name in SCOPED_MINOR_IGNORE \
                    and SCOPED_MINOR_IGNORE[name].search(d):
                continue   # Dor-approved per-container noise decision
            if sev == "minor" and is_staging_nightly_noise(name, d):
                continue   # nightly-suite fixture noise, 00:50-01:35 UTC window only
            if sev:
                self.record(src, sev, d, bump_new=bump_new)
                matched += 1
        if newest:
            self.last_line_ts[src] = max(wm, newest)

    def check_crons(self):
        try:
            with open(os.path.expanduser("~/.hermes/cron/jobs.json")) as f:
                jobs = json.load(f)
            jobs = jobs if isinstance(jobs, list) else jobs.get("jobs", [])
            t = now()
            for j in jobs:
                if not j.get("enabled") or j.get("state") == "paused":
                    continue
                name = j.get("name") or j.get("id")
                if j.get("last_delivery_error"):
                    self.record("cron", "minor", f"job {name}: delivery error: {str(j['last_delivery_error'])[:150]}")
                ls = j.get("last_status")
                if ls and ls != "ok":
                    sev = "crit" if (j.get("failure_streak") or 0) >= 2 else "minor"
                    err = str(j.get("last_error") or ls)[:150]
                    self.record("cron", sev, f"job {name}: last_status={ls}: {err}")
                nxt = j.get("next_run_at")
                if nxt:
                    try:
                        from datetime import datetime, timezone as tz
                        nt = datetime.fromisoformat(nxt.replace("Z", "+00:00"))
                        if nt.tzinfo is None:
                            nt = nt.replace(tzinfo=tz.utc)   # naive strings are UTC
                        if t - nt.timestamp() > MISSED_CRON_MIN * 60:
                            self.record("cron", "crit", f"job {name}: missed schedule — next_run was {int((t - nt.timestamp()) / 60)} min ago, never ran")
                    except ValueError:
                        self.record("cron", "minor", f"job {name}: unparseable next_run_at {str(nxt)[:40]}")
            self.tick_ok()
        except Exception as e:
            self.tick_fail()
            self.record("cron", "crit", f"sentinel could not read jobs.json: {type(e).__name__} {e}")

    def check_journal(self):
        # kernel ring: memcg OOM kills surface here when the app doesn't log them
        for kargs, ksrc in ((["-k"], "journal:kernel"),
                            ([], None)):
            try:
                args = ["journalctl"] + kargs + ["-p", "err", "--since",
                        f"-{WINDOW_MIN} min", "--no-pager", "-o", "cat",
                        "-n", str(MAX_LINES_PER_SRC)]
                if ksrc is None:   # per-unit loop
                    for unit in JOURNAL_UNITS:
                        self._one_journal(unit, args + ["-u", unit])
                else:
                    self._one_journal(ksrc, args)
            except Exception as e:
                self.tick_fail()
                self.record("sentinel", "minor",
                            f"sentinel could not read journal: {type(e).__name__} {e}")

    def _one_journal(self, src, args):
        try:
            r = run(args, timeout=60)
            if r.returncode != 0:
                raise RuntimeError(r.stderr.strip()[:120])
            for ln in r.stdout.splitlines()[-MAX_LINES_PER_SRC:]:
                if UNIT_IGNORE_RE.search(ln):
                    continue
                sev = classify(ln)
                if sev:
                    self.record(f"journal:{src}" if not src.startswith("journal:")
                                else src, sev, ln)
            self.tick_ok()
        except Exception as e:
            self.tick_fail()
            self.record(f"journal:{src}", "minor",
                        f"sentinel could not read journal: {type(e).__name__} {e}")

    # ---------- modes ----------
    def run_check(self):
        self.check_docker()
        self.check_crons()
        self.check_journal()
        self.agent_flood_valve()   # per-tick flood check (latch limits it to 1 crit/hour)
        st = self.st
        if self.fails == self.total and self.total > 0:
            st["consec_fails"] = st.get("consec_fails", 0) + 1
            if st["consec_fails"] >= 3 and not st.get("broken_alerted"):
                print("🔴 log-sentinel: all sources failing 3 ticks in a row — the watcher itself is broken")
                st["broken_alerted"] = True
        else:
            st["consec_fails"] = 0
            st["broken_alerted"] = False
        st["last_check"] = now()
        if self.crit_out:
            shown = self.crit_out[:10]
            msg = "log-sentinel 🔎\n\n" + "\n\n".join(shown)
            if len(self.crit_out) > 10:
                extra = self.crit_out[10:]
                msg += f"\n\n(+{len(extra)} more critical alerts suppressed — full text in the daily digest)"
                ov = self.digest_accum.setdefault(
                    "crit-overflow", {"source": "crit-overflow", "line": "", "count": 0, "first": now()})
                ov["count"] += len(extra)
                for al in extra[:30]:   # keep content: cooldown means these never re-print
                    ov["line"] = (ov["line"] + "\n• " + al.splitlines()[0][:140]).strip()[:700]
            print(msg)
        self.st["pending_crit"] = []   # delivered — don't re-emit next tick
        st["initialized"] = True
        self._save_state()

    def run_digest(self):
        # prune stale sigs weekly-ish (keeps state file from growing forever)
        cutoff = now() - 14 * 86400
        self.st["sigs"] = {k: v for k, v in self.sigs.items() if v.get("last", 0) > cutoff}
        acc = self.st.get("digest", {})
        if acc:
            lines = []
            for e in sorted(acc.values(), key=lambda x: -x["count"])[:15]:
                lines.append(f"🟡 {e['source']} ×{e['count']}\n`{e['line']}`")
            shown = "\n\n".join(lines)
            if len(acc) > 15:
                shown += f"\n\n(+{len(acc) - 15} more minor signatures)"
            print("log-sentinel דוח יומי 🔎\n\n" + shown)
            self.st["digest"] = {}
        self.st["last_digest"] = now()
        self._save_state()


def hold_run_lock():
    """One run at a time. Two overlapping runs (a slow tick, a manual run)
    would each load the same state, and the last to save would undo the
    other's cooldowns and pending crits. The lock is held until exit."""
    lock = open(STATE_FILE + ".lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("log-sentinel: another run is still going — this one steps aside",
              file=sys.stderr)
        sys.exit(0)   # nothing on stdout: cron stays silent
    return lock


if __name__ == "__main__":
    _run_lock = hold_run_lock()
    s = Sentinel()
    (s.run_digest if MODE == "digest" else s.run_check)()
