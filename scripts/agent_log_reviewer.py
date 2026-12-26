#!/usr/bin/env python3
"""agent-log-reviewer — periodic LLM review of the log-sentinel's assi-box
agent-error queue (state['agent_review_queue']).

The log sentinel routes assi-box `agent.tool_executor ... returned error`
lines (the LLM agent's own failed exploratory commands, which embed
Tracebacks) into the queue instead of alerting. This script sends the
accumulated batch to an LLM for judgment: only REAL issues get printed
(cron delivers stdout to Telegram — empty stdout sends nothing).

Exit codes / stdout contract:
  empty queue        -> exit 0, print NOTHING
  reviewed, clean    -> exit 0, print NOTHING
  issues found       -> compact alarm block on stdout, exit 0
  LLM transient (429 / timeout / unparseable verdict after retries)
                     -> exit 0, print NOTHING (soft-defer; queue kept)
  hard fault (binary missing, unreadable state, payload/clear failure)
                     -> one-line alert on stdout, exit 1

Usage: agent_log_reviewer.py [STATE_FILE_COPY]
       (optional arg = path to a COPY of the state file — tests only; live
        state is never touched except for the reviewed-entry clear at the end)

Invocation note (known opencode quirk): primary attempt pipes the payload on
stdin; if stdout comes back empty or mentions 'permission requested', it
retries ONCE with the payload as a file in opencode's cwd.
"""
import json, os, re, shlex, shutil, subprocess, sys, time

DEF_STATE = os.path.expanduser("~/.hermes/cron/log-sentinel-state.json")
SCRATCH = "/home/ubuntu/.hermes/cache/scratch"
MODEL = "llamaswap/qwen4"  # was zai-coding-plan/glm-5.4 (2026-12-18: z.ai balance empty; qwen4 = gpu-box llama-swap, same OpenAI-compat path via opencode's llamaswap provider)
OC_BIN = shutil.which("opencode") or os.path.expanduser(
    "~/.npm-global/bin/opencode")
QUEUE_KEY = "agent_review_queue"
# Cron cap is global: cron.script_timeout_seconds=300 (no per-job override in
# `hermes cron edit`). Budget: 3 attempts x OC_TIMEOUT + backoffs (20+40)
# = 270s worst case, leaving 30s margin. Deadline-checked below so a slow
# attempt cannot push us past it.
OC_TIMEOUT = 70
REVIEW_DEADLINE = 270   # seconds from first attempt; hard stop before cron cap
MAX_ATTEMPTS = 3
BACKOFFS = (20, 40)     # sleep before attempt 2, then attempt 3 (429/ transient)

CONTEXT = (
    "These log lines are accumulated tool errors from an LLM coding agent "
    "running inside the 'assi-box' docker container: its own exploratory "
    "shell/python commands that returned errors. Failures are NORMAL work "
    "friction IF the agent self-recovered (tried something else and moved on). "
    "An ISSUE is: the same command failing repeatedly across hours, failures "
    "indicating data loss/corruption/broken functionality, the agent stuck in "
    "a loop retrying the same command, or the box's own process crashing. "
    "Entries may carry a 'count' (>1 = the exact same line recurred) and a "
    "'last_ts' (most recent occurrence) — treat high counts as evidence of a "
    "repeated failure, not independent events."
)

PROMPT_TMPL = (
    "You are triaging accumulated tool-error log lines from an LLM agent "
    "({src}.json on {via}).\n\n" + CONTEXT + "\n\n"
    "Review EVERY entry. Decide which are noise and which are real issues.\n"
    "Respond with STRICT JSON only — no prose before or after it, no markdown "
    "fences, exactly this schema:\n"
    '{{"issues":[{{"severity":"high|medium","summary":"<one line>",'
    '"evidence":"<the log line / pattern that proves it>"}}],"noise_count":N}}\n'
    "N = number of entries you judged to be harmless noise. If everything is "
    "noise, output an empty issues array. Do the review yourself, fully "
    "sequentially — do NOT dispatch subagents."
)


def fail(msg):
    print(f"🔴 agent-log-reviewer: {msg}")
    sys.exit(1)


def run_oc(args, cwd, stdin_text=None, timeout=None):
    try:
        return subprocess.run(args, cwd=cwd, input=stdin_text,
                              capture_output=True, text=True, errors="replace",
                              timeout=timeout if timeout is not None else OC_TIMEOUT)
    except (subprocess.TimeoutExpired, OSError) as e:
        return None   # timeout / cannot start -> transient (caller defers)


_TRANSIENT_RE = re.compile(
    r"too many requests|rate.?limit|\b429\b|service unavailable|\b503\b|"
    r"connection (?:reset|refused|timed? ?out)|timed? ?out|"
    r"permission requested|error:.*(?:overload|busy)", re.I)


def is_transient(out):
    """True for rate-limit / transient opencode failures (incl. timeout->None).
    Anything with no parseable verdict after retries is deferred, not alarmed,
    so non-429 parse failures also defer; this only drives backoff logging-free
    retry behaviour and distinguishes them from hard faults (binary missing)."""
    if out is None:
        return True
    return bool(_TRANSIENT_RE.search((out.stdout or "") + "\n" + (out.stderr or "")))


def defer():
    """Soft-defer: exit 0, NO output, queue + payload untouched. Next hourly
    run retries. A transient 429 / unparseable verdict is not a real issue."""
    sys.exit(0)


def parse_verdict(text):
    """Tolerant strict-JSON extraction: strips markdown fences, slices the
    outermost {..} block."""
    if not text:
        return None
    t = re.sub(r"```[a-zA-Z]*", "", text).strip()
    i, j = t.find("{"), t.rfind("}")
    if i < 0 or j <= i:
        return None
    try:
        v = json.loads(t[i:j + 1])
    except Exception:
        return None
    return v if isinstance(v, dict) else None


def main():
    state_path = sys.argv[1] if sys.argv[1:] else DEF_STATE
    try:
        with open(state_path) as f:
            st = json.load(f)
    except Exception as e:
        fail(f"cannot read state {state_path}: {type(e).__name__}")
    queue = st.get(QUEUE_KEY) or []
    if not queue:
        sys.exit(0)   # nothing accumulated — silence

    os.makedirs(SCRATCH, exist_ok=True)
    tag = time.strftime("%Y%m%d-%H%M%S")
    pjson = os.path.join(SCRATCH, f"agent_review_payload_{tag}.json")
    try:
        with open(pjson, "w") as f:
            json.dump({"context": CONTEXT, "entries": queue}, f,
                      ensure_ascii=False, indent=1)
    except Exception as e:
        fail(f"cannot write payload: {type(e).__name__}")

    if not shutil.which(OC_BIN) and not (os.path.isfile(OC_BIN) and os.access(OC_BIN, os.X_OK)):
        fail(f"opencode binary missing/not executable: {OC_BIN}")

    # Up to MAX_ATTEMPTS, deadline-capped. Attempt 1 pipes via stdin (known
    # quirk: opencode sometimes rejects /dev/stdin); attempts 2+ use the
    # payload as a file in the cwd with --auto. Rate-limit/transient/no-verdict
    # results back off (BACKOFFS) and retry; after retries, soft-defer.
    deadline = time.monotonic() + REVIEW_DEADLINE
    r = None
    for attempt in range(MAX_ATTEMPTS):
        remaining = deadline - time.monotonic()
        if remaining <= 5:
            break
        if attempt:
            backoff = BACKOFFS[min(attempt - 1, len(BACKOFFS) - 1)]
            if time.monotonic() + backoff >= deadline:
                break
            time.sleep(backoff)
            remaining = deadline - time.monotonic()
            if remaining <= 5:
                break
        if attempt == 0:
            prompt = PROMPT_TMPL.format(src=QUEUE_KEY, via="stdin")
            out = run_oc(["bash", "-c",
                          f"cat {shlex.quote(pjson)} | {shlex.quote(OC_BIN)} run "
                          f"-m {shlex.quote(MODEL)} {shlex.quote(prompt)}"],
                         SCRATCH, timeout=min(OC_TIMEOUT, remaining))
        else:
            prompt2 = PROMPT_TMPL.format(src=pjson, via="the cwd (read that file)")
            out = run_oc([OC_BIN, "run", "-m", MODEL, "--auto", prompt2],
                         SCRATCH, timeout=min(OC_TIMEOUT, remaining))
        r = parse_verdict(out.stdout if out else "")
        if r is not None:
            break
        # no verdict: retry only if transient (429/timeout/empty-error) and
        # attempts remain; a hard-looking parse failure also defers (see defer
        # below) rather than alarming on every unparseable reply.
    if r is None:
        defer()   # silent exit 0; queue + payload kept for next hourly run

    issues = r.get("issues") or []
    noise = r.get("noise_count")
    if issues:
        n_noise = noise if isinstance(noise, int) else "?"
        print(f"🟠 agent-error review (assi-box) — {len(issues)} issue(s), "
              f"{n_noise} noise entries:")
        for it in issues:
            if not isinstance(it, dict):
                continue
            print(f"• [{it.get('severity', '?')}] {it.get('summary', '')} — "
                  f"{it.get('evidence', '')}")

    # clear reviewed entries: read-modify-write so a concurrent sentinel append
    # (new entries added between our read and this write) is not lost
    reviewed = {(e.get("ts"), e.get("line")) for e in queue}
    try:
        with open(state_path) as f:
            fresh = json.load(f)
        fresh[QUEUE_KEY] = [e for e in (fresh.get(QUEUE_KEY) or [])
                            if (e.get("ts"), e.get("line")) not in reviewed]
        tmp = state_path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(fresh, f, ensure_ascii=False)
        os.replace(tmp, state_path)   # atomic, same as sentinel save_state
    except Exception as e:
        fail(f"review done but queue-clear failed (entries will re-review): "
             f"{type(e).__name__}")
    # reviewed: the payload holds raw error lines and is not kept. (A failed
    # review keeps it: the alert names it for debugging.)
    try:
        os.remove(pjson)
    except OSError:
        pass
    sys.exit(0)


if __name__ == "__main__":
    main()
