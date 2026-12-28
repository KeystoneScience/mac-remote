"""Read and mutation tests. All systemctl and logind calls are mocked."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import call, patch

import services_api as api


class ServicesTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name).resolve()
        self.units = self.home / ".config/systemd/user"
        self.units.mkdir(parents=True)
        self.allow = self.home / ".config/macremote/services.allow"
        self.allow.parent.mkdir()
        self.unit = self.units / "t3code.service"
        self.unit.touch(mode=0o600)
        home = patch.object(Path, "home", return_value=self.home)
        home.start()
        self.addCleanup(home.stop)
        commands = patch.object(api, "_run")
        self.run = commands.start()
        self.addCleanup(commands.stop)

    def properties(self, name="t3code.service", **changes):
        fields = dict(Id=name, FragmentPath=self.units / name, ActiveState="active",
                      SubState="running", LoadState="loaded", CanStart="yes", CanStop="yes",
                      RefuseManualStart="no", RefuseManualStop="no")
        fields.update(changes)
        return "\n".join(f"{k}={v}" for k,v in fields.items())

    def action(self, action="restart", name="t3code.service", confirmed=True):
        return api.handle("POST", "/linux/services/action", {}, dict(name=name, action=action,
                                                                     confirmed=confirmed))

    def test_list(self):
        rows = [dict(unit=name, active="active", sub="running", load="loaded")
                for name in ["macremote.service", "dbus.service", "t3code.service"]]
        queue = "m4-video-queue.service"
        # Linux installations may link the queue unit to a project under the user's home.
        target = self.home / queue
        target.touch(mode=0o600)
        (self.units / queue).symlink_to(target)
        self.run.side_effect = [json.dumps(rows), self.properties(queue, FragmentPath=target,
                                ActiveState="inactive", SubState="dead", TriggeredBy="m4-video-queue.path",
                                Type="oneshot"), self.properties()]
        services = api.handle("GET", "/linux/services/list", {}, {})["services"]
        by_name = {u["name"]: u for u in services}
        self.assertEqual(by_name[queue]["actions"], ["start"])
        self.assertEqual(by_name[queue]["triggers"], ["m4-video-queue.path"])
        self.assertEqual(by_name["t3code.service"]["actions"], ["restart", "stop"])
        for name in ["macremote.service", "dbus.service"]:
            self.assertFalse(by_name[name]["managed"])
            self.assertEqual(by_name[name]["actions"], [])
        self.assertNotIn(str(self.home), json.dumps(services))

    def test_confirmed_change_checks_unit_first(self):
        self.run.return_value = self.properties()
        self.assertEqual(self.action(), {"accepted": True})
        self.assertEqual(self.run.call_count, 2)
        self.run.assert_called_with(*api._USER_CTL, "--no-block", "restart", "--", "t3code.service")
        self.run.return_value = self.properties(ActiveState="inactive")
        self.action("start")
        self.run.assert_called_with(*api._USER_CTL, "--no-block", "start", "--", "t3code.service")

    def test_requires_approval_and_confirmation(self):
        for name in ["dbus.service", "macremote.service", "ssh-agent.service", "other.service",
                     "--all", "../t3code.service", "t3code.service\n", [], None]:
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.action(name=name)
        for confirmed in [False, 1, "true", None]:
            with self.assertRaises(ValueError):
                self.action(confirmed=confirmed)
        with self.assertRaises(ValueError):
            self.action(action="enable")
        self.assertIsNone(api.handle("GET", "/linux/services/action", {}, {}))
        self.run.assert_not_called()

    def test_per_user_approved_units(self):
        self.allow.write_text("local.service\nmacremote.service\npipewire.service\n*.service\n")
        self.assertEqual(api._approved(), {"local.service"})
        with self.assertRaises(ValueError):
            self.action()
        with self.assertRaises(ValueError):
            self.action(name="local.service")
        self.run.assert_not_called()
        (self.units / "local.service").touch(mode=0o600)
        self.run.return_value = self.properties("local.service")
        self.action("stop", "local.service")
        self.run.assert_called_with(*api._USER_CTL, "--no-block", "stop", "--", "local.service")

    def test_symlink_outside_home_is_read_only(self):
        with tempfile.TemporaryDirectory() as outside:
            target = Path(outside) / "m4-video-queue.service"
            target.touch(mode=0o600)
            (self.units / target.name).symlink_to(target)
            with self.assertRaises(ValueError):
                self.action(name=target.name)
            self.run.assert_not_called()

    def test_disallowed_state_or_identity(self):
        for changed in [dict(Id="dbus.service"), dict(FragmentPath="/usr/lib/systemd/user/t3code.service"),
                        dict(LoadState="masked"), dict(CanStop="no"), dict(RefuseManualStart="yes"),
                        dict(RefuseManualStop="yes"), dict(ActiveState="inactive")]:
            self.run.reset_mock()
            self.run.return_value = self.properties(**changed)
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                self.action()
            self.assertEqual(self.run.call_count, 1)

    def test_failure_does_not_repeat_or_report_success(self):
        self.run.side_effect = [self.properties(), subprocess.TimeoutExpired("systemctl", 3)]
        with self.assertRaisesRegex(ValueError, "confirm"):
            self.action()
        self.assertEqual(self.run.call_count, 2)


class PowerTest(unittest.TestCase):
    def setUp(self):
        calls = patch.object(api, "_logind")
        self.login = calls.start()
        self.addCleanup(calls.stop)

    @staticmethod
    def action(name="suspend", confirmed=True):
        return api.handle("POST", "/linux/power/action", {}, dict(action=name, confirmed=confirmed))

    def test_status_reads_only(self):
        self.login.side_effect = ['{"data":["yes"]}', '{"data":["challenge"]}', OSError()]
        self.assertEqual(api.handle("GET", "/linux/power/status", {}, {})["capabilities"],
                         {"suspend": "yes", "restart": "challenge", "shutdown": "unknown"})
        self.assertEqual(self.login.call_args_list, [call("CanSuspend"), call("CanReboot"),
                                                     call("CanPowerOff")])

    def test_no_action_without_explicit_confirmation(self):
        with self.assertRaises(ValueError):
            self.action(confirmed=False)
        with self.assertRaises(ValueError):
            self.action("poweroff")
        self.assertIsNone(api.handle("GET", "/linux/power/action", {}, {"action": "shutdown"}))
        self.login.assert_not_called()

    def test_fail_closed(self):
        for answer in ["no", "challenge", "na", "unknown", "something else", None]:
            self.login.reset_mock()
            self.login.return_value = json.dumps({"data": [answer]})
            with self.subTest(answer=answer), self.assertRaises(ValueError):
                self.action()
            self.login.assert_called_once_with("CanSuspend")

    def test_rechecks_authorization_and_never_prompts(self):
        for name, method in [("restart", "Reboot"), ("shutdown", "PowerOff"), ("suspend", "Suspend")]:
            self.login.reset_mock()
            self.login.side_effect = ['{"data":["yes"]}', ""]
            self.assertEqual(self.action(name), {"accepted": True})
            self.assertEqual(self.login.call_args_list, [call("Can" + method), call(method, "b", "false")])
