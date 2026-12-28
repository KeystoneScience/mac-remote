"""Mac Remote HTTP agent for Linux. Run as the desktop user, never as root."""
import argparse
import datetime
import hmac
import io
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

import dbus

import files_api
import monitor_api
import services_api
import terminal_api

LINUX_APIS = {"files": files_api, "monitor": monitor_api, "power": services_api,
              "services": services_api, "terminal": terminal_api}

TAILNET = ipaddress.ip_network("100.64.0.0/10")
CONFIG = Path.home() / ".config/macremote"
MEDIA = {"/media/playpause": "PlayPause", "/media/next": "Next", "/media/previous": "Previous"}


def run(*args, data=None):
    return subprocess.run(args, input=data, capture_output=True, text=True,
                          timeout=3, check=True).stdout.strip()


class NoPlayer(Exception):
    pass


def player(action=None):
    bus = dbus.SessionBus(private=True)
    try:
        interface = "org.mpris.MediaPlayer2.Player"
        players = []
        for name in bus.list_names():
            if not name.startswith("org.mpris.MediaPlayer2."):
                continue
            obj = bus.get_object(name, "/org/mpris/MediaPlayer2", introspect=False)
            try:
                props = dbus.Interface(obj, "org.freedesktop.DBus.Properties").GetAll(interface, timeout=1)
            except dbus.DBusException:
                continue
            playing = props.get("PlaybackStatus") == "Playing"
            meta = props.get("Metadata", {})
            info = dict(title=meta.get("xesam:title"), artist=", ".join(meta.get("xesam:artist", [])),
                        playing=playing, app=name.split(".")[3])
            players.append((obj, info))
            if playing:
                break
        if not players:
            if action:
                raise NoPlayer()
            return {}
        obj, info = players[-1]
        if action:
            dbus.Interface(obj, interface).get_dbus_method(action)(timeout=2)
        return info
    finally:
        bus.close()


def status():
    disk = shutil.disk_usage(Path.home())
    result = dict(name=socket.gethostname(), platform="linux", locked=False, muted=False,
                  desktop=os.getenv("MACREMOTE_DESKTOP", "headless"), ssh=terminal_api.login_settings(),
                  diskFreeBytes=disk.free, diskTotalBytes=disk.total,
                  timestamp=datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ"))
    try:
        volume = run("wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@")
        result.update(volume=round(float(volume.split()[1]) * 100), muted="MUTED" in volume)
    except (OSError, subprocess.SubprocessError, IndexError, ValueError):
        pass
    return result


def audio(path, query):
    sink = "@DEFAULT_AUDIO_SINK@"
    if path == "/mute":
        run("wpctl", "set-mute", sink, "toggle")
    else:
        if path == "/volume/set":
            level = int(query["level"][0])
            if not 0 <= level <= 100:
                raise ValueError("Invalid volume.")
            value = f"{level}%"
        else:
            value = "5%+" if path == "/volume/up" else "5%-"
        run("wpctl", "set-volume", "-l", "1", sink, value)
        run("wpctl", "set-mute", sink, "0")


# Apple virtual key codes used by MacKeyboard.
KEYS = dict(enumerate("asdjfhzgxcv"))
# macOS leaves code 10 unused on US keyboards.
KEYS.update(dict(enumerate("bqweryt123465", 11)))
KEYS.update({24:"equal", 25:"9", 26:"7", 27:"minus", 28:"8", 29:"0", 30:"bracketright",
             31:"o", 32:"u", 33:"bracketleft", 34:"i", 35:"p", 36:"Return", 37:"l", 38:"j",
             39:"apostrophe", 40:"k", 41:"semicolon", 42:"backslash", 43:"comma", 44:"slash",
             45:"n", 46:"m", 47:"period", 48:"Tab", 49:"space", 50:"grave", 51:"BackSpace",
             53:"Escape", 115:"Home", 116:"Prior", 117:"Delete", 119:"End", 121:"Next",
             123:"Left", 124:"Right", 125:"Down", 126:"Up"})
KEYS.update({code: f"F{i}" for i, code in enumerate([122,120,99,118,96,97,98,100,101,109,103,111], 1)})
MODS = {"command":"Super_L", "control":"Control_L", "option":"Alt_L", "shift":"Shift_L"}


def input_event(event):
    kind = event["type"]
    args = ["xdotool"]
    mods = [MODS[m] for m in event.get("modifiers", []) if m not in ("function", "numericPad")]
    if kind == "text":
        text = event["text"]
        if not isinstance(text, str) or len(text) > 512:
            raise ValueError("Send up to 512 characters at once.")
        run("xdotool", "type", "--delay", "1", "--file", "-", data=text)
        return
    if kind == "keyPress":
        args += ["key", "+".join(mods + [KEYS[event["keyCode"]]])]
    elif kind == "moveRelative":
        args += ["mousemove_relative", "--", str(round(event["dx"])), str(round(event["dy"]))]
    elif kind == "scroll":
        for axis, negative, positive in [("dy", "5", "4"), ("dx", "7", "6")]:
            delta = event[axis]
            if delta:
                args += ["click", "--delay", "1", "--repeat", str(min(10, 1 + int(abs(delta)/30))),
                         negative if delta < 0 else positive]
        if len(args) == 1:
            return
    elif kind in {"move", "click", "doubleClick", "down", "up"}:
        if "x" in event:
            size = run("xdotool", "getdisplaygeometry").split()
            args += ["mousemove"] + [str(round(max(0, min(1, event[k])) * (int(n)-1)))
                                     for k, n in zip(("x","y"), size)]
        if kind != "move":
            button = "3" if event.get("button") == "right" else "1"
            if kind != "up":
                for mod in mods:
                    args += ["keydown", mod]
            if kind in ("down", "up"):
                args += ["mouse" + kind, button]
            else:
                args += ["click", "--repeat", "2" if kind == "doubleClick" else "1", button]
            if kind != "down":
                for mod in reversed(mods):
                    args += ["keyup", mod]
    else:
        raise ValueError("Unknown input event.")
    run(*args)


def frame(cursor=False):
    from PIL import ImageGrab, ImageDraw
    image = ImageGrab.grab(xdisplay=os.environ["DISPLAY"])
    if cursor:
        pos = run("xdotool", "getmouselocation", "--shell").splitlines()
        x, y = (int(line.split("=")[1]) for line in pos[:2])
        ImageDraw.Draw(image).polygon([(x,y),(x+5,y+18),(x+9,y+11),(x+17,y+10)],
                                      fill="white", outline="black")
    buf = io.BytesIO()
    image.save(buf, format="JPEG", quality=78)
    return buf.getvalue()


class Handler(BaseHTTPRequestHandler):
    timeout = 10

    def log_message(self, *args):
        pass

    def reply(self, code, body, mime="application/json"):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def stream(self):
        image = frame(True)
        self.send_response(200)
        self.send_header("Content-Type", "application/x-macremote-mjpeg")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        with self.server.commands:
            self.server.streams += 1
        try:
            while True:
                self.wfile.write(b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: "
                                 + str(len(image)).encode() + b"\r\n\r\n" + image + b"\r\n")
                time.sleep(0.08)
                image = frame(True)
        except (OSError, subprocess.SubprocessError):
            return
        finally:
            with self.server.commands:
                self.server.streams -= 1
                if not self.server.streams:
                    self.server.release_drag()

    def linux_request(self, target):
        family = target.path.split("/", 3)[2]
        module = LINUX_APIS.get(family)
        if module:
            body = {}
            if self.command == "POST":
                limit = 12 * 1024 * 1024 if target.path == "/linux/files/upload" else 65536
                length = int(self.headers.get("Content-Length", "0"))
                if length < 0 or length > limit:
                    return self.reply(413, {"error": "This request is too large."})
                if length:
                    body = json.loads(self.rfile.read(length))
                    if not isinstance(body, dict):
                        return self.reply(400, {"error": "Expected a JSON object."})
            query = parse_qs(target.query, max_num_fields=20)
            try:
                result = module.handle(self.command, target.path, query, body)
            except ValueError as error:
                return self.reply(400, {"error": str(error)[:240]})
            except (OSError, subprocess.SubprocessError, dbus.DBusException):
                return self.reply(503, {"error": "This Linux operation is unavailable."})
            if result is not None:
                return self.reply(200, result)
        self.reply(404, {"error": "Update the Linux agent to use this feature."})

    def dispatch(self):
        target = urlsplit(self.path)
        path = target.path
        if self.command == "GET" and path == "/health":
            return self.reply(200, b"ok", "text/plain")
        auth = self.headers.get("Authorization", "").encode()
        if not hmac.compare_digest(auth, self.server.auth):
            return self.reply(401, {"error":"Pair this computer again."})
        if path.startswith("/linux/"):
            return self.linux_request(target)
        desktop = os.getenv("MACREMOTE_DESKTOP", "headless") != "headless"
        if self.command == "GET":
            if path == "/status":
                return self.reply(200, status())
            if path == "/nowplaying":
                return self.reply(200, player())
            if desktop and path == "/screenshot":
                return self.reply(200, frame(), "image/jpeg")
            if desktop and path == "/remote/stream":
                return self.stream()
            # A 404 on /remote/session selects the app's MJPEG transport.
        elif path in ("/mute", "/volume/set", "/volume/up", "/volume/down"):
            with self.server.commands:
                audio(path, parse_qs(target.query))
                return self.reply(200, status())
        elif path in MEDIA:
            player(MEDIA[path])
            return self.reply(200, status())
        elif desktop and path == "/remote/input":
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 8192:
                return self.reply(400, {"error":"Invalid input length."})
            event = json.loads(self.rfile.read(length))
            with self.server.commands:
                self.server.input(event)
            return self.reply(200, {"ok":True})
        return self.reply(404, {"error":"This control is unavailable on Linux."})

    def do_GET(self):
        try:
            self.dispatch()
        except NoPlayer:
            self.reply(409, {"error":"Open a Linux media player first."})
        except (KeyError, ValueError, TypeError, OverflowError, IndexError):
            self.reply(400, {"error":"Invalid request."})
        except (OSError, subprocess.SubprocessError, dbus.DBusException):
            self.reply(503, {"error":"Linux could not complete this action. Check the desktop or audio session."})

    do_POST = do_GET


class Server(ThreadingHTTPServer):
    def __init__(self, host, port, peer, token):
        self.peer = peer
        self.auth = b"Bearer " + token.encode()
        self.commands = threading.Lock()
        self.streams = 0
        self.drag = None
        super().__init__((host, port), Handler)

    def release_drag(self):
        # An interrupted stream may never send the matching mouse-up.
        if self.drag:
            event, self.drag = self.drag, None
            input_event(event)

    def input(self, event):
        if event["type"] == "down":
            if not self.streams:
                raise ValueError("A drag needs a live stream")
            self.release_drag()
            input_event(event)
            self.drag = dict(type="up", button=event.get("button"), modifiers=event.get("modifiers", []))
        elif event["type"] == "up" and self.drag:
            if "x" in event:
                self.drag.update(x=event["x"], y=event["y"])
            self.release_drag()
        else:
            input_event(event)

    def verify_request(self, request, address):
        return address[0] == self.peer


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=47821)
    parser.add_argument("--phone", type=ipaddress.IPv4Address)
    args = parser.parse_args()
    token = (CONFIG / "token").read_text().strip()
    if not re.fullmatch("[a-f0-9]{64}", token):
        parser.error("Invalid token file")
    host = peer = "127.0.0.1"
    if args.phone:
        host = run("tailscale", "ip", "-4")
        if ipaddress.ip_address(host) not in TAILNET or args.phone not in TAILNET:
            parser.error("Expected Tailscale IPv4 addresses")
        peer = str(args.phone)
    Server(host, args.port, peer, token).serve_forever()
