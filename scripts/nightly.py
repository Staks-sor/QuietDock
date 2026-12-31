# SPDX-License-Identifier: GPL-2.0-or-later
"""Opt-in Xcode renewal on a paired Mac, 03:00–05:00 Moscow time."""
from datetime import datetime
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess as sp
import sys
import tempfile
import time
from uuid import uuid4

from . import device

STATE = Path.home() / "Library/Application Support/QuietDock"
ROOT = STATE / "Nightly"
LABEL = "org.quietdock.renew"
JOB = Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")
SERVICE = f"gui/{os.getuid()}"


def due(now, expiry):
    # Moscow is UTC+3. Keep five minutes for the shutdown and installation.
    return now % 86400 < 6900 and expiry - now <= 48 * 3600


def request(uid, bundle, expiry):
    prefs = device.preferences(uid, bundle)
    display = prefs.get("lastServerDisplay", {})
    if not (prefs.get("auto") is True and display.get("state") == "dimmed"
            and display.get("renewalID") == ""):
        raise ValueError("QuietDock is not ready for a scheduled update")
    now = int(time.time())
    if not due(now, expiry):
        raise ValueError("Outside maintenance window")
    token = str(uuid4()).upper()
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "quietdock-renew.json"
        path.write_text(json.dumps(dict(id=token, issued=now)))
        sp.run(["xcrun", "devicectl", "device", "copy", "to", "--device", uid,
                "--domain-type", "appDataContainer", "--domain-identifier", bundle,
                "--source", str(path), "--destination", "Library/Caches/" + path.name],
               timeout=30, check=True, stdout=sp.DEVNULL)
    for _ in range(24):
        time.sleep(4)
        prefs = device.preferences(uid, bundle)
        display = prefs.get("lastServerDisplay", {})
        if display.get("state") == "stopped":
            if (display.get("renewalID") == token and prefs.get("auto") is True
                    and device.device() == uid and int(time.time()) % 86400 < 7200):
                return
            break
        if display.get("state") != "dimmed":
            break
    raise ValueError("No matching clean shutdown. Install cancelled")


def verify(uid, bundle):
    for _ in range(12):
        time.sleep(5)
        display = device.preferences(uid, bundle).get("lastServerDisplay", {})
        if display.get("state") in ("dimmed", "visible") and display.get("renewalID") == "":
            print("QuietDock restarted")
            status = STATE / "status.json"
            if status.exists():
                from .maintenance import check
                expected = json.loads(status.read_text())
                for _ in range(10):
                    if check(expected) == "ok":
                        print("HTTP probe and volume ID verified")
                        return
                    time.sleep(6)
                raise ValueError("Check HTTP probe and volume ID")
            return
    raise ValueError("Linux did not start")


def enable():
    # Freeze reviewed build inputs. The scheduled job never builds a changing checkout.
    src = Path(__file__).resolve().parents[1]
    inputs = ("App", "project.yml", "Renew.command", "native/queue.rs",
              "scripts/native.sh", "scripts/device.py", "scripts/nightly.py", "scripts/maintenance.py",
              "Build/server.erofs", "Vendor/Kernarium/GuestHost/Sources",
              "Vendor/Kernarium/Kernarium/Runtime/KernariumRuntime.h", "Vendor/Kernarium/darwin",
              "Vendor/Kernarium/.build/kernarium-xcframeworks/KRuntime_6_18_4K.xcframework")
    STATE.mkdir(parents=True, exist_ok=True)
    JOB.parent.mkdir(parents=True, exist_ok=True)
    if JOB.exists() or ROOT.exists():
        raise ValueError("Nightly renewal already configured")
    with tempfile.TemporaryDirectory(dir=STATE) as folder:
        stage = Path(folder) / "Nightly"
        for name in inputs:
            source, dest = src / name, stage / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            (shutil.copytree if source.is_dir() else shutil.copy2)(source, dest)
        python = stage / "Build/env/bin/python3"
        python.parent.mkdir(parents=True)
        python.symlink_to("/opt/homebrew/bin/python3")
        stage.rename(ROOT)
    job = dict(Label=LABEL, WorkingDirectory=str(ROOT),
               ProgramArguments=["/bin/bash", "Renew.command", "--nightly"],
               RunAtLoad=True, StartInterval=1800, ProcessType="Background",
               StandardOutPath=str(STATE / "renew.log"), StandardErrorPath=str(STATE / "renew.log"))
    JOB.write_bytes(plistlib.dumps(job))
    sp.run(["launchctl", "bootstrap", SERVICE, str(JOB)], check=True)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        if sys.argv[1:] == ["enable"]:
            enable()
        elif sys.argv[1:] == ["due"]:
            expiry = datetime.fromisoformat((STATE / "installed-expiry").read_text().strip()).timestamp()
            sys.exit(0 if due(int(time.time()), expiry) else 3)
        elif len(sys.argv) == 5 and sys.argv[1] == "request":
            request(sys.argv[2], sys.argv[3], datetime.fromisoformat(sys.argv[4]).timestamp())
        elif len(sys.argv) == 4 and sys.argv[1] == "verify":
            verify(sys.argv[2], sys.argv[3])
        else:
            sys.exit(2)
    except (OSError, ValueError, sp.SubprocessError) as err:
        sys.exit(str(err) if isinstance(err, ValueError) else "Nightly renewal unavailable")
