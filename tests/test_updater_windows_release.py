#!/usr/bin/env python3
"""Exercise the published Windows app's actual Update button against GitHub."""
import argparse
from contextlib import closing
import ctypes as c
from ctypes import wintypes as w
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time
import urllib.request

user32 = c.windll.user32
user32.SetProcessDPIAware()
poll_callback = c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)


def main_window(pid):
    windows = []

    @poll_callback
    def collect(hwnd, _):
        owner = w.DWORD()
        user32.GetWindowThreadProcessId(hwnd, c.byref(owner))
        rect = w.RECT()
        if (owner.value == pid and user32.IsWindowVisible(hwnd) and
                user32.GetClientRect(hwnd, c.byref(rect)) and rect.right >= 600 and rect.bottom >= 400):
            windows.append((hwnd, rect.right, rect.bottom))
        return True

    user32.EnumWindows(collect, 0)
    return max(windows, key=lambda item: item[1] * item[2]) if windows else None


def wait_for(description, fn, timeout, proc):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"Opal exited with {proc.returncode} while waiting for {description}")
        result = fn()
        if result:
            return result
        time.sleep(.25)
    raise RuntimeError(f"Timed out waiting for {description}")


def smoke(binary, manifest):
    with tempfile.TemporaryDirectory(prefix="opal-updater-windows-") as temp:
        root = Path(temp)
        for name in ("config/opal", "cache", "data", "home", "downloads"):
            (root / name).mkdir(parents=True, exist_ok=True)
        profile = root / "config/opal"
        port = 41962
        with closing(sqlite3.connect(profile / "opal.db")) as conn, conn:
            conn.execute("CREATE TABLE config (key TEXT PRIMARY KEY,value TEXT)")
            conn.executemany("INSERT INTO config VALUES (?,?)", [
                ("web_port", str(port)), ("web_bind", "loopback"), ("web_remote", "1"),
                ("onboarded", "1"), ("auto_check_updates", "0"), ("search_sources", "0"),
                ("dpi_bypass_enabled", "0"),
            ])
        env = dict(os.environ, HOME=str(root/"home"), USERPROFILE=str(root/"home"),
                   APPDATA=str(root/"config"), LOCALAPPDATA=str(root/"cache"),
                   XDG_CONFIG_HOME=str(root/"config"), XDG_CACHE_HOME=str(root/"cache"),
                   XDG_DATA_HOME=str(root/"data"), TEMP=str(root/"downloads"),
                   TMP=str(root/"downloads"), OPAL_HEADLESS="0", OPAL_MPV_OPTS="ao=null")
        env.pop("OPAL_WEB_BIND", None)
        with (root / "app.log").open("w+b") as log:
            proc = subprocess.Popen([binary], cwd=binary.parent, env=env, stdout=log,
                                    stderr=subprocess.STDOUT)
            try:
                def api(path):
                    tokens = list(root.rglob("api.token"))
                    if not tokens:
                        return None
                    req = urllib.request.Request(
                        f"http://127.0.0.1:{port}{path}",
                        headers={"Authorization": f"Bearer {tokens[0].read_text().strip()}"})
                    try:
                        with urllib.request.urlopen(req, timeout=2) as resp:
                            return json.load(resp)
                    except OSError:
                        return None

                def offer():
                    data = api("/api/about")
                    return data if data and data["has_update"] and not data["checking"] else None

                try:
                    wait_for("the about endpoint", lambda: api("/api/about"), 35, proc)
                    print("Requested update check:", api("/api/about?action=check"), flush=True)
                    status = wait_for("the update offer", offer, 30, proc)
                except RuntimeError:
                    print("Final update state:", api("/api/about"), flush=True)
                    print(f"Profile database present: {(profile / 'opal.db').exists()}", flush=True)
                    print(f"Loopback API token present: {(profile / 'api.token').exists()}", flush=True)
                    raise
                print(f"Opal {status['version']} offers {status['latest']}", flush=True)
                hwnd, width, height = wait_for("the desktop window", lambda: main_window(proc.pid), 10, proc)
                user32.ShowWindow(hwnd, 9)
                user32.SetForegroundWindow(hwnd)
                dpi = user32.GetDpiForWindow(hwnd) or 96
                x, y = width - round(81*dpi/96), height - round(112*dpi/96)
                point = w.POINT(x,y)
                user32.ClientToScreen(hwnd, c.byref(point))
                print(f"Update button ({x}, {y}) in {width}x{height} client, DPI {dpi}", flush=True)
                user32.SetCursorPos(point.x, point.y)
                time.sleep(.15)
                user32.mouse_event(0x0002, 0, 0, 0, 0)
                time.sleep(.15)
                user32.mouse_event(0x0004, 0, 0, 0, 0)
                expected_name = f"Opal-{status['latest']}-windows-x86_64.msi"
                expected_digest = manifest[expected_name]
                seen_at = None

                def verified():
                    nonlocal seen_at
                    data = api("/api/about") or {}
                    if data.get("error"):
                        raise RuntimeError(data["error"])
                    files = list((root / "downloads").glob(f"Opal-update-*-{expected_name}"))
                    if not files:
                        return None
                    if seen_at is None:
                        seen_at = time.monotonic()
                        print("Installer downloaded. Waiting for app verification.", flush=True)
                    if time.monotonic() - seen_at < 25:
                        return None
                    with files[0].open("rb") as stream:
                        digest = hashlib.file_digest(stream, "sha256").hexdigest()
                    if digest != expected_digest:
                        raise RuntimeError("Downloaded installer doesn't match the release manifest")
                    return digest

                digest = wait_for("the updater to retain the verified MSI", verified, 115, proc)
                print(f"Verified by the published updater: {digest}", flush=True)
            finally:
                proc.terminate()
                proc.wait(timeout=15)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    manifest = {name.lstrip("*"): digest for digest, name in
                (line.split(maxsplit=1) for line in args.manifest.read_text().splitlines())}
    smoke(args.binary.resolve(), manifest)
