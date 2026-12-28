import os
import subprocess
import unittest
from unittest.mock import patch

import terminal_api


class TerminalAPITest(unittest.TestCase):
    def catalog(self):
        return terminal_api.handle("GET", "/linux/terminal/actions", {}, None)

    def report(self, steps):
        return terminal_api.handle("POST", "/linux/terminal/run", {}, {"steps": steps})["results"]

    @patch("terminal_api.Path.read_text")
    def test_only_public_host_keys(self, read):
        read.side_effect = ["ssh-ed25519 abc comment", "ecdsa-sha2-nistp256 xyz comment"]
        self.assertEqual(self.catalog()["hostKeys"], ["ssh-ed25519 abc", "ecdsa-sha2-nistp256 xyz"])
        read.side_effect = [PermissionError(), "malformed"]
        self.assertEqual(self.catalog()["hostKeys"], [])

    @patch("terminal_api.Path.is_file")
    def test_login_policy(self, is_file):
        for enabled in (True, False):
            is_file.return_value = enabled
            self.assertIs(self.catalog()["keyOnly"], enabled)
            self.assertEqual(terminal_api.login_settings()["keyOnly"], enabled)

    def test_catalog(self):
        with patch.dict(os.environ, MACREMOTE_SSH_PORT="2222"):
            info = self.catalog()
            self.assertEqual(info["port"], 2222)
            self.assertTrue(info["user"])
            self.assertTrue(all(set(check) == {"id", "name"} for check in info["checks"]))
            self.assertEqual({check["id"] for check in info["checks"]}, set(terminal_api.REPORTS))
        for invalid in ("65536", "0", "-1", "abc"):
            with patch.dict(os.environ, MACREMOTE_SSH_PORT=invalid):
                self.assertEqual(self.catalog()["port"], 22)

    @patch("terminal_api.subprocess.run")
    def test_validates_all_steps_before_running(self, run):
        for steps in (None, "uptime", {}, [], [42], [{}], ["uptime", "unknown"], ["memory"] * 2,
                      list(terminal_api.REPORTS)[:5]):
            with self.assertRaises(ValueError):
                self.report(steps)
        for query, body in [({"args": ["help"]}, {"steps": ["uptime"]}),
                            ({}, {"steps": ["uptime"], "extra": 0})]:
            with self.assertRaises(ValueError):
                terminal_api.handle("POST", "/linux/terminal/run", query, body)
        self.assertIsNone(terminal_api.handle("GET", "/linux/terminal/run", {}, None))
        self.assertIsNone(terminal_api.handle("POST", "/linux/terminal/actions", {}, {}))
        self.assertIsNone(terminal_api.handle("GET", "/status", {}, None))
        run.assert_not_called()

    @patch("terminal_api.subprocess.run")
    def test_order_and_limits(self, run):
        run.side_effect = [subprocess.CompletedProcess([], 0, stdout=b"example\n" * 20),
                           subprocess.CompletedProcess([], 0, stdout=b"X" * 9000)]
        result = self.report(["cpu", "timers"])
        self.assertEqual(len(result[0]["output"].splitlines()), 11)
        self.assertEqual(len(result[1]["output"]), terminal_api.MAX_CHARS + 2)
        for call, key in zip(run.call_args_list, ("cpu", "timers")):
            self.assertEqual(call.args[0], terminal_api.REPORTS[key][1])
            self.assertFalse(call.kwargs.get("shell"))
            self.assertEqual(call.kwargs["timeout"], 2)

    @patch("terminal_api.subprocess.run")
    def test_partial_failure(self, run):
        run.side_effect = [FileNotFoundError(), subprocess.TimeoutExpired("uptime", 2),
                           subprocess.CompletedProcess([], 1, stdout=b"failure"),
                           subprocess.CompletedProcess([], 0, stdout=b"good\n")]
        result = self.report(["storage", "uptime", "services", "memory"])
        self.assertTrue(all("error" in row for row in result[:3]))
        self.assertEqual(result[3]["output"], "good")
