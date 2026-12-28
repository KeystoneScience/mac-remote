"""See README.md for the disposable display test command."""
import http.client
import json
import os
import threading
import unittest
from unittest.mock import patch

from agent import Server, run


class AgentTest(unittest.TestCase):
    def setUp(self):
        self.server = Server("127.0.0.1", 0, "127.0.0.1", "test")
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def request(self, path, body=None, auth="Bearer test"):
        client = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        self.addCleanup(client.close)
        client.request("GET" if body is None else "POST", path, None if body is None else json.dumps(body),
                       {"Authorization":auth})
        response = client.getresponse()
        self.addCleanup(response.close)
        return response

    def test_status(self):
        self.assertEqual(self.request("/status", auth="").status, 401)
        self.assertEqual(self.request("/status", auth="Bearer invalid").status, 401)
        self.assertFalse(self.server.verify_request(None, ("192.168.1.2", 123)))
        info = json.load(self.request("/status"))
        self.assertEqual(info["platform"], "linux")
        self.assertGreater(info["diskTotalBytes"], 0)
        self.assertEqual(self.request("/volume/set?level=101", {}).status, 400)
        self.assertEqual(self.request("/volume/set?level=20").status, 404)
        self.assertEqual(self.request("/nowplaying").status, 200)
        with patch("agent.run", return_value="Volume: 0.32 [MUTED]") as call:
            info = json.load(self.request("/volume/set?level=32", {}))
            self.assertEqual(info["volume"], 32)
            self.assertTrue(info["muted"])
            call.assert_any_call("wpctl", "set-volume", "-l", "1", "@DEFAULT_AUDIO_SINK@", "32%")

    def test_linux_routes(self):
        self.assertEqual(self.request("/linux/monitor/summary", auth="").status, 401)
        self.assertEqual(self.request("/linux/monitor/summary", {}).status, 404)
        self.assertEqual(self.request("/linux/monitor/summary").status, 200)
        self.assertEqual(self.request("/linux/no-such-route").status, 404)
        self.assertEqual(self.request("/linux/services/action", []).status, 400)
        self.assertEqual(self.request("/linux/power/action", {"x": "a" * 65536}).status, 413)

    def test_headless(self):
        with patch.dict(os.environ, MACREMOTE_DESKTOP="headless"):
            self.assertEqual(self.request("/remote/input", {"type":"click"}).status, 404)
            self.assertEqual(self.request("/screenshot").status, 404)

    @unittest.skipUnless(os.getenv("MACREMOTE_TEST_DISPLAY"), "requires a disposable Xvfb")
    def test_desktop(self):
        with patch.dict(os.environ, MACREMOTE_DESKTOP="virtual"):
            self.assertEqual(self.request("/remote/session").status, 404)
            self.assertEqual(self.request("/screenshot").read()[:2], b"\xff\xd8")
            stream = self.request("/remote/stream")
            for _ in range(2):
                self.assertEqual(stream.readline(), b"--frame\r\n")
                self.assertIn(b"image/jpeg", stream.readline())
                count = int(stream.readline().split(b":")[1])
                self.assertEqual(stream.readline(), b"\r\n")
                self.assertTrue(stream.read(count).endswith(b"\xff\xd9"))
                self.assertEqual(stream.readline(), b"\r\n")
            for event in [dict(type="move",x=0,y=0), dict(type="moveRelative",dx=35,dy=15),
                          dict(type="keyPress",keyCode=124,modifiers=["function","numericPad"]),
                          dict(type="text",text="hello world"), dict(type="click"),
                          dict(type="down",modifiers=["shift"]), dict(type="up")]:
                self.assertEqual(self.request("/remote/input", event).status, 200)
            self.assertIn("X=35\nY=15", run("xdotool", "getmouselocation", "--shell"))


class PhysicalConsoleTest(unittest.TestCase):
    def session(self, **changes):
        import console
        values = dict(User=str(os.getuid()), Type="x11", Remote="no", Active="yes",
                      Class="user", Seat="seat0", Display=":0")
        values.update(changes)
        replies = ["1", "\n".join(f"{k}={v}" for k,v in values.items()),
                   "DISPLAY=:0\nXAUTHORITY=/run/user/test/Xauthority"]
        with patch("console.read", side_effect=replies):
            return console.physical_session()

    def test_seat(self):
        self.assertEqual(self.session(), ("1", ":0", "/run/user/test/Xauthority"))
        for changes in [dict(Type="tty"), dict(Type="wayland"), dict(Remote="yes"),
                        dict(User="-1"), dict(Active="no"), dict(Class="greeter"),
                        dict(Seat=""), dict(Display="localhost:10.0")]:
            self.assertIsNone(self.session(**changes))

    def test_no_display_fallback(self):
        import console
        with patch.dict(os.environ, DISPLAY=":99", XAUTHORITY="/tmp/test"):
            with patch("console.subprocess.run", side_effect=OSError):
                env = console.environment(self.session())
                self.assertEqual(env["MACREMOTE_DESKTOP"], "headless")
                self.assertNotIn("DISPLAY", env)
                self.assertNotIn("XAUTHORITY", env)
