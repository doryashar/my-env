#!/usr/bin/env python3
"""log-sentinel — recurrent error watcher for OCI: docker containers, Hermes cron
jobs, systemd units. no_agent cron job; empty stdout = silence.

Modes: check (every 15 min — prints CRITICAL alerts) | digest (daily 09:00 —
prints accumulated MINOR errors).

Dedup: signature = sha1(source + normalized message). Same signature stays
silent for COOLDOWN_H hours unless its count doubles (escalation line).
First run seeds silently (records existing errors, alerts nothing).
"""
import hashlib, json, os, re, subprocess, sys, time

MODE = "digest" if sys.argv[1:2] == ["digest"] else "check"
STATE_FILE = os.path.expanduser("~/.hermes/cron/log-sentinel-state.json")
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
    r"|maximum authentication attempts exceeded", re.I)   # ssh scanner noise

# Per-container minor-noise suppression (Dor-approved noise decisions).
# Applied ONLY to classify()==minor results — CRIT always wins first (a sloppy
# scoped pattern must never silence a Traceback on that container).
SCOPED_MINOR_IGNORE = {
    "ailaw-review-pg": re.compile(       # GLM review-pipeline test DB (2026-12-04)
        r"relation \"core_[a-z_]+\" does not exist"          # queried pre-migration
        r"|current transaction is aborted"                    # cascade of the above
        r"|database \"(test_)?gate\" already exists"           # pipeline create/drop cycle
        r"|storage\.ensure_bucket_failed", re.I),
}

JOURNAL_UNITS = ["newsfeeder.service", "docker.service", "ssh.service"]


def now(): return time.time()


def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except Exception:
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
        self.digest_accum = self.st.setdefault("digest", {})  # minor sigs pending digest

    # --- dedup decision. CRIT: cooldown + escalation -> immediate print.
    #     MINOR: never printed, always accumulated for the digest.
    def record(self, source, severity, line):
        sig = hashlib.sha1((source + normalize(line)).encode()).hexdigest()[:16]
        e = self.sigs.get(sig) or {"count": 0, "first": now(), "last_alert": 0, "sev": severity}
        prev_alert_count = e.get("alerted_at_count", 0)
        e["count"] += 1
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
            doubled = e["count"] >= max(2, prev_alert_count * 2)
            if cooled or (doubled and now() - e["last_alert"] > 3600):
                mark = "🔴"
                rep = f"{mark} **{source}** ×{e['count']}"
                if e["last_alert"] and doubled:
                    rep += " (escalating — count doubled)"
                rep += f"\n`{line.strip()[:220]}`"
                out = rep
                self.src_crit_budget[source] = budget + 1
        if out:
            e["last_alert"] = now()
            e["alerted_at_count"] = e["count"]
            self.crit_out.append(out)
            self.st["pending_crit"] = list(self.crit_out)   # a kill after this must not lose it
            save_state(self.st)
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
            save_state(self.st)   # persist baseline BEFORE the slow log sweep (timeout-safe)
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
                    lg = run(["docker", "logs", "--since", since, "--tail", "2000", name],
                             timeout=tmo)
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
                    self.record(f"docker:{name}", "crit",
                                f"docker logs hangs on container {name} (timed out {tmo}s even for --tail) — "
                                f"container stdio wedged; restart usually fixes")
                    # salvage whatever output arrived before the kill
                    if e.stdout or e.stderr:
                        for ln in ((e.stdout or b"") + (e.stderr or b"")).decode(
                                "utf-8", errors="replace").splitlines()[-MAX_LINES_PER_SRC:]:
                            sev = classify(ln)
                            if sev:
                                self.record(f"docker:{name}", sev, ln)
                    continue
                except Exception as e2:
                    self.record(f"docker:{name}", "minor",
                                f"docker logs failed on {name}: {type(e2).__name__}")
                    continue
                lines = (lg.stdout + lg.stderr).splitlines()
                matched = 0
                for ln in reversed(lines):   # newest FIRST: a flood can't push crits out of the cap
                    if matched >= MAX_LINES_PER_SRC:
                        break
                    sev = classify(ln)
                    if sev == "minor" and name in SCOPED_MINOR_IGNORE \
                            and SCOPED_MINOR_IGNORE[name].search(ln):
                        continue   # Dor-approved per-container noise decision
                    if sev:
                        self.record(f"docker:{name}", sev, ln)
                        matched += 1
            self.tick_ok()
        except Exception as e:
            self.tick_fail()
            self.record("docker", "crit", f"sentinel could not inspect docker: {type(e).__name__} {e}")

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
        save_state(st)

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
        save_state(self.st)


if __name__ == "__main__":
    s = Sentinel()
    (s.run_digest if MODE == "digest" else s.run_check)()
