"""Read-only host metrics. Never collect process arguments or environments."""
import os
from pathlib import Path
import shutil
import threading
import time

PROC = Path("/proc")
SYS = Path("/sys/class")
lock = threading.Lock()
previous = {}
ticks_per_second = os.sysconf("SC_CLK_TCK")
page_size = os.sysconf("SC_PAGE_SIZE")


def counters():
    cpu = list(map(int, (PROC / "stat").read_text().splitlines()[0].split()[1:9]))
    network = {}
    for line in (PROC / "net/dev").read_text().splitlines()[2:]:
        name, stats = line.strip().split(":", 1)
        if name != "lo":
            fields = stats.split()
            network[name] = (int(fields[0]), int(fields[8]))
    return time.monotonic(), sum(cpu), cpu[3] + cpu[4], network


def rates(start, end):
    t0, total0, idle0, net0 = start
    t1, total1, idle1, net1 = end
    total = total1 - total0
    usage = round(max(0, min(100, 100 * (1 - (idle1 - idle0) / total))), 1) if total > 0 else None
    network = []
    for name, (rx, tx) in sorted(net1.items()):
        before = net0.get(name)
        item = dict(name=name, received=rx, sent=tx)
        if before and t1 > t0:
            item.update(down=max(0, round((rx - before[0]) / (t1 - t0))),
                        up=max(0, round((tx - before[1]) / (t1 - t0))))
        network.append(item)
    return usage, network


def number(path):
    try:
        return int(path.read_text().strip())
    except (OSError, ValueError):
        return None


def sensors():
    temps, fans = [], []
    for zone in (SYS / "thermal").glob("thermal_zone*"):
        try:
            label = (zone / "type").read_text().strip().lower()
        except OSError:
            continue
        if "cpu" in label or "x86_pkg_temp" in label:
            value = number(zone / "temp")
            if value is not None and 0 < value < 150000:
                temps.append(value / 1000)
    for path in sorted((SYS / "hwmon").glob("hwmon*/fan*_input")):
        value = number(path)
        if value is not None and value >= 0:
            fans.append(value)
    gpu = [number(p) for p in (SYS / "drm").glob("card*/device/gpu_busy_percent")]
    return dict(temperature=round(max(temps), 1) if temps else None, fans=fans,
                gpu=max((v for v in gpu if v is not None and 0 <= v <= 100), default=None))


def summary():
    with lock:
        end = counters()
        start = previous.get("system")
        if not start or end[0] - start[0] > 15:
            start = end
            time.sleep(.15)
            end = counters()
        if end[0] - start[0] >= .1:
            previous["system"] = end
        cpu, network = rates(start, end)
    mem = {}
    for line in (PROC / "meminfo").read_text().splitlines():
        key, value = line.split(":", 1)
        if key in ("MemTotal", "MemAvailable"):
            mem[key] = int(value.split()[0]) * 1024
    disk = shutil.disk_usage(Path.home())
    return dict(cpu=cpu, cores=os.cpu_count(), load=list(os.getloadavg()), network=network,
                memory=mem["MemTotal"], available=mem["MemAvailable"],
                disk=disk.total, free=disk.free, uptime=int(float((PROC / "uptime").read_text().split()[0])),
                **sensors())


def process_sample():
    rows = {}
    for path in PROC.glob("[0-9]*/stat"):
        try:
            if path.stat().st_uid != os.getuid():
                continue
            stat = path.read_text(errors="replace")
            name, tail = stat[stat.index("(") + 1:].rsplit(")", 1)
            fields = tail.split()
            pid = int(path.parent.name)
            rows[pid, fields[19]] = (name, int(fields[11]) + int(fields[12]), int(fields[21]) * page_size)
        except (OSError, IndexError, ValueError):
            continue  # Process exited during sampling.
    return time.monotonic(), rows


def processes():
    with lock:
        now, rows = process_sample()
        then, old = previous.get("processes", (0, {}))
        if not old or now - then > 15:
            then, old = now, rows
            time.sleep(.15)
            now, rows = process_sample()
        previous["processes"] = now, rows
    result = []
    for key, (name, ticks, size) in rows.items():
        delta = ticks - old[key][1] if key in old else 0
        cpu = round(100 * delta / (ticks_per_second * (now - then)), 1) if now > then else 0
        result.append(dict(pid=key[0], name=name, cpu=cpu, memory=size))
    result.sort(key=lambda p: (p["cpu"], p["memory"]), reverse=True)
    return dict(processes=result[:500], count=len(result))


def handle(method, path, query, body):
    if method == "GET":
        if path == "/linux/monitor/summary":
            return summary()
        if path == "/linux/monitor/processes":
            return processes()
