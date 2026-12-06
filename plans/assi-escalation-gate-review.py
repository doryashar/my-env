#!/usr/bin/env python3
"""HARD-CODED origin gate for Assi's escalation lane (root-owned, Dor 2026-12-01).

Assi (LLM) can write escalations.json, so nothing in that file is trusted on
its own: not `is_me: true`, and not a stamp either. On every run this script
re-verifies each pending entry against events.jsonl (the daemon's record):
an entry is approved only when it claims to be Dor's message AND that message
id exists in the daemon's record as sent by Dor, and the approved task is the
daemon's text of that message, never the entry's own text.

Every run rewrites escalations.json without the stamps of entries it did not
verify in that run (a forged `origin_verified` / `verified_task` does not
survive a run, whatever else the entry says), and writes the approved tasks
to APPROVED, a root-owned file. The escalation-handler must read APPROVED;
reading stamps out of escalations.json is unsafe between two gate runs.

Usage: sudo /usr/local/bin/assi-escalation-gate
Exit 0 after a run; 1 when the gate could not read or rewrite its files.
On exit 1 the approved list is empty: a gate failure approves nothing.
"""
import json, os, sys

# The daemon's files moved from the home directory to /srv/assi.
BASE = '/srv/assi/wahermes' if os.path.isdir('/srv/assi/wahermes') \
    else '/home/ubuntu/apps/wahermes'
ESC = BASE + '/escalations.json'
EVENTS = BASE + '/events.jsonl'
APPROVED_DIR = '/run/assi-gate'
APPROVED = APPROVED_DIR + '/approved.json'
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

def write_json(path, data, like=None):
    """Replace `path` with `data` through a NEW file.

    O_EXCL and O_NOFOLLOW: an existing (possibly planted) file or symlink at
    the temporary path is never written through. With `like` (a stat result)
    the new file gets that owner and mode. Returns '' or the reason.
    """
    tmp = path + '.tmp'
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o664)
        with os.fdopen(fd, 'w') as f:
            json.dump(data, f, ensure_ascii=False)
        if like is not None:
            fd2 = os.open(tmp, os.O_RDONLY | os.O_NOFOLLOW)
            os.fchown(fd2, like.st_uid, like.st_gid)
            os.fchmod(fd2, like.st_mode & 0o777)
            os.close(fd2)
        os.replace(tmp, path)  # rename replaces (not follows) any symlink at path
        return ''
    except OSError as e:
        # EEXIST (a file is already there) / ELOOP (a planted symlink)
        if os.path.lexists(tmp):
            os.unlink(tmp)
        return str(e)

def clear_approved():
    """A gate failure approves nothing."""
    try:
        os.makedirs(APPROVED_DIR, mode=0o755, exist_ok=True)
        return write_json(APPROVED, [])
    except OSError as e:
        return str(e)

def fail(message):
    print('gate: ' + message)
    reason = clear_approved()
    if reason:
        print(f'gate: could not empty the approved list ({reason})')
    return 1

def unstamp(e):
    """Take the stamp off an entry. It is valid only for the run that set it."""
    e.pop('origin_verified', None)
    e.pop('verified_task', None)
    e.pop('verified_from_chat', None)

def main():
    try:
        with open(ESC, encoding='utf-8') as f:
            esc = json.load(f)
        if not isinstance(esc, list):
            raise ValueError('not a list')
    except Exception as e:
        return fail(f'escalations.json unreadable ({type(e).__name__}) — nothing is approved')
    before = json.dumps(esc, ensure_ascii=False, sort_keys=True)

    idx = load_events_index()
    approved = []
    for e in esc:
        if not isinstance(e, dict):
            continue
        unstamp(e)
        if e.get('done'):
            continue  # finished or rejected: never approved again
        claimed = e.get('is_me') is True
        mid = str(e.get('msg_id', ''))
        ev = idx.get(mid) if mid else None
        ev_me = isinstance(ev, dict) and (ev.get('is_me') is True
                                          or ev.get('dir') == 'out-device')
        ev_text = (ev.get('text') or '') if isinstance(ev, dict) else ''
        if claimed and ev_me and ev_text.strip():
            e['origin_verified'] = True
            e['verified_task'] = ev_text.strip()
            e['verified_from_chat'] = ev.get('chat', '')
            approved.append({'id': e.get('id'), 'verified_task': e['verified_task'],
                             'verified_from_chat': e['verified_from_chat']})
        elif claimed and not ev_me:
            e['done'] = True
            e['result'] = REJECT + ' (msg not verifiable as from Dor)'
            print('gate: REJECTED entry claiming is_me without proof (msg_id=%s)' % (mid or '?'))

    reason = ''
    if json.dumps(esc, ensure_ascii=False, sort_keys=True) != before:
        st = os.lstat(ESC) if os.path.lexists(ESC) else None  # lstat: never follow a planted symlink
        reason = write_json(ESC, esc, st)
        if reason:
            # what is on disk may still carry a forged or stale stamp
            print(f'gate: write refused ({reason}) — possible tampering; entries stay unverified')
            approved = []
    try:
        os.makedirs(APPROVED_DIR, mode=0o755, exist_ok=True)
        reason = reason or write_json(APPROVED, approved)
    except OSError as e:
        reason = reason or str(e)
    if reason:
        return fail(f'could not write the approved list ({reason})')
    print(f'gate: {len(approved)} verified pending entries')
    return 0

if __name__ == '__main__':
    sys.exit(main())
