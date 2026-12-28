"""Authenticated user service and power routes for the Linux agent."""

import json
import os
from pathlib import Path
import re
import stat
import subprocess
import threading


_USER_CTL = ("systemctl", "--user", "--no-pager", "--no-ask-password")
_UNIT_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,190}\.service")
_DEFAULT_UNITS = {"t3code.service", "m4-video-queue.service"}
_PROTECTED = ("macremote", "dbus", "systemd", "pipewire", "wireplumber", "pulseaudio",
              "ssh", "tailscale", "gpg-agent", "gnome-", "plasma-", "xdg-")
_PROPERTIES = ("Id,FragmentPath,LoadState,ActiveState,SubState,UnitFileState,CanStart,CanStop,"
               "RefuseManualStart,RefuseManualStop,Type,Result,TriggeredBy")
_POWER = {"suspend": "Suspend", "restart": "Reboot", "shutdown": "PowerOff"}
_CHANGE = threading.Lock()


def _run(*args):
    return subprocess.run(args, check=True, timeout=3, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True).stdout.strip()


def _approved():
    """The user may replace the defaults with an explicit local list, one unit per line."""
    path = Path.home() / ".config/macremote/services.allow"
    try:
        names = path.read_text().splitlines()
    except FileNotFoundError:
        names = _DEFAULT_UNITS
    except (OSError, UnicodeError):
        return set()
    return {name for name in names if _UNIT_NAME.fullmatch(name)
            and not name.lower().startswith(_PROTECTED)}


def _local_unit(name):
    """Accept a user unit or a link to the user's own project under their home."""
    path = Path.home() / ".config/systemd/user" / name
    try:
        resolved = path.resolve(strict=True)
        info = resolved.stat()
        if (resolved.is_relative_to(Path.home().resolve()) and resolved.name == name
                and info.st_uid == os.getuid() and stat.S_ISREG(info.st_mode)
                and not info.st_mode & 0o022):
            return path
    except (OSError, RuntimeError):
        pass
    return None


def _managed(name):
    if name not in _approved():
        return None
    path = _local_unit(name)
    if not path:
        return None
    text = _run(*_USER_CTL, "show", "--property=" + _PROPERTIES, "--", name)
    unit = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
    if (unit.get("Id") != name or unit.get("LoadState") != "loaded"
            or unit.get("FragmentPath") not in {str(path), str(path.resolve())}):
        return None
    active = unit["ActiveState"]
    start = unit.get("CanStart") == "yes" and unit.get("RefuseManualStart") == "no"
    stop = unit.get("CanStop") == "yes" and unit.get("RefuseManualStop") == "no"
    actions = []
    if active in ("inactive", "failed") and start:
        actions.append("start")
    if active in ("active", "activating") and stop:
        if active == "active" and start:
            actions.append("restart")
        actions.append("stop")
    return dict(name=name, active=active, sub=unit["SubState"], actions=actions, managed=True,
                kind=unit.get("Type"), activation=unit.get("UnitFileState"),
                result=unit.get("Result"), triggers=unit.get("TriggeredBy", "").split())


def _services():
    try:
        output = _run(*_USER_CTL, "list-units", "--all", "--type=service", "--output=json")
        rows = {u["unit"]: dict(name=u["unit"], active=u["active"], sub=u["sub"],
                                managed=False, actions=[])
                for u in json.loads(output) if u["load"] == "loaded"}
        # Inactive local services may be unloaded and absent from list-units.
        for name in sorted(_approved())[:32]:
            service = _managed(name)
            if service:
                rows[name] = service
        return {"services": [rows[name] for name in sorted(rows)]}
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError) as error:
        raise ValueError("Couldn’t read the Linux user services.") from error


def _service_action(body):
    name = body.get("name")
    action = body.get("action")
    if not isinstance(name, str) or action not in ("start", "stop", "restart"):
        raise ValueError("Select a user service and an action.")
    try:
        service = _managed(name)
        if not service or action not in service["actions"]:
            raise ValueError("This action isn’t available. Refresh the service list.")
        _run(*_USER_CTL, "--no-block", action, "--", name)
    except (OSError, subprocess.SubprocessError) as error:
        raise ValueError("Couldn’t confirm the service change. Refresh its status before retrying.") from error
    return {"accepted": True}


def _logind(method, *args):
    return _run("busctl", "--system", "--timeout=2", "--allow-interactive-authorization=no",
                "--json=short", "call", "org.freedesktop.login1", "/org/freedesktop/login1",
                "org.freedesktop.login1.Manager", method, *args)


def _capability(method):
    try:
        value = json.loads(_logind("Can" + method))["data"][0]
        if value in ("yes", "no", "challenge", "na"):
            return value
    except (OSError, subprocess.SubprocessError, KeyError, IndexError, TypeError, ValueError):
        pass
    return "unknown"


def _power_action(body):
    action = body.get("action")
    if not isinstance(action, str) or action not in _POWER:
        raise ValueError("Select a power action.")
    method = _POWER[action]
    if _capability(method) != "yes":
        raise ValueError("Linux hasn’t granted permission for this power action.")
    try:
        # interactive=false. Never prompt on the console or override inhibitors.
        _logind(method, "b", "false")
    except (OSError, subprocess.SubprocessError) as error:
        raise ValueError("Couldn’t confirm the power change. Check the computer before retrying.") from error
    return {"accepted": True}


def handle(method, path, query, body):
    if method == "GET" and path == "/linux/services/list":
        return _services()
    if method == "GET" and path == "/linux/power/status":
        return {"capabilities": {name: _capability(op) for name, op in _POWER.items()}}
    if method == "POST" and path in ("/linux/services/action", "/linux/power/action"):
        if not isinstance(body, dict) or body.get("confirmed") is not True:
            raise ValueError("Confirm this action on your phone first.")
        with _CHANGE:
            if path == "/linux/services/action":
                return _service_action(body)
            return _power_action(body)
    return None
