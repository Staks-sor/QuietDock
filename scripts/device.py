# SPDX-License-Identifier: GPL-2.0-or-later
"""Build for an unambiguous USB iPhone 11. Never choose between accounts."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess as sp
import sys
import tempfile

PROJECT = "QuietDock.xcodeproj"
PIN = Path.home() / "Library/Application Support/iPhone11Server/device"


def select_device(records):
    devices = [d for d in records if d.get("simulator") is False
               and d.get("interface") == "usb"
               and d.get("platform") == "com.apple.platform.iphoneos"
               and d.get("modelCode") == "iPhone12,1"]
    if len(devices) != 1 or devices[0].get("available") is not True:
        return None
    uid = devices[0].get("identifier", "")
    return uid if re.fullmatch(r"[a-fA-F0-9-]{16,50}", uid) else None


def device():
    pinned = PIN.read_text().strip()
    raw = sp.check_output(["xcrun", "xcdevice", "list", "--timeout", "8"], timeout=35)
    uid = select_device(json.loads(raw))
    if uid and uid.lower() != pinned.lower():
        raise ValueError("USB-идентификатор не совпадает с сохранённым iPhone 11. Установка отменена.")
    if uid:
        # xcdevice can report available=True even with Developer Mode off.
        info = sp.check_output(["xcrun", "devicectl", "list", "devices",
                                "--quiet", "--json-output", "-"], timeout=35)
        matches = [d for d in json.loads(info)["result"]["devices"]
                   if d.get("hardwareProperties", {}).get("udid", "").lower() == uid.lower()]
        if len(matches) != 1:
            return None
        connection = matches[0].get("connectionProperties", {})
        if connection.get("pairingState") != "paired" or connection.get("transportType") != "wired":
            return None
        if matches[0].get("deviceProperties", {}).get("developerModeStatus") != "enabled":
            raise ValueError("Не подтверждён режим разработчика на iPhone 11. Проверьте его в настройках конфиденциальности и безопасности.")
    return uid


def select_team(subjects):
    teams = set()
    for s in subjects:
        m = re.search(r"(?:^|\n)\s*OU\s*=\s*([A-Z0-9]{10})\s*(?:$|\n)", s)
        if m:
            teams.add(m[1])
    return next(iter(teams)) if len(teams) == 1 else None


def team():
    # Only public development certificates. Signing itself is done by Xcode.
    certs = sp.run(["/usr/bin/security", "find-certificate", "-a", "-c",
                    "Apple Development:", "-p"], capture_output=True, timeout=20)
    subjects = []
    for pem in re.findall(rb"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
                          certs.stdout, re.S):
        check = sp.run(["/usr/bin/openssl", "x509", "-noout", "-subject", "-nameopt",
                        "sep_multiline,sname", "-checkend", "0"], input=pem,
                       capture_output=True, timeout=5)
        if check.returncode == 0:
            subjects.append(check.stdout.decode(errors="replace"))
    return select_team(subjects)


def require_stopped(uid, bundle, *, allow_first_install=False):
    if allow_first_install:
        raw = sp.check_output(["xcrun", "devicectl", "device", "info", "apps",
                               "--device", uid, "--bundle-id", bundle,
                               "--quiet", "--json-output", "-"], timeout=35)
        result = json.loads(raw).get("result", {})
        if result.get("matchingBundleIdentifier") == bundle and result.get("apps") == []:
            return
    prefs = preferences(uid, bundle)
    state = prefs.get("lastServerDisplay", {}).get("state")
    if state == "stopped" or (state == "idle" and prefs.get("auto") is False):
        return
    raise ValueError("Установка отменена. Выключите Linux, дождитесь кода 0 и оставьте QuietDock открытым.")


def preferences(uid, bundle):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "status.plist"
        sp.run(["xcrun", "devicectl", "device", "copy", "from", "--device", uid,
                "--domain-type", "appDataContainer", "--domain-identifier", bundle,
                "--source", f"Library/Preferences/{bundle}.plist", "--destination", str(path)],
               check=True, timeout=35, stdout=sp.DEVNULL)
        return plistlib.loads(path.read_bytes())


def build_install():
    uid = device()
    if not uid:
        raise ValueError("Нет единственного доступного iPhone 11 по USB. Проверьте доверие, разблокировку и режим разработчика.")
    org = team()
    if not org:
        raise ValueError("Не удалось однозначно определить команду подписи Apple Development.")
    bundle = "org.quietdock.personal.t" + org.lower()
    work = Path("Build/Signed")
    print("Собираю с локальной подписью для iPhone 11…", flush=True)
    sp.run(["xcodebuild", "-project", PROJECT, "-scheme", "QuietDock",
            "-configuration", "Release", "-destination", "platform=iOS,id=" + uid,
            "-derivedDataPath", str(work), "-allowProvisioningUpdates",
            "-allowProvisioningDeviceRegistration",
            "DEVELOPMENT_TEAM=" + org,
            "PRODUCT_BUNDLE_IDENTIFIER=" + bundle, "CODE_SIGN_STYLE=Automatic", "build"],
           check=True, timeout=3600)
    app = work / "Build/Products/Release-iphoneos/QuietDock.app"
    sp.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True, timeout=60)
    if device() != uid:
        raise ValueError("Подключённое устройство изменилось. Установка отменена.")
    require_stopped(uid, bundle, allow_first_install=True)
    sp.run(["xcrun", "devicectl", "device", "install", "app", "--device", uid,
            str(app)], check=True, timeout=300)
    print("QuietDock установлен. Откройте его на iPhone 11.", flush=True)


if __name__ == "__main__":
    try:
        build_install()
    except (OSError, ValueError, sp.SubprocessError) as e:
        print(str(e) if isinstance(e, ValueError) else "Не удалось завершить подпись или установку.")
        print("После устранения причины повторите из папки QuietDock команду Build/env/bin/python3 scripts/device.py")
        sp.run(["open", PROJECT], check=False)
        sys.exit(2)
