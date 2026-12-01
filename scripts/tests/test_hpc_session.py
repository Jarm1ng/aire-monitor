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
    """Writes the status, answers requests with `answer(request) -> dict`."""

    def __init__(self, folder, answer=None, live=None, stale=False, answers=True):
        self.folder = folder
        self.answer = answer or (lambda request: {"result": "accepted", "message": "ok"})
        self.live = dict(live or {"aire": True, "calder": False})
        self.stale = stale
        self.answers = answers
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
                if request is not None and self.answers:
                    os.unlink(request_path)
                    self.requests.append(request)
                    self.request_modes.append(mode)
                    response = dict(self.answer(request), id=request["id"])
                    with open(os.path.join(self.folder, "response.json"), "w") as fh:
                        json.dump(response, fh)
            time.sleep(0.05)

    def __enter__(self):
        self.write_status()
        self._thread.start()
        return self

    def __exit__(self, *exc):
        self._stop.set()
        self._thread.join()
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

    def test_reconnect_stale_status_is_not_running(self):
        with FakeApp(self.state, stale=True) as app:
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("not running", result.stderr)
        self.assertEqual(app.requests, [])

    def test_reconnect_accepted(self):
        answer = lambda request: {"result": "accepted",
                                  "message": "Signing in to Calder: approve the Duo push on your phone.",
                                  "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, answer=answer) as app:
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("approve the Duo push on your phone", result.stdout)
        self.assertEqual(len(app.requests), 1)
        self.assertEqual(app.requests[0]["kind"], "reconnect")
        self.assertEqual(app.requests[0]["clusters"], ["calder"])
        self.assertEqual(app.request_modes[0], 0o600)
        self.assertNotIn("password", json.dumps(app.requests[0]).lower())
        self.assert_no_ssh()

    def test_reconnect_default_is_every_dropped_cluster(self):
        with FakeApp(self.state, answer=lambda request: {"result": "nothing-to-do", "message": "Nothing to sign in."}) as app:
            result = self.run_cli("reconnect")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(app.requests[0]["clusters"], [])

    def test_reconnect_already_up(self):
        answer = lambda request: {"result": "already-up", "message": "AIRE is already signed in.", "clusters": {"aire": "already-up"}}
        with FakeApp(self.state, answer=answer):
            result = self.run_cli("reconnect", "aire")
        self.assertEqual(result.returncode, 0)
        self.assertIn("already signed in", result.stdout)

    def test_reconnect_refused(self):
        answer = lambda request: {"result": "refused", "message": "Asked less than 2 minutes ago: try again after 14:37."}
        with FakeApp(self.state, answer=answer):
            result = self.run_cli("reconnect", "calder")
        self.assertEqual(result.returncode, 75)
        self.assertIn("less than 2 minutes ago", result.stderr)

    def test_reconnect_no_answer_withdraws_the_request(self):
        with FakeApp(self.state, answers=False):
            result = self.run_cli("reconnect", "calder")
            self.assertEqual(result.returncode, 75)
            self.assertIn("did not answer", result.stderr)
            self.assertFalse(os.path.exists(os.path.join(self.state, "request.json")),
                             "an unanswered request must not wait for a later launch")

    def test_reconnect_wait_until_up(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, answer=answer) as app:
            threading.Timer(1.0, lambda: app.live.update(calder=True)).start()
            result = self.run_cli("reconnect", "calder", "--wait=10")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Signed in: calder", result.stdout)

    def test_reconnect_wait_gives_up(self):
        answer = lambda request: {"result": "accepted", "message": "Signing in to Calder.", "clusters": {"calder": "accepted"}}
        with FakeApp(self.state, answer=answer):
            result = self.run_cli("reconnect", "calder", "--wait=1")
        self.assertEqual(result.returncode, 75)
        self.assertIn("gave up", result.stderr)
        self.assertIn("Duo push not answered", result.stderr)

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
        with FakeApp(self.state, answer=answer) as app:
            result = self.run_cli("auto-connect", "retry", "60")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(app.requests[0]["kind"], "settings")
        self.assertEqual(app.requests[0]["settings"], {"retryWaitMinutes": 60})
        self.assertIn("Try again after:            60 min", result.stdout)
        self.assertIn("Armed:                      armed", result.stdout)
        self.assertEqual(self.prefs_text(), before, "the running app saves; the command never edits under it")

    def test_auto_connect_app_not_answering_changes_nothing(self):
        with open(self.prefs_path(), "w") as fh:
            json.dump({"retryWaitMinutes": 15}, fh)
        before = self.prefs_text()
        with FakeApp(self.state, answers=False):
            result = self.run_cli("auto-connect", "retry", "60")
        self.assertEqual(result.returncode, 75)
        self.assertEqual(self.prefs_text(), before)

    # --- status ------------------------------------------------------------

    def test_status_lines(self):
        with FakeApp(self.state):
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
