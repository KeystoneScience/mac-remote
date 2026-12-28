"""Follow the desktop user's active physical X11 session, if any."""
import os
import re
import subprocess
import sys
import time


def read(*args):
    return subprocess.check_output(args, text=True, timeout=3, stderr=subprocess.DEVNULL).strip()


def physical_session():
    try:
        sid = read("loginctl", "show-seat", "seat0", "-p", "ActiveSession", "--value")
        if not re.fullmatch(r"[a-zA-Z0-9]+", sid):
            return None
        props = dict(line.split("=", 1) for line in read("loginctl", "show-session", sid,
                     "-p", "User", "-p", "Type", "-p", "Remote", "-p", "Active",
                     "-p", "Display", "-p", "Class", "-p", "Seat").splitlines())
        required = dict(User=str(os.getuid()), Type="x11", Remote="no", Active="yes",
                        Class="user", Seat="seat0")
        if any(props.get(k) != v for k, v in required.items()):
            return None
        display = props.get("Display", "")
        if not re.fullmatch(r":\d+(?:\.\d+)?", display):
            return None
        env = dict(line.split("=", 1) for line in read("systemctl", "--user", "show-environment").splitlines()
                   if line.startswith(("DISPLAY=", "XAUTHORITY=")))
        auth = env.get("XAUTHORITY") if env.get("DISPLAY") == display else None
        return sid, display, auth
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def environment(session):
    env = os.environ.copy()
    for key in ("DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY"):
        env.pop(key, None)
    env["MACREMOTE_DESKTOP"] = "headless"
    if session:
        _, display, auth = session
        env["DISPLAY"] = display
        if auth:
            env["XAUTHORITY"] = auth
        try:
            subprocess.run(["xdotool", "getdisplaygeometry"], env=env, timeout=2,
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError):
            return environment(None)
        env["MACREMOTE_DESKTOP"] = "x11"
    return env


def main():
    # Give each session its own X authority and close all streams on a seat change.
    child = None
    previous = None
    while True:
        session = physical_session()
        if child is not None and child.poll() is not None:
            return child.returncode or 1
        if child is None or session != previous:
            env = environment(session)
            current = session if env["MACREMOTE_DESKTOP"] == "x11" else None
            if child is not None and current == previous:
                time.sleep(2)
                continue
            if child is not None:
                child.terminate()
                child.wait(timeout=4)
            previous = current
            child = subprocess.Popen([sys.executable, "-B", "agent.py", *sys.argv[1:]], env=env)
        time.sleep(2)


if __name__ == "__main__":
    sys.exit(main())
