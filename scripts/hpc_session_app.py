#!/usr/bin/env python3
"""The part of `hpc-session` that talks to the running Leeds HPC Monitor.

`hpc-session reconnect`, `hpc-session auto-connect` and the auto-connect
lines of `hpc-session status` run this (with `python3 -I`). It never sees a
password, starts no ssh and touches no socket: it only reads the status the
app writes and hands the app one request through a file only you can read.

Files, in the app's state folder (`~/Library/Application Support/
LeedsHPCMonitor`, 0700, or $HPC_APP_STATE_DIR):

  auto-connect-status.json  written by the app on every change and at least
                            once a minute: its pid, the settings, whether
                            automatic sign-in is armed, and each cluster's
                            next step in the app's own words. No
                            username, host or path.
  request.json              one request at a time, written here (0600,
                            atomically). The app answers each id once.
  response.json             the app's answer.

Whether the app runs is told by its single-instance lock
(`~/Library/Application Support/LeedsHPCMonitor/app.lock`, which every
build holds), looked at without taking it. With the app not running,
`auto-connect` edits the preferences file
(`$HPC_PROJECT_ROOT/.runtime/preferences.json`) atomically for its next
launch instead; `reconnect` refuses (nothing could sign in). With the app
running but no fresh status from it (an older build, or busy), both refuse
and change nothing: quit it, or use its Settings > Sessions.

Exit status:
  0   done. For `reconnect` without --wait: the app took the request for
      every cluster asked for (a sign-in, and a Duo push, is on its way) or
      found it already signed in, or nothing had dropped; it does not mean
      the session is up yet. With --wait: every cluster asked for is up.
  75  not done: the app refused (all or part of it), is not running or not
      answering, gave an answer this command does not know, a sign-in ended
      without a session, --wait gave up, or a file could not be written
      or read (the preferences folder missing, say).
  64  usage.
"""

import fcntl
import json
import os
import re
import stat
import struct
import sys
import tempfile
import time
import uuid

EX_OK = 0
EX_USAGE = 64
EX_TEMPFAIL = 75

# The request format; the app refuses any other.
REQUEST_VERSION = 1
CLUSTERS = ("aire", "calder")
RETRY_WAITS = (5, 10, 15, 30, 60)
PROGRAM = os.environ.get("HPC_SESSION_PROGRAM", "hpc-session")
# The app rewrites its status at least every 60 s: older than this, it is
# not running (crashed, or quit without a goodbye).
STATUS_FRESH_FOR = 180
# The app starts nothing for a request more than 60 s old (it checks again
# right before a sign-in is queued, after the master checks), so waiting
# longer than that means the answer can no longer be "started something".
ANSWER_TIMEOUT = float(os.environ.get("HPC_APP_ANSWER_TIMEOUT", "75"))
POLL = float(os.environ.get("HPC_APP_POLL", "2"))


def state_dir():
    return os.environ.get("HPC_APP_STATE_DIR") or os.path.expanduser(
        "~/Library/Application Support/LeedsHPCMonitor")


def project_root():
    return os.environ.get("HPC_PROJECT_ROOT") or os.path.dirname(
        os.path.dirname(os.path.abspath(__file__)))


def preferences_path():
    return os.path.join(project_root(), ".runtime", "preferences.json")


def read_json(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def write_atomic(path, data, mode=0o600):
    directory = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=directory)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def say(message):
    print(message)


def complain(message):
    print("%s: %s" % (PROGRAM, message), file=sys.stderr)


def load_status():
    return read_json(os.path.join(state_dir(), "auto-connect-status.json"))


def lock_path():
    # Every build holds this one, wherever its state folder is.
    return os.path.expanduser("~/Library/Application Support/LeedsHPCMonitor/app.lock")


def app_lock_held():
    """Whether a Leeds HPC Monitor of any build holds its single-instance
    lock: True, False, or None when that cannot be told. Seen with F_GETLK,
    which reports the app's flock without taking any lock, so an app
    starting at this very moment never finds it taken and quits as a
    second copy."""
    try:
        fd = os.open(lock_path(), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except FileNotFoundError:
        return False
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        # struct flock on macOS: l_start, l_len (off_t), l_pid (pid_t),
        # l_type, l_whence (short).
        probe = struct.pack("qqihh", 0, 0, 0, fcntl.F_WRLCK, os.SEEK_SET)
        answer = fcntl.fcntl(fd, fcntl.F_GETLK, probe)
        return struct.unpack("qqihh", answer)[3] != fcntl.F_UNLCK
    except (OSError, struct.error):
        return None
    finally:
        os.close(fd)


NOT_ANSWERING = ("Leeds HPC Monitor is running but does not answer here (an older build, or busy): "
                 "quit it and run this again, or use its Settings > Sessions.")


CANNOT_TELL = ("cannot tell whether Leeds HPC Monitor is running (its lock, %s, cannot be looked at), "
               "so nothing was done." % "~/Library/Application Support/LeedsHPCMonitor/app.lock")


def app_state():
    """("answering" | "silent" | "stopped" | "unknown", status): running
    with a fresh status, running without one (an older build, or busy), not
    running, or the lock cannot be looked at and there is no fresh status
    (then nothing is changed or asked: an app may be running)."""
    status = load_status()
    fresh = app_running(status)
    held = app_lock_held()
    if held is True:
        return ("answering" if fresh else "silent"), status
    if held is False:
        return "stopped", status
    return ("answering" if fresh else "unknown"), status


def app_running(status):
    """Whether `status` is fresh: written by a live pid within
    STATUS_FRESH_FOR seconds."""
    if not status:
        return False
    pid = status.get("pid")
    if not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
    except PermissionError:
        pass
    except OSError:
        return False
    try:
        updated = float(status.get("updatedEpoch", 0))
    except (TypeError, ValueError):
        return False
    return time.time() - updated < STATUS_FRESH_FOR


# What became of a request the app did not answer in time.
UNASKED = "unasked"      # taken back unread: nothing was asked of the app
UNANSWERED = "unanswered"  # the app read it: it may have acted on it


def send_request(kind, payload):
    """Hands the app one request and waits for its answer. Returns
    (response, None), or (None, UNASKED | UNANSWERED) when no answer came
    in time."""
    directory = state_dir()
    if not os.path.isdir(directory):
        return None, UNASKED
    request_id = str(uuid.uuid4())
    request = dict(payload, version=REQUEST_VERSION, id=request_id, kind=kind, createdEpoch=time.time())
    request_path = os.path.join(directory, "request.json")
    response_path = os.path.join(directory, "response.json")
    write_atomic(request_path, request)
    deadline = time.time() + ANSWER_TIMEOUT
    while time.time() < deadline:
        response = read_json(response_path)
        if response and response.get("id") == request_id:
            return response, None
        time.sleep(0.1)
    return None, (UNASKED if take_back(request_path, request_id) else UNANSWERED)


def take_back(request_path, request_id):
    """Takes this command's request back if the app has not read it. True
    only when it was still there, unread, and is now gone for good: the
    rename is atomic, so the app can no longer read it."""
    taken = "%s.taken-%s" % (request_path, request_id)
    try:
        os.rename(request_path, taken)
    except OSError:
        return False
    mine = (read_json(taken) or {}).get("id") == request_id
    if not mine:
        # Another command's newer request: put it back, unless a newer one
        # still is there.
        try:
            os.link(taken, request_path)
        except OSError:
            pass
    try:
        os.unlink(taken)
    except OSError:
        pass
    return mine


def no_answer(outcome, unasked, unanswered):
    complain(unasked if outcome == UNASKED else unanswered)
    return EX_TEMPFAIL


# How a requested sign-in ended (the status file's "request" report).
PENDING = ("queued", "signing-in", "signed-in")
ENDINGS = {
    "declined": "the Duo push was declined",
    "not-approved": "the Duo push was not approved",
    "timed-out": "nobody approved the Duo push in time",
    "password-rejected": "the saved password was rejected",
    "password-expired": "the password has expired",
    "jump-host-failed": "the rash sign-in failed",
    "cancelled": "the sign-in was cancelled",
    "failed": "the sign-in failed",
    "not-attempted": "not tried (an earlier sign-in of this request ended without a session, or it was paused, changed or cancelled)",
    "password-unreadable": "the saved password could not be read without asking (or none is saved)",
}


# --- settings ---------------------------------------------------------------

def clock(minute):
    return "%02d:%02d" % (minute // 60, minute % 60)


def parse_clock(text):
    match = re.fullmatch(r"([01][0-9]|2[0-3]):([0-5][0-9])", text)
    if not match:
        return None
    return int(match.group(1)) * 60 + int(match.group(2))


def describe_settings(settings, readiness=None):
    on = lambda value: "on" if value else "off"
    quiet = settings.get("quietHours") or {}
    if quiet.get("isEnabled", True) and quiet.get("start") != quiet.get("end"):
        quiet_text = "%s–%s" % (clock(int(quiet.get("start", 0))), clock(int(quiet.get("end", 480))))
    else:
        quiet_text = "off"
    lines = [
        "Sign in again after a drop: %s" % on(settings.get("reconnectAutomatically", True)),
        "Also while I'm away:        %s" % on(settings.get("reconnectWhileAway", False)),
        "Quiet hours:                %s" % quiet_text,
        "Try again after:            %d min" % int(settings.get("retryWaitMinutes", 15)),
        "Share with Terminal/Claude: %s" % on(settings.get("shareSessions", True)),
    ]
    if readiness is not None:
        lines.append("Armed:                      %s" % readiness)
    return "\n".join(lines)


def parse_changes(args):
    """The settings a command line asks for, or a usage error (str)."""
    if args == ["on"]:
        return {"reconnectAutomatically": True}
    if args == ["off"]:
        return {"reconnectAutomatically": False}
    if len(args) == 2 and args[0] == "away" and args[1] in ("on", "off"):
        if args[1] == "on":
            # The sub-option needs the main switch, and sharing.
            return {"reconnectAutomatically": True, "reconnectWhileAway": True, "shareSessions": True}
        return {"reconnectWhileAway": False}
    if args == ["quiet", "off"]:
        return {"quietHours": {"isEnabled": False}}
    if len(args) == 3 and args[0] == "quiet":
        start, end = parse_clock(args[1]), parse_clock(args[2])
        if start is None or end is None:
            return "quiet hours are two times, HH:MM HH:MM (00:00 to 23:59)"
        return {"quietHours": {"isEnabled": True, "start": start, "end": end}}
    if len(args) == 2 and args[0] == "retry":
        if not re.fullmatch(r"[0-9]+", args[1]) or int(args[1]) not in RETRY_WAITS:
            return "retry takes one of %s (minutes)" % ", ".join(str(m) for m in RETRY_WAITS)
        return {"retryWaitMinutes": int(args[1])}
    return "usage: %s auto-connect [on|off | away on|off | quiet HH:MM HH:MM | quiet off | retry MINUTES]" % PROGRAM


def quiet_minutes(settings):
    """The minutes of the day quiet hours cover (none when off)."""
    quiet = settings.get("quietHours") or {"isEnabled": True, "start": 0, "end": 480}
    start, end = int(quiet.get("start", 0)) % 1440, int(quiet.get("end", 480)) % 1440
    if not quiet.get("isEnabled", True) or start == end:
        return set()
    if start < end:
        return set(range(start, end))
    return set(range(start, 1440)) | set(range(0, end))


def minute_ranges(minutes):
    """"00:00–01:00 and 07:00–08:00" for a set of minutes of the day."""
    if not minutes:
        return ""
    ranges = []
    for minute in sorted(minutes):
        if ranges and ranges[-1][1] == minute:
            ranges[-1][1] = minute + 1
        else:
            ranges.append([minute, minute + 1])
    if len(ranges) > 1 and ranges[0][0] == 0 and ranges[-1][1] == 1440:
        ranges[0][0] = ranges[-1][0] - 1440
        ranges.pop()
    return " and ".join("%s–%s" % (clock(start % 1440), clock(end % 1440)) for start, end in ranges)


def loosened(before, after):
    """What a settings change newly allows, as one plain line, or None
    when it makes nothing less strict."""
    def on(settings, key, default):
        return bool(settings.get(key, default))
    was_auto, now_auto = on(before, "reconnectAutomatically", True), on(after, "reconnectAutomatically", True)
    was_away = was_auto and on(before, "reconnectWhileAway", False)
    now_away = now_auto and on(after, "reconnectWhileAway", False)
    parts = []
    if now_auto and not was_auto:
        parts.append("signing in again by itself after a drop, with one Duo push each time")
    if now_away and not was_away:
        parts.append("Duo pushes while you are away from the Mac")
    freed = quiet_minutes(before) - quiet_minutes(after)
    if freed:
        parts.append("Duo pushes between %s, no longer quiet hours" % minute_ranges(freed))
    try:
        was_wait, now_wait = int(before.get("retryWaitMinutes", 15)), int(after.get("retryWaitMinutes", 15))
    except (TypeError, ValueError):
        was_wait = now_wait = 0
    if now_wait < was_wait:
        parts.append("the next push %d min after an unanswered one (was %d min)" % (now_wait, was_wait))
    if not parts:
        return None
    return "Now allowed: %s." % "; ".join(parts)


def merged(preferences, changes):
    result = dict(preferences)
    for key, value in changes.items():
        if key == "quietHours":
            quiet = dict(result.get("quietHours") or {"isEnabled": True, "start": 0, "end": 480})
            quiet.update(value)
            result[key] = quiet
        else:
            result[key] = value
    return result


def settings_view(preferences):
    keys = ("reconnectAutomatically", "reconnectWhileAway", "quietHours", "retryWaitMinutes", "shareSessions")
    defaults = {"reconnectAutomatically": True, "reconnectWhileAway": False,
                "quietHours": {"isEnabled": True, "start": 0, "end": 480},
                "retryWaitMinutes": 15, "shareSessions": True}
    return {key: preferences.get(key, defaults[key]) for key in keys}


def cmd_auto_connect(args):
    state, status = app_state()
    if not args:
        if state == "answering":
            say(describe_settings(status.get("settings") or {}, status.get("readiness", "unknown")))
        else:
            why = {"silent": "Leeds HPC Monitor is running but not answering here",
                   "unknown": "cannot tell whether Leeds HPC Monitor is running"}.get(state, "Leeds HPC Monitor is not running")
            say(describe_settings(settings_view(read_json(preferences_path()) or {}), "unknown (%s)" % why))
        return EX_OK
    changes = parse_changes(args)
    if isinstance(changes, str):
        complain(changes)
        return EX_USAGE
    if state == "silent":
        # It would save its own settings over an edit at its next change.
        complain(NOT_ANSWERING + " Nothing was changed.")
        return EX_TEMPFAIL
    if state == "unknown":
        complain(CANNOT_TELL)
        return EX_TEMPFAIL
    if state == "answering":
        response, outcome = send_request("settings", {"settings": changes})
        if response is None:
            return no_answer(
                outcome,
                "Leeds HPC Monitor did not answer; the request was taken back unread, so nothing was changed.",
                "Leeds HPC Monitor took the request but did not answer: the change may have been made. "
                "Run %s auto-connect to see." % PROGRAM)
        if response.get("result") != "accepted":
            complain(response.get("message") or "the app refused the change")
            return EX_TEMPFAIL
        say(describe_settings(response.get("settings") or {}, response.get("readiness", "unknown")))
        notice = loosened(status.get("settings") or {}, response.get("settings") or {})
        if notice:
            say(notice)
        return EX_OK
    path = preferences_path()
    if not os.path.isdir(os.path.dirname(path)):
        complain("no preferences folder at %s: set HPC_PROJECT_ROOT to the app's checkout; nothing was changed"
                 % os.path.dirname(path))
        return EX_TEMPFAIL
    preferences = read_json(path)
    if preferences is None and os.path.exists(path):
        complain("%s is not readable JSON; nothing was changed" % path)
        return EX_TEMPFAIL
    updated = merged(preferences or {}, changes)
    if updated.get("reconnectAutomatically", True) and updated.get("reconnectWhileAway", False):
        # Away mode exists for Terminal and Claude sessions: it brings
        # sharing with it, as in the app.
        updated["shareSessions"] = True
    mode = 0o600
    try:
        mode = os.stat(path).st_mode & 0o777
    except OSError:
        pass
    write_atomic(path, updated, mode=mode)
    say(describe_settings(settings_view(updated), "unknown (Leeds HPC Monitor is not running)"))
    say("Leeds HPC Monitor is not running: saved for its next launch.")
    notice = loosened(settings_view(preferences or {}), settings_view(updated))
    if notice:
        say(notice)
    return EX_OK


# --- reconnect --------------------------------------------------------------

def cmd_reconnect(args):
    names = []
    wait = None
    user_asked_now = False
    for arg in args:
        if arg == "--now-in-quiet-hours":
            # Only for a sign-in the user explicitly asked for, now.
            user_asked_now = True
        elif arg == "--wait":
            wait = 600
        elif arg.startswith("--wait="):
            value = arg[len("--wait="):]
            if not re.fullmatch(r"[0-9]+", value):
                complain("--wait takes seconds")
                return EX_USAGE
            wait = int(value)
        elif arg in CLUSTERS:
            if arg not in names:
                names.append(arg)
        else:
            complain("not a cluster: %s (aire or calder)" % arg)
            return EX_USAGE
    state, status = app_state()
    if state == "silent":
        complain(NOT_ANSWERING)
        return EX_TEMPFAIL
    if state == "unknown":
        complain(CANNOT_TELL)
        return EX_TEMPFAIL
    if state != "answering":
        complain("Leeds HPC Monitor is not running, so nothing can sign in. Start it, then run this again.")
        return EX_TEMPFAIL
    payload = {"clusters": names}
    if user_asked_now:
        payload["nowInQuietHours"] = True
    response, outcome = send_request("reconnect", payload)
    if response is None:
        return no_answer(
            outcome,
            "Leeds HPC Monitor did not answer; the request was taken back unread, so nothing was asked of it.",
            "Leeds HPC Monitor took the request but did not answer: a sign-in (and a Duo push) may have started. "
            "Run %s status to see." % PROGRAM)
    message = response.get("message") or ""
    result = response.get("result")
    if result == "refused":
        complain(message or "refused")
        return EX_TEMPFAIL
    if result in ("already-up", "nothing-to-do"):
        if message:
            say(message)
        return EX_OK
    if result != "accepted":
        complain("Leeds HPC Monitor gave an answer this command does not know (%r): %s" % (result, message))
        return EX_TEMPFAIL
    verdicts = response.get("clusters") or {}
    targets = sorted(name for name, verdict in verdicts.items() if verdict == "accepted")
    # Asked for, but neither taken nor already up (an old session that
    # could not be checked, one signed out by you): not done.
    left_out = sorted(name for name, verdict in verdicts.items() if verdict not in ("accepted", "already-up"))
    if message:
        (complain if left_out else say)(message)
    if wait is None or not targets:
        return EX_TEMPFAIL if left_out or not targets else EX_OK
    code = wait_for(response["id"], targets, wait)
    return EX_TEMPFAIL if left_out else code


def wait_for(request_id, targets, wait):
    """Polls the status until every target is up, every one that is not has
    ended (how, the app's request report says), or `wait` runs out."""
    deadline = time.time() + wait
    while True:
        state, status = app_state()
        if state != "answering":
            complain("Leeds HPC Monitor stopped (or stopped answering) while waiting.")
            return EX_TEMPFAIL
        clusters = status.get("clusters") or {}
        report = status.get("request") or {}
        endings = (report.get("clusters") or {}) if report.get("id") == request_id else {}
        up = [name for name in targets if (clusters.get(name) or {}).get("live")]
        if len(up) == len(targets):
            say("Signed in: %s." % ", ".join(targets))
            return EX_OK
        down = [name for name in targets if name not in up]
        if endings and all(endings.get(name) not in PENDING + (None,) for name in down):
            # It will not come up from this request: no need to wait on.
            reasons = "; ".join("%s: %s" % (name, ENDINGS.get(endings.get(name), endings.get(name))) for name in down)
            if up:
                say("Signed in: %s." % ", ".join(up))
            complain("not signed in: %s." % reasons)
            return EX_TEMPFAIL
        if time.time() >= deadline:
            states = "; ".join("%s: %s" % (name, (clusters.get(name) or {}).get("next") or "not signed in") for name in down)
            complain("gave up after %d s waiting (%s)." % (wait, states))
            return EX_TEMPFAIL
        time.sleep(POLL)


# --- status lines -----------------------------------------------------------

def cmd_status_lines(_args):
    state, status = app_state()
    if state == "silent":
        say("auto-connect: unknown (Leeds HPC Monitor is running but does not answer here: an older build, or busy)")
        return EX_OK
    if state == "unknown":
        say("auto-connect: unknown (cannot tell whether Leeds HPC Monitor is running)")
        return EX_OK
    if state != "answering":
        say("auto-connect: unknown (Leeds HPC Monitor is not running)")
        return EX_OK
    say("auto-connect: %s" % status.get("line", "unknown"))
    for name, cluster in sorted((status.get("clusters") or {}).items()):
        text = (cluster or {}).get("cli")
        if text:
            say("%-8s %s" % (name, text))
    return EX_OK


def main(argv):
    if not argv:
        complain("usage: hpc_session_app.py reconnect|auto-connect|status-lines ...")
        return EX_USAGE
    verb, args = argv[0], argv[1:]
    commands = {"reconnect": cmd_reconnect, "auto-connect": cmd_auto_connect, "status-lines": cmd_status_lines}
    if verb not in commands:
        complain("unknown command %s" % verb)
        return EX_USAGE
    try:
        return commands[verb](args)
    except OSError as error:
        # A full disk, a folder that went away: say so, without a traceback.
        where = (" (%s)" % error.filename) if error.filename else ""
        complain("could not do that: %s%s" % (error.strerror or error, where))
        return EX_TEMPFAIL


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
