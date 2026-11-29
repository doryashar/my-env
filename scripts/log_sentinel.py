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

CRIT_RE = re.compile(r"Traceback|FATAL|panic|OOM|out of memory|Killed|level=fatal|exited prematurely", re.I)
MINOR_RE = re.compile(r"level=error|ERROR|\berror\b|failed|exception", re.I)
# noise never worth reporting (verified harmless)
IGNORE_RE = re.compile(
    r"no such file or directory.*nginx\.tmp"      # caddy/nginx tmp races
    r"|client.*reset by peer.*reading header"     # internet scanner noise on caddy
    r"|TLS handshake error.*no application protocol"  # scanners probing caddy
    r"|http: TLS handshake error", re.I)
UNIT_IGNORE_RE = re.compile(r"session \d+ opened|pam_unix", re.I)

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
    s = re.sub(r"\d+", "N", s)
    return s.strip()[:160]


def classify(line):
    if IGNORE_RE.search(line):
        return None
    if CRIT_RE.search(line):
        return "crit"
    if MINOR_RE.search(line):
        return "minor"
    return None


def run(cmd, timeout=60):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


class Sentinel:
    def __init__(self):
        self.st = load_state()
        self.first_run = not self.st.get("sigs")
        self.sigs = self.st.setdefault("sigs", {})
        self.restarts = self.st.setdefault("restarts", {})
        self.st.setdefault("consec_fails", 0)
        self.fails = 0          # sources that failed this tick
        self.sources = 0
        self.crit_out = []      # lines to print now
        self.digest_accum = self.st.setdefault("digest", {})  # minor sigs pending digest

    # --- dedup decision: return alert text or None ---
    def record(self, source, severity, line):
        sig = hashlib.sha1((source + normalize(line)).encode()).hexdigest()[:16]
        e = self.sigs.get(sig) or {"count": 0, "first": now(), "last_alert": 0, "sev": severity}
        prev_alert_count = e.get("alerted_at_count", 0)
        e["count"] += 1
        e["last"] = now()
        e["sev"] = severity
        out = None
        if not self.first_run:
            cooled = now() - e["last_alert"] > COOLDOWN_H * 3600
            doubled = e["count"] >= max(2, prev_alert_count * 2)
            if cooled or (doubled and now() - e["last_alert"] > 3600):
                mark = "🔴" if severity == "crit" else "🟡"
                rep = f"{mark} **{source}** ×{e['count']}"
                if e["last_alert"]:
                    rep += " (escalating — count doubled)"
                rep += f"\n`{line.strip()[:220]}`"
                out = rep
        if out:
            e["last_alert"] = now()
            e["alerted_at_count"] = e["count"]
            if severity == "crit":
                self.crit_out.append(out)
        else:
            if self.first_run:
                # seed quietly: backlog stays silent for one cooldown period
                e["last_alert"] = now()
                e["alerted_at_count"] = e["count"]
            # pending for digest if never alerted and it's minor
            elif severity == "minor" and not e["last_alert"]:
                self.digest_accum[sig] = {"source": source, "line": line.strip()[:200],
                                          "count": e["count"], "first": e["first"]}
        self.sigs[sig] = e

    def tick_ok(self):
        self.sources += 1

    def tick_fail(self):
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
            for name in names:
                lg = run(["docker", "logs", "--since", since, "--tail", "2000", name], timeout=90)
                lines = (lg.stdout + lg.stderr).splitlines()[:MAX_LINES_PER_SRC]
                for ln in lines:
                    sev = classify(ln)
                    if sev:
                        self.record(f"docker:{name}", sev, ln)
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
                        from datetime import datetime
                        nt = datetime.fromisoformat(nxt).timestamp()
                        if t - nt > MISSED_CRON_MIN * 60:
                            self.record("cron", "crit", f"job {name}: missed schedule — next_run was {int((t - nt) / 60)} min ago, never ran")
                    except Exception:
                        pass
            self.tick_ok()
        except Exception as e:
            self.tick_fail()
            self.record("cron", "crit", f"sentinel could not read jobs.json: {type(e).__name__} {e}")

    def check_journal(self):
        for unit in JOURNAL_UNITS:
            try:
                r = run(["journalctl", "-u", unit, "-p", "err", "--since",
                         f"-{WINDOW_MIN} min", "--no-pager", "-o", "cat"], timeout=60)
                if r.returncode != 0:
                    raise RuntimeError(r.stderr.strip()[:120])
                for ln in r.stdout.splitlines()[:MAX_LINES_PER_SRC]:
                    if UNIT_IGNORE_RE.search(ln):
                        continue
                    sev = classify(ln) or ("crit" if re.search(r"fatal|panic|OOM|Killed", ln, re.I) else "minor")
                    if sev:
                        self.record(f"journal:{unit}", sev, ln)
                self.tick_ok()
            except Exception as e:
                self.tick_fail()
                self.record(f"journal:{unit}", "minor",
                            f"sentinel could not read journal: {type(e).__name__} {e}")

    # ---------- modes ----------
    def run_check(self):
        self.check_docker()
        self.check_crons()
        self.check_journal()
        st = self.st
        if self.fails == self.sources and self.sources > 0:
            st["consec_fails"] = st.get("consec_fails", 0) + 1
            if st["consec_fails"] >= 3 and not st.get("broken_alerted"):
                print("🔴 log-sentinel: all sources failing 3 ticks in a row — the watcher itself is broken")
                st["broken_alerted"] = True
        else:
            st["consec_fails"] = 0
            st["broken_alerted"] = False
        st["last_check"] = now()
        if self.crit_out:
            print("log-sentinel 🔎\n\n" + "\n\n".join(self.crit_out[:10]))
        save_state(st)

    def run_digest(self):
        acc = self.st.get("digest", {})
        if acc:
            lines = []
            for e in sorted(acc.values(), key=lambda x: -x["count"])[:15]:
                lines.append(f"🟡 {e['source']} ×{e['count']}\n`{e['line']}`")
            print("log-sentinel דוח יומי 🔎\n\n" + "\n\n".join(lines))
            self.st["digest"] = {}
        self.st["last_digest"] = now()
        save_state(self.st)


if __name__ == "__main__":
    s = Sentinel()
    (s.run_digest if MODE == "digest" else s.run_check)()
