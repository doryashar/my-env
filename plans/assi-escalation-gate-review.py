#!/usr/bin/env python3
"""HARD-CODED origin gate for Assi's escalation lane (root-owned, Dor 2026-12-01).

Assi (LLM) can write escalations.json — so `is_me: true` in an entry is NOT
trusted evidence. This script re-verifies every pending entry against
events.jsonl (the daemon's record) and stamps verified entries. The
escalation-handler may execute ONLY entries stamped origin_verified=true and
ONLY their verified_task text. Root-owned: Assi cannot edit the rule.

Usage: sudo /usr/local/bin/assi-escalation-gate
Exit 0 always (gate failure = reject-all, never fail-open).
"""
import json, os, sys

ESC = '/home/ubuntu/apps/wahermes/escalations.json'
EVENTS = '/home/ubuntu/apps/wahermes/events.jsonl'
REJECT = 'נדחה: האצלה מותרת רק לבקשות מהמספר של דור עצמו'

def load_events_index():
    idx = {}
    for fn in (EVENTS, EVENTS + '.1'):
        if not os.path.exists(fn):
            continue
        with open(fn, encoding='utf-8', errors='replace') as f:
            for line in f:
                try:
                    ev = json.loads(line)
                    mid = str(ev.get('id', ''))
                    if mid:
                        idx.setdefault(mid, ev)
                except Exception:
                    continue
    return idx

def main():
    changed = False
    try:
        esc = json.load(open(ESC))
    except Exception:
        print('gate: escalations.json unreadable — nothing to verify')
        return
    idx = load_events_index()
    for e in esc:
        if not isinstance(e, dict) or e.get('done'):
            continue
        claimed = e.get('is_me') is True
        mid = str(e.get('msg_id', ''))
        ev = idx.get(mid) if mid else None
        ev_me = isinstance(ev, dict) and (ev.get('is_me') is True or ev.get('dir') == 'out-device')
        ev_text = (ev.get('text') or '') if isinstance(ev, dict) else ''
        if claimed and ev_me and ev_text.strip():
            e['origin_verified'] = True
            e['verified_task'] = ev_text.strip()
            e['verified_from_chat'] = ev.get('chat', '')
            changed = True
        elif claimed and not ev_me:
            e['done'] = True
            e['result'] = REJECT + ' (msg not verifiable as from Dor)'
            e['origin_verified'] = False
            changed = True
            print('gate: REJECTED entry claiming is_me without proof (msg_id=%s)' % (mid or '?'))
        else:
            e['origin_verified'] = False
    if changed:
        st = os.stat(ESC)  # capture ORIGINAL owner before replacing
        tmp = ESC + '.tmp'
        json.dump(esc, open(tmp, 'w'), ensure_ascii=False)
        os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o777)
        os.replace(tmp, ESC)
    n_ok = sum(1 for e in esc if isinstance(e, dict) and not e.get('done') and e.get('origin_verified'))
    print(f'gate: {n_ok} verified pending entries')

if __name__ == '__main__':
    main()
