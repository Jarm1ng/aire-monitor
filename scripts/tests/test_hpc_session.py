#!/usr/bin/env python3
"""Tests for `hpc-session reconnect`, `hpc-session auto-connect` and the
auto-connect lines of `hpc-session status` (scripts/hpc_session_app.py).

They drive the real `scripts/hpc-session` against a fake app: a thread in
this process that writes the status file the app writes (with this
process's pid, so it reads as running) and answers requests the way the app
does. Everything lives under a private temporary folder: the app state
folder ($HPC_APP_STATE_DIR), the project root with its preferences
($HPC_PROJECT_ROOT) and the shared-session links ($HPC_SESSION_DIR). A fake
`ssh` first on PATH records any call, and none may happen: these commands
start no ssh and touch no socket.

Run:  python3 scripts/tests/test_hpc_session.py
"""

import fcntl
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(HERE)
HPC_SESSION = os.path.join(SCRIPTS, "hpc-session")


class FakeApp:
    """Holds the app's lock (`lock`, unless `holds_lock` is False), writes the
    status, answers requests with `answer(request) -> dict`."""

    def __init__(self, folder, answer=None, live=None, stale=False, answers=True, lock=None, holds_lock=True,
                 takes_silently=False):
        self.folder = folder
        # Reads (and removes) each request but never answers it.
        self.takes_silently = takes_silently
        self.lock = lock if holds_lock else None
        self._lock_fd = None
        self.answer = answer or (lambda request: {"result": "accepted", "message": "ok"})
        self.live = dict(live or {"aire": True, "calder": False})
        self.stale = stale
        self.answers = answers
        # The app's report on the last accepted request ({id, clusters}).
        self.report = None
        self.requests = []
        self.request_modes = []
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def status(self):
        updated = time.time() - (3600 if self.stale else 0)
        return {
            "version": 1,
            "pid": os.getpid(),
            "updatedEpoch": updated,
            "settings": {"reconnectAutomatically": True, "reconnectWhileAway": True,
                         "quietHours": {"isEnabled": True, "start": 0, "end": 480},
                         "retryWaitMinutes": 15, "shareSessions": True},
            "armed": True,
            "readiness": "armed",
            "line": "Away sign-in on · quiet hours 00:00–08:00",
            "clusters": {
                name: {"live": up, "next": None if up else "Duo push not answered, next try 14:35",
                       "cli": "signed in" if up else "Duo push not answered, next try 14:35"}
                for name, up in self.live.items()
            },
            "request": self.report,
        }

    def write_status(self):
        path = os.path.join(self.folder, "auto-connect-status.json")
        tmp = path + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(self.status(), fh)
        os.replace(tmp, path)

    def _run(self):
        while not self._stop.is_set():
            self.write_status()
            request_path = os.path.join(self.folder, "request.json")
            if os.path.exists(request_path):
                try:
                    mode = stat.S_IMODE(os.stat(request_path).st_mode)
                    with open(request_path) as fh:
                        request = json.load(fh)
                except (OSError, ValueError):
                    request = None
                if request is not None and self.takes_silently:
                    os.unlink(request_path)
                    self.requests.append(request)
                elif request is not None and self.answers:
                    os.unlink(request_path)
                    self.requests.append(request)
                    self.request_modes.append(mode)
                    response = dict(self.answer(request), id=request["id"])
                    with open(os.path.join(self.folder, "response.json"), "w") as fh:
                        json.dump(response, fh)
            time.sleep(0.05)

    def __enter__(self):
        if self.lock:
            os.makedirs(os.path.dirname(self.lock), exist_ok=True)
            self._lock_fd = os.open(self.lock, os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.flock(self._lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.write_status()
        self._thread.start()
        return self

    def __exit__(self, *exc):
        self._stop.set()
        self._thread.join()
        if self._lock_fd is not None:
            os.close(self._lock_fd)
            self._lock_fd = None
        for name in ("auto-connect-status.json", "request.json", "response.json"):
            try:
                os.unlink(os.path.join(self.folder, name))
            except OSError:
                pass


class HpcSessionAppTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.mkdtemp(prefix="hpc-session-test-")
        self.state = os.path.join(self.work, "state")
        self.root = os.path.join(self.work, "root")
        self.links = os.path.join(self.work, "ctl")
        self.bin = os.path.join(self.work, "bin")
        for path in (self.state, os.path.join(self.root, ".runtime"), self.links, self.bin):
            os.makedirs(path)
        os.chmod(self.state, 0o700)
        # Where every build of the app holds its single-instance lock ($HOME
        # is the work folder).
        self.lock = os.path.join(self.work, "Library", "Application Support", "LeedsHPCMonitor", "app.lock")
        self.ssh_log = os.path.join(self.work, "ssh.log")
        with open(os.path.join(self.bin, "ssh"), "w") as fh:
            fh.write("#!/bin/sh\necho \"$@\" >> %s\nexit 255\n" % self.ssh_log)
        os.chmod(os.path.join(self.bin, "ssh"), 0o755)

    def tearDown(self):
        shutil.rmtree(self.work, ignore_errors=True)

    def run_cli(self, *args, timeout=60, env_extra=None):
        env = {
            "PATH": self.bin + os.pathsep + "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": self.work,
            "HPC_APP_STATE_DIR": self.state,
            "HPC_PROJECT_ROOT": self.root,
            "HPC_SESSION_DIR": self.links,
            "HPC_APP_ANSWER_TIMEOUT": "3",
            "HPC_APP_POLL": "0.2",
        }
        env.update(env_extra or {})
        return subprocess.run([HPC_SESSION] + list(args), env=env, capture_output=True, text=True, timeout=timeout)

    def assert_no_ssh(self):
        if os.path.exists(self.ssh_log):
            with open(self.ssh_log) as fh:
                self.fail("ssh was run: %s" % fh.read())

    # --- reconnect ---------------------------------------------------------

    def test_reconnect_app_not_running(self):
        result = self.run_cli("reconnect")
        self.assertEqual(result.returncode, 75)
        self.assertIn("not running", result.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.state, "request.json")))
        self.assert_no_ssh()

    def hold_lock(self):
        """The lock an app of any build holds, with no status from it."""
        os.makedirs(os.path.dirname(self.lock), exist_ok=True)
        fd = os.open(self.lock, os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.addCleanup(os.close, fd)

    def test_reconnect_app_running_but_silent(self):
        # An older build (no status of its own), or one too busy to write it.
        self.hold_lock()
        result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("does not answer here", result.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.state, "request.json")))
        self.assert_no_ssh()

    def test_fresh_status_without_the_lock_is_not_running(self):
        # A crash leaves a fresh status behind for up to 3 minutes.
        with FakeApp(self.state, lock=self.lock, holds_lock=False) as app:
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("not running", result.stderr)
        self.assertEqual(app.requests, [])

    def test_the_lock_is_only_looked_at(self):
        result = self.run_cli("auto-connect")
        self.assertEqual(result.returncode, 0)
        self.assertFalse(os.path.exists(self.lock), "the command never creates the app's lock")
        # Held: the command sees it without taking it, so an app that starts
        # meanwhile never finds it taken by the command.
        self.hold_lock()
        result = self.run_cli("status")
        self.assertIn("does not answer here", result.stdout)

    def test_a_lock_that_cannot_be_looked_at_changes_nothing(self):
        # A folder where the lock file goes: whether an app runs is unknown.
        os.makedirs(self.lock)
        with open(self.prefs_path(), "w") as fh:
            json.dump({"reconnectWhileAway": False}, fh)
        before = self.prefs_text()
        result = self.run_cli("auto-connect", "away", "on")
        self.assertEqual(result.returncode, 75)
        self.assertIn("cannot tell", result.stderr)
        self.assertEqual(self.prefs_text(), before, "an app may be running: its preferences are left alone")
        result = self.run_cli("reconnect")
        self.assertEqual(result.returncode, 75)
        self.assertIn("cannot tell", result.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.state, "request.json")))
        shown = self.run_cli("auto-connect")
        self.assertEqual(shown.returncode, 0)
        self.assertIn("cannot tell", shown.stdout)

    def test_reconnect_stale_status(self):
        # Nothing holds the lock: not running.
        with FakeApp(self.state, lock=self.lock, stale=True, holds_lock=False) as app:
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("not running", result.stderr)
        self.assertEqual(app.requests, [])
        # The lock held: running, but not answering here.
        with FakeApp(self.state, lock=self.lock, stale=True) as app:
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("does not answer here", result.stderr)
        self.assertEqual(app.requests, [])

    def test_reconnect_accepted(self):
        answer = lambda request: {"result": "accepted",
                                  "message": "Signing in to Calder: approve the Duo push on your phone.",
                                  "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, lock=self.lock, answer=answer) as app:
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("approve the Duo push on your phone", result.stdout)
        self.assertEqual(len(app.requests), 1)
        self.assertEqual(app.requests[0]["kind"], "reconnect")
        self.assertEqual(app.requests[0]["version"], 1)
        self.assertEqual(app.requests[0]["clusters"], ["calder"])
        self.assertNotIn("nowInQuietHours", app.requests[0], "quiet hours hold unless the user asked now")
        self.assertEqual(app.request_modes[0], 0o600)
        self.assertNotIn("password", json.dumps(app.requests[0]).lower())
        self.assert_no_ssh()

    def test_reconnect_default_is_every_dropped_cluster(self):
        with FakeApp(self.state, lock=self.lock, answer=lambda request: {"result": "nothing-to-do", "message": "Nothing to sign in."}) as app:
            result = self.run_cli("reconnect")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(app.requests[0]["clusters"], [])

    def test_reconnect_already_up(self):
        answer = lambda request: {"result": "already-up", "message": "AIRE is already signed in.", "clusters": {"aire": "already-up"}}
        with FakeApp(self.state, lock=self.lock, answer=answer):
            result = self.run_cli("reconnect", "aire")
        self.assertEqual(result.returncode, 0)
        self.assertIn("already signed in", result.stdout)

    def test_reconnect_refused(self):
        answer = lambda request: {"result": "refused", "message": "Asked less than 2 minutes ago: try again after 14:37."}
        with FakeApp(self.state, lock=self.lock, answer=answer):
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("less than 2 minutes ago", result.stderr)

    def test_reconnect_no_answer_withdraws_the_request(self):
        with FakeApp(self.state, lock=self.lock, answers=False):
            result = self.run_cli("reconnect", "calder")
            self.assertEqual(result.returncode, 75)
            self.assertIn("taken back unread, so nothing was asked of it", result.stderr)
            self.assertFalse(os.path.exists(os.path.join(self.state, "request.json")),
                             "an unanswered request must not wait for a later launch")
            self.assertEqual([name for name in os.listdir(self.state) if name.startswith("request.json")], [])

    def test_reconnect_taken_but_unanswered_never_claims_nothing_was_asked(self):
        with FakeApp(self.state, lock=self.lock, takes_silently=True) as app:
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertEqual(len(app.requests), 1)
        self.assertNotIn("nothing was asked", result.stderr)
        self.assertIn("took the request but did not answer", result.stderr)
        self.assertIn("may have started", result.stderr)

    def test_auto_connect_taken_but_unanswered(self):
        with FakeApp(self.state, lock=self.lock, takes_silently=True):
            result = self.run_cli("auto-connect", "retry", "60")
        self.assertEqual(result.returncode, 75)
        self.assertIn("may have been made", result.stderr)

    def test_the_command_waits_longer_than_the_app_may_act(self):
        # The app starts nothing for a request older than its deadline; the
        # command's default wait for an answer must be longer.
        import importlib.util
        import re
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("hpc_session_app_probe", os.path.join(SCRIPTS, "hpc_session_app.py"))
        module = importlib.util.module_from_spec(spec)
        saved = os.environ.pop("HPC_APP_ANSWER_TIMEOUT", None)
        try:
            spec.loader.exec_module(module)
        finally:
            if saved is not None:
                os.environ["HPC_APP_ANSWER_TIMEOUT"] = saved
        with open(os.path.join(os.path.dirname(SCRIPTS), "Sources", "AIREMonitorApp", "AppStateChannel.swift")) as fh:
            swift = fh.read()
        deadline = float(re.search(r"static let requestDeadline: TimeInterval = ([0-9.]+)", swift).group(1))
        lifetime = float(re.search(r"static let requestLifetime: TimeInterval = ([0-9.]+)", swift).group(1))
        self.assertGreater(module.ANSWER_TIMEOUT, deadline + 10)
        self.assertLess(lifetime, deadline)

    def test_reconnect_wait_until_up(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, lock=self.lock, answer=answer) as app:
            threading.Timer(1.0, lambda: app.live.update(calder=True)).start()
            result = self.run_cli("reconnect", "calder", "--wait=10")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Signed in: calder", result.stdout)

    def test_reconnect_wait_gives_up(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, lock=self.lock, answer=answer):
            result = self.run_cli("reconnect", "calder", "--wait=1")
        self.assertEqual(result.returncode, 75)
        self.assertIn("gave up", result.stderr)
        self.assertIn("Duo push not answered", result.stderr)

    def test_reconnect_wait_stops_as_soon_as_the_sign_in_ended(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, lock=self.lock, answer=answer) as app:
            def declined():
                while not app.requests:
                    time.sleep(0.05)
                app.report = {"id": app.requests[0]["id"], "clusters": {"calder": "declined"}}
            threading.Thread(target=declined, daemon=True).start()
            started = time.time()
            result = self.run_cli("reconnect", "calder", "--wait=60")
        self.assertEqual(result.returncode, 75)
        self.assertLess(time.time() - started, 20, "it stopped at the decline, not at the deadline")
        self.assertIn("the Duo push was declined", result.stderr)

    def test_reconnect_wait_stops_when_the_password_cannot_be_read(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, lock=self.lock, answer=answer) as app:
            def unreadable():
                while not app.requests:
                    time.sleep(0.05)
                app.report = {"id": app.requests[0]["id"], "clusters": {"calder": "password-unreadable"}}
            threading.Thread(target=unreadable, daemon=True).start()
            started = time.time()
            result = self.run_cli("reconnect", "calder", "--wait=60")
        self.assertEqual(result.returncode, 75)
        self.assertLess(time.time() - started, 20)
        self.assertIn("could not be read without asking", result.stderr)

    def test_reconnect_wait_ignores_another_requests_report(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, lock=self.lock, answer=answer) as app:
            app.report = {"id": "an-earlier-request", "clusters": {"calder": "declined"}}
            result = self.run_cli("reconnect", "calder", "--wait=1")
        self.assertEqual(result.returncode, 75)
        self.assertIn("gave up", result.stderr)

    def test_reconnect_partly_taken_is_not_done(self):
        answer = lambda request: {"result": "accepted",
                                  "message": "Signing in to AIRE. The old Calder session could not be checked.",
                                  "clusters": {"aire": "accepted", "calder": "unchecked"}}
        with FakeApp(self.state, lock=self.lock, answer=answer):
            result = self.run_cli("reconnect")
        self.assertEqual(result.returncode, 75)
        self.assertIn("could not be checked", result.stderr)

    def test_reconnect_unknown_answer_is_not_done(self):
        with FakeApp(self.state, lock=self.lock, answer=lambda request: {"result": "perhaps", "message": "?"}):
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("does not know", result.stderr)

    def test_reconnect_now_in_quiet_hours_is_passed_on(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, lock=self.lock, answer=answer) as app:
            result = self.run_cli("reconnect", "calder", "--now-in-quiet-hours")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIs(app.requests[0]["nowInQuietHours"], True)

    def test_reconnect_refused_in_quiet_hours(self):
        answer = lambda request: {"result": "refused", "message": "Quiet hours until 08:00: no Duo push is sent while you may be asleep."}
        with FakeApp(self.state, lock=self.lock, answer=answer):
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("Quiet hours until 08:00", result.stderr)

    def test_reconnect_usage(self):
        for args in (["reconnect", "rash"], ["reconnect", "--wait=soon"], ["reconnect", "../aire"]):
            result = self.run_cli(*args)
            self.assertEqual(result.returncode, 64, args)

    # --- auto-connect ------------------------------------------------------

    def prefs_path(self):
        return os.path.join(self.root, ".runtime", "preferences.json")

    def prefs_text(self):
        with open(self.prefs_path()) as fh:
            return fh.read()

    def test_auto_connect_edits_preferences_while_the_app_is_not_running(self):
        with open(self.prefs_path(), "w") as fh:
            json.dump({"username": "someone", "rememberInKeychain": True, "clusters": {"aire": {"enabled": True, "hostname": ""}}}, fh)
        os.chmod(self.prefs_path(), 0o644)
        for args in (["on"], ["away", "on"], ["quiet", "00:00", "08:00"], ["retry", "30"]):
            result = self.run_cli("auto-connect", *args)
            self.assertEqual(result.returncode, 0, (args, result.stderr))
            self.assertIn("saved for its next launch", result.stdout)
        with open(self.prefs_path()) as fh:
            prefs = json.load(fh)
        self.assertTrue(prefs["reconnectAutomatically"])
        self.assertTrue(prefs["reconnectWhileAway"])
        self.assertTrue(prefs["shareSessions"])
        self.assertEqual(prefs["quietHours"], {"isEnabled": True, "start": 0, "end": 480})
        self.assertEqual(prefs["retryWaitMinutes"], 30)
        # Everything else kept, and the file's mode.
        self.assertEqual(prefs["username"], "someone")
        self.assertTrue(prefs["rememberInKeychain"])
        self.assertEqual(stat.S_IMODE(os.stat(self.prefs_path()).st_mode), 0o644)
        result = self.run_cli("auto-connect", "quiet", "off")
        with open(self.prefs_path()) as fh:
            prefs = json.load(fh)
        self.assertEqual(prefs["quietHours"], {"isEnabled": False, "start": 0, "end": 480})
        shown = self.run_cli("auto-connect")
        self.assertEqual(shown.returncode, 0)
        self.assertIn("Also while I'm away:        on", shown.stdout)
        self.assertIn("Quiet hours:                off", shown.stdout)
        self.assertIn("Try again after:            30 min", shown.stdout)
        self.assertIn("not running", shown.stdout)
        self.assert_no_ssh()

    def test_auto_connect_app_running_but_silent_changes_nothing(self):
        with open(self.prefs_path(), "w") as fh:
            json.dump({"reconnectWhileAway": False}, fh)
        before = self.prefs_text()
        self.hold_lock()
        result = self.run_cli("auto-connect", "away", "on")
        self.assertEqual(result.returncode, 75)
        self.assertIn("does not answer here", result.stderr)
        self.assertIn("Nothing was changed", result.stderr)
        self.assertEqual(self.prefs_text(), before, "a running app would save its own settings over an edit")
        shown = self.run_cli("auto-connect")
        self.assertEqual(shown.returncode, 0)
        self.assertIn("running but not answering here", shown.stdout)

    def test_auto_connect_on_with_away_turns_sharing_on(self):
        with open(self.prefs_path(), "w") as fh:
            json.dump({"reconnectAutomatically": False, "reconnectWhileAway": True, "shareSessions": False}, fh)
        result = self.run_cli("auto-connect", "on")
        self.assertEqual(result.returncode, 0, result.stderr)
        with open(self.prefs_path()) as fh:
            prefs = json.load(fh)
        self.assertEqual((prefs["reconnectAutomatically"], prefs["reconnectWhileAway"], prefs["shareSessions"]),
                         (True, True, True))
        # Off leaves sharing as it is.
        self.run_cli("auto-connect", "off")
        with open(self.prefs_path()) as fh:
            self.assertTrue(json.load(fh)["shareSessions"])

    def loosening(self, before, *args):
        with open(self.prefs_path(), "w") as fh:
            json.dump(before, fh)
        result = self.run_cli("auto-connect", *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = [line for line in result.stdout.splitlines() if line.startswith("Now allowed:")]
        self.assertLessEqual(len(lines), 1, "one plain line")
        return lines[0] if lines else None

    def test_auto_connect_says_what_a_looser_setting_now_allows(self):
        line = self.loosening({"reconnectAutomatically": True, "reconnectWhileAway": False}, "away", "on")
        self.assertIn("Duo pushes while you are away from the Mac", line)
        line = self.loosening({"reconnectAutomatically": False}, "on")
        self.assertIn("signing in again by itself after a drop", line)
        line = self.loosening({}, "quiet", "01:00", "08:00")
        self.assertEqual(line, "Now allowed: Duo pushes between 00:00–01:00, no longer quiet hours.")
        line = self.loosening({}, "quiet", "off")
        self.assertIn("between 00:00–08:00", line)
        line = self.loosening({"quietHours": {"isEnabled": True, "start": 1380, "end": 120}}, "quiet", "00:30", "01:00")
        self.assertIn("between 23:00–00:30 and 01:00–02:00", line)
        line = self.loosening({"retryWaitMinutes": 15}, "retry", "5")
        self.assertIn("the next push 5 min after an unanswered one (was 15 min)", line)
        # Stricter, or no change: nothing to say.
        self.assertIsNone(self.loosening({}, "quiet", "23:00", "08:00"))
        self.assertIsNone(self.loosening({"reconnectWhileAway": True}, "away", "off"))
        self.assertIsNone(self.loosening({"retryWaitMinutes": 15}, "retry", "30"))
        self.assertIsNone(self.loosening({"reconnectAutomatically": True}, "on"))

    def test_auto_connect_through_the_app_says_what_it_now_allows(self):
        def answer(request):
            settings = {"reconnectAutomatically": True, "reconnectWhileAway": True,
                        "quietHours": {"isEnabled": True, "start": 0, "end": 480},
                        "retryWaitMinutes": 15, "shareSessions": True}
            settings.update({k: v for k, v in request["settings"].items() if k != "quietHours"})
            return {"result": "accepted", "message": "Saved.", "settings": settings, "readiness": "armed"}
        with FakeApp(self.state, lock=self.lock, answer=answer):
            result = self.run_cli("auto-connect", "retry", "5")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Now allowed: the next push 5 min after an unanswered one (was 15 min).", result.stdout)

    def test_auto_connect_rejects_bad_values_and_changes_nothing(self):
        with open(self.prefs_path(), "w") as fh:
            json.dump({"retryWaitMinutes": 15}, fh)
        before = self.prefs_text()
        for args in (["retry", "7"], ["retry", "15m"], ["quiet", "24:00", "08:00"], ["quiet", "7:00", "08:00"],
                     ["quiet", "00:00"], ["away"], ["maybe"]):
            result = self.run_cli("auto-connect", *args)
            self.assertEqual(result.returncode, 64, args)
        self.assertEqual(self.prefs_text(), before)

    def test_auto_connect_goes_through_the_running_app(self):
        def answer(request):
            settings = {"reconnectAutomatically": True, "reconnectWhileAway": True,
                        "quietHours": {"isEnabled": True, "start": 0, "end": 480},
                        "retryWaitMinutes": 15, "shareSessions": True}
            settings.update({k: v for k, v in request["settings"].items() if k != "quietHours"})
            return {"result": "accepted", "message": "Saved.", "settings": settings, "readiness": "armed"}
        with open(self.prefs_path(), "w") as fh:
            json.dump({"retryWaitMinutes": 15}, fh)
        before = self.prefs_text()
        with FakeApp(self.state, lock=self.lock, answer=answer) as app:
            result = self.run_cli("auto-connect", "retry", "60")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(app.requests[0]["kind"], "settings")
        self.assertEqual(app.requests[0]["settings"], {"retryWaitMinutes": 60})
        self.assertIn("Try again after:            60 min", result.stdout)
        self.assertIn("Armed:                      armed", result.stdout)
        self.assertEqual(self.prefs_text(), before, "the running app saves; the command never edits under it")

    def test_auto_connect_refused_by_the_app_is_not_done(self):
        answer = lambda request: {"result": "refused", "message": "Quiet hours are minutes 0 to 1439."}
        with FakeApp(self.state, lock=self.lock, answer=answer):
            result = self.run_cli("auto-connect", "retry", "60")
        self.assertEqual(result.returncode, 75)
        self.assertIn("Quiet hours", result.stderr)

    def test_auto_connect_without_a_preferences_folder_is_not_done(self):
        shutil.rmtree(os.path.join(self.root, ".runtime"))
        result = self.run_cli("auto-connect", "on")
        self.assertEqual(result.returncode, 75)
        self.assertIn("no preferences folder", result.stderr)

    def test_a_file_that_cannot_be_written_is_said_plainly(self):
        runtime = os.path.join(self.root, ".runtime")
        os.chmod(runtime, 0o500)
        try:
            result = self.run_cli("auto-connect", "on")
        finally:
            os.chmod(runtime, 0o700)
        self.assertEqual(result.returncode, 75)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("could not do that", result.stderr)

    def test_auto_connect_app_not_answering_changes_nothing(self):
        with open(self.prefs_path(), "w") as fh:
            json.dump({"retryWaitMinutes": 15}, fh)
        before = self.prefs_text()
        with FakeApp(self.state, lock=self.lock, answers=False):
            result = self.run_cli("auto-connect", "retry", "60")
        self.assertEqual(result.returncode, 75)
        self.assertEqual(self.prefs_text(), before)

    # --- status ------------------------------------------------------------

    def test_status_lines(self):
        with FakeApp(self.state, lock=self.lock):
            result = self.run_cli("status")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("auto-connect: Away sign-in on · quiet hours 00:00–08:00", result.stdout)
        self.assertIn("calder   Duo push not answered, next try 14:35", result.stdout)
        self.assertIn("aire     signed in", result.stdout)
        self.assert_no_ssh()
        result = self.run_cli("status")
        self.assertIn("auto-connect: unknown (Leeds HPC Monitor is not running)", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
