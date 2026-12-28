"""Read-only reports for the phone's saved actions. Interactive sessions use SSH."""
import os
from pathlib import Path
import pwd
import subprocess


# Only IDs cross the network. The phone cannot supply a program, argument or script.
REPORTS = {
    "uptime": ("Uptime and load", ("uptime",)),
    "memory": ("Memory and swap", ("free", "-h")),
    "storage": ("Root disk", ("df", "-h", "/")),
    "cpu": ("Highest CPU use", ("ps", "-eo", "pid,comm,pcpu,pmem", "--sort=-pcpu")),
    "ram": ("Highest memory use", ("ps", "-eo", "pid,comm,rss,pmem", "--sort=-rss")),
    "failed": ("Failed system units", ("systemctl", "--failed", "--no-pager", "--plain")),
    "userFailed": ("Failed user units", ("systemctl", "--user", "--failed", "--no-pager", "--plain")),
    "timers": ("User timers", ("systemctl", "--user", "list-timers", "--all", "--no-pager")),
    "services": ("Running user services", ("systemctl", "--user", "list-units", "--type=service",
                                            "--state=running", "--plain", "--no-pager")),
    "kernel": ("Kernel and architecture", ("uname", "-srm")),
}

MAX_STEPS = 4
MAX_CHARS = 8192


def _host_keys():
    # Only public host identities. SSH authentication stays between sshd and iOS.
    keys = []
    for name in ("ed25519", "ecdsa"):
        try:
            fields = Path(f"/etc/ssh/ssh_host_{name}_key.pub").read_text().split()
        except (OSError, UnicodeError):
            continue
        if len(fields) >= 2 and fields[0] in ("ssh-ed25519", "ecdsa-sha2-nistp256",
                                              "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"):
            keys.append(" ".join(fields[:2]))
    return keys


def _ssh_port():
    try:
        port = int(os.getenv("MACREMOTE_SSH_PORT", "22"))
        return port if 0 < port <= 65535 else 22
    except ValueError:
        return 22


def login_settings():
    return {"user": pwd.getpwuid(os.getuid()).pw_name, "port": _ssh_port(),
            "keyOnly": (Path.home() / ".config/macremote/ssh-key-only").is_file()}


def _report(key):
    title, argv = REPORTS[key]
    try:
        result = subprocess.run(argv, timeout=2, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, env={**os.environ, "LC_ALL": "C",
                                                               "SYSTEMD_COLORS": "0"})
    except subprocess.TimeoutExpired:
        return {"title": title, "error": "This check took too long."}
    except OSError:
        return {"title": title, "error": "This check is unavailable on this computer."}
    if result.returncode:
        return {"title": title, "error": "Linux couldn’t complete this check."}
    text = result.stdout.decode("utf-8", "replace").rstrip()
    if key in {"cpu", "ram"}:
        text = "\n".join(text.splitlines()[:11])  # column headings and ten rows
    if len(text) > MAX_CHARS:
        text = text[:MAX_CHARS] + "\n…"
    return {"title": title, "output": text or "No entries."}


def handle(method, path, query, body):
    if method == "GET" and path == "/linux/terminal/actions":
        return {**login_settings(), "hostKeys": _host_keys(),
                "maxSteps": MAX_STEPS,
                "checks": [{"id": key, "name": value[0]} for key, value in REPORTS.items()]}
    if method != "POST" or path != "/linux/terminal/run":
        return None
    if query or not isinstance(body, dict) or set(body) != {"steps"}:
        raise ValueError("Choose checks from the list.")
    steps = body["steps"]
    if (not isinstance(steps, list) or not 1 <= len(steps) <= MAX_STEPS
            or any(not isinstance(key, str) or key not in REPORTS for key in steps)
            or len(set(steps)) != len(steps)):
        raise ValueError("Choose up to four different checks.")
    return {"results": [_report(key) for key in steps]}
