#!/usr/bin/env python3
"""Probe each service in site/tools.json and write site/status.json.

Run every minute by the systemd user timer tailnet-edge-status.timer (setup.sh
installs it). Probes go to 127.0.0.1 only, so the directory page shows up/down
without exposing anything new. Any HTTP answer below 500 counts as up; a
refused or timed-out connection, or a 5xx, as down. Standard library only.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

SITE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "site")
TIMEOUT = 3


def probe(url):
    try:
        with urllib.request.urlopen(urllib.request.Request(url, method="GET"), timeout=TIMEOUT) as r:
            return {"up": True, "detail": str(r.status)}
    except urllib.error.HTTPError as e:
        return {"up": e.code < 500, "detail": str(e.code)}
    except Exception as e:  # refused, timeout, reset
        return {"up": False, "detail": type(e).__name__}


def url_of(t):
    return t.get("probe") or f"http://127.0.0.1:{t['port']}/"


def main():
    with open(os.path.join(SITE, "tools.json")) as f:
        tools = json.load(f)["tools"]
    with ThreadPoolExecutor(max_workers=8) as pool:
        results = dict(zip((t["id"] for t in tools), pool.map(lambda t: probe(url_of(t)), tools)))
    out = {"checked_at": int(time.time()), "tools": results}
    tmp = os.path.join(SITE, ".status.json.tmp")
    with open(tmp, "w") as f:
        json.dump(out, f)
    os.chmod(tmp, 0o644)
    os.replace(tmp, os.path.join(SITE, "status.json"))
    down = [k for k, v in results.items() if not v["up"]]
    if down:
        print("down:", ", ".join(down), file=sys.stderr)


if __name__ == "__main__":
    main()
