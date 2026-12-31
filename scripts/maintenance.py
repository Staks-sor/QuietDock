#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Mac-side maintenance over the previously verified QuietDock SSH connection."""
import argparse
from datetime import datetime, timezone
import fcntl
import hashlib
from ipaddress import IPv4Address
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import plistlib
import re
import sys
import tarfile
import tempfile
import time

HOME = Path.home()
STATE = HOME / "Library/Application Support/QuietDock"
BACKUPS = STATE / "Backups"
BUILD = Path(__file__).resolve().parents[1] / "Build"
VOLUME = "var/lib/docker/volumes/quietdock_probe-data/_data"
ROOTS = f"work {VOLUME}"
GUARD = '''set -eu
test "$(hostname)" = quietdock
grep -q '^/dev/ubdb1 /data ext4 ' /proc/mounts
cd /data
'''
FILE_DIGEST = f'''
set -o pipefail
test -z "$(find {ROOTS} ! -type f ! -type d -print -quit)"
find {ROOTS} -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum
'''
MANIFEST = GUARD + FILE_DIGEST


def ssh(command, *, output=sp.PIPE, source=None, timeout=30):
    ip = IPv4Address((STATE / "ip").read_text().strip())
    cmd = ["/usr/bin/ssh", "-T", "-F", "/dev/null", "-p", "2225",
           "-i", str(HOME / ".ssh/iphone11")]
    for item in ("BatchMode=yes", "IdentitiesOnly=yes", "ConnectTimeout=5",
                 "ServerAliveInterval=5", "ServerAliveCountMax=2",
                 "HostKeyAlias=quietdock-iphone11", "StrictHostKeyChecking=yes",
                 "UpdateHostKeys=no", f'UserKnownHostsFile="{STATE / "known_hosts"}"'):
        cmd.extend(["-o", item])
    return sp.run(cmd + [f"root@{ip}", command], timeout=timeout, check=True,
                  stdin=source, stdout=output, stderr=sp.PIPE).stdout


def restore_check(stream, expected):
    # Restore to disposable Mac storage. Refuse links, devices and traversal.
    with tempfile.TemporaryDirectory(dir=STATE) as folder:
        root = Path(folder)
        stream.seek(0)
        kib = 0
        with tarfile.open(fileobj=stream, mode="r:gz") as src:
            for obj in src:
                name = obj.name
                if (".." in Path(name).parts or not (obj.isfile() or obj.isdir())
                        or not any(name == r or name.startswith(r + "/") for r in ROOTS.split())):
                    raise ValueError("Unexpected archive member")
                kib += (obj.size + 1023) // 1024 + 4
                src.extract(obj, root, filter="data")
        files = sorted((p for p in root.rglob("*") if p.is_file()),
                       key=lambda p: bytes(p.relative_to(root)))
        manifest = hashlib.sha256()
        for path in files:
            with path.open("rb") as f:
                digest = hashlib.file_digest(f, "sha256").hexdigest()
            manifest.update(f"{digest}  {path.relative_to(root)}\n".encode())
        if not (root / VOLUME / "instance").is_file() or manifest.hexdigest() != expected:
            raise ValueError("Restored file list or content differs")
        return len(files), kib


def metadata(entry):
    info = json.loads(entry.read_text())
    if not isinstance(info, dict):
        raise ValueError("Invalid backup metadata")
    return info


def verify_copy(stream, info):
    if hashlib.file_digest(stream, "sha256").hexdigest() != info.get("sha256"):
        raise ValueError("Archive changed")
    count, kib = restore_check(stream, info.get("manifest"))
    if count != info.get("files"):
        raise ValueError("Unexpected file count")
    return count, kib


def backup():
    BACKUPS.mkdir(mode=0o700, exist_ok=True)
    before = ssh(MANIFEST, timeout=180).split()[0].decode()
    entry = max(BACKUPS.glob("20*/metadata.json"), default=None)
    if entry:
        try:
            info = metadata(entry)
            if info.get("manifest") == before:
                with (entry.parent / "data.tgz").open("rb") as f:
                    count, _ = verify_copy(f, info)
                print("Verified unchanged snapshot", entry.parent.name, count, "files")
                return
        except (OSError, ValueError, tarfile.TarError, EOFError):
            print("Previous copy could not be verified. Keeping it and creating another.")
    kib = sum(int(line.split()[0]) for line in ssh(GUARD + f"du -sk {ROOTS}").splitlines())
    if shutil.disk_usage(BACKUPS).free < (kib * 3 * 1024 + (2 << 30)):
        raise OSError("Insufficient space to back up and restore")
    tmp = Path(tempfile.mkdtemp(dir=BACKUPS))
    try:
        archive = tmp / "data.tgz"
        with archive.open("xb") as f:
            ssh(GUARD + f"tar -czf - {ROOTS}", output=f, timeout=900)
        if ssh(MANIFEST, timeout=180).split()[0].decode() != before:
            raise ValueError("Data changed during backup")
        with archive.open("rb") as f:
            digest = hashlib.file_digest(f, "sha256").hexdigest()
            count, _ = restore_check(f, before)
        info = dict(files=count, manifest=before, sha256=digest)
        (tmp / "metadata.json").write_text(json.dumps(info) + "\n")
        dest = BACKUPS / datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        tmp.rename(dest)
        print("Restored and verified", count, "files at", dest.name)
    finally:
        if tmp.exists():
            shutil.rmtree(tmp)


def rehearse():
    """Verify the latest archive on the Mac and boot the probe on a disposable copy."""
    entry = max(BACKUPS.glob("20*/metadata.json"), default=None)
    if entry is None:
        raise ValueError("No backup")
    info = metadata(entry)
    with (entry.parent / "data.tgz").open("rb") as stream:
        count, kib = verify_copy(stream, info)
        stream.seek(0)
        command = GUARD + r"""
umask 077
set -o pipefail
free=$(df -k /data | awk 'END {print $4}')
test "$free" -gt REQUIRED_KIB
tmp=$(mktemp -d /data/.qd-rehearse.XXXXXX)
cid=
cleanup() {
    cd /
    if test -n "$cid"; then docker rm -f "$cid" >/dev/null; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' HUP TERM INT
cd "$tmp"
tar -xzf -
actual=$(
""" + FILE_DIGEST + r"""
)
test "$actual" = "EXPECTED_DIGEST  -"
test -f VOLUME_PATH/instance
cid=$(docker create --pull never --read-only --cap-drop ALL --security-opt no-new-privileges \
    --pids-limit 16 -p 127.0.0.1::8080 --mount "type=bind,src=$tmp/VOLUME_PATH,dst=/state,readonly" \
    --workdir /state quietdock/probe:1 /probe)
docker start "$cid" >/dev/null
address=$(docker port "$cid" 8080/tcp)
case "$address" in 127.0.0.1:*) ;; *) exit 1 ;; esac
response=$(curl --noproxy '*' -fsS --max-time 5 --retry 4 --retry-connrefused "http://$address/")
test "$response" = "QuietDock OK $(cat VOLUME_PATH/instance)"
echo probe-ok
"""
        command = command.replace("REQUIRED_KIB", str(kib + 262144)).replace("VOLUME_PATH", VOLUME)
        # verify_copy matched this value to the locally recomputed SHA-256.
        command = command.replace("EXPECTED_DIGEST", info["manifest"])
        output = ssh(command, source=stream, timeout=900)
    if output.splitlines() != [b"probe-ok"]:
        raise ValueError("Restore mismatch")
    print("Verified on iPhone", entry.parent.name, count, "files, HTTP and volume ID OK")


def configure():
    # Only public host pin and address. The existing private key stays in ~/.ssh.
    host = str(IPv4Address((BUILD / "iphone-ip").read_text().strip()))
    known = BUILD / "quietdock.known_hosts"
    sp.run(["/usr/bin/ssh-keygen", "-F", "quietdock-iphone11", "-f", str(known)],
           stdout=sp.DEVNULL, check=True)
    pinned = STATE / "known_hosts"
    if pinned.exists() and pinned.read_bytes() != known.read_bytes():
        raise ValueError("Host key changed. Verify the device before updating the pin.")
    pinned.write_bytes(known.read_bytes())
    (STATE / "ip").write_text(host)


INSPECT = """docker inspect -f '{{.Id}} {{.Config.Image}} {{.State.Running}} {{.State.Paused}} {{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}}' quietdock-probe-1"""
HEALTH = GUARD + INSPECT + """
if ! curl -fsS --noproxy '*' --max-time 4 http://127.0.0.1:8080/; then echo failed; fi
"""
ERRORS = (OSError, ValueError, tarfile.TarError, EOFError, sp.SubprocessError)


def check(state):
    try:
        lines = ssh(HEALTH, timeout=14).decode().splitlines()
    except ERRORS:
        return "unreachable"
    parts = lines[0].split() if lines else []
    if (len(parts) != 6 or not re.fullmatch("[a-f0-9]{64}", parts[0])
            or parts[1:] != ["quietdock/probe:1", "true", "false", "quietdock", "probe"]):
        return "inactive"
    if len(lines) == 2 and re.fullmatch("QuietDock OK [a-f0-9]{32}", lines[1]):
        return "ok" if state.setdefault("identity", lines[1]) == lines[1] else "volume-changed"
    # Recovery belongs to the guest even when this Mac is offline.
    return "probe-error"


def save_status(state):
    tmp = STATE / "status.tmp"
    tmp.write_text(json.dumps(state, indent=2) + "\n")
    tmp.replace(STATE / "status.json")


def tick():
    now = int(time.time())
    status = STATE / "status.json"
    state = json.loads(status.read_text()) if status.exists() else {"start": now}
    result = check(state)
    state.update(last=now, result=result)
    try:
        remind(state, now)
    except ERRORS:
        state["profile_utc"] = "check profile"
    if now - state["start"] <= 72 * 3600:
        with (STATE / "uptime.tsv").open("a") as out:
            print(now, result, sep="\t", file=out)
    save_status(state)
    if (now - state.get("verified", 0) >= 86400 and now - state.get("attempt", 0) >= 3600):
        state.update(attempt=now, backup="checking")
        save_status(state)
        try:
            backup()
            state.update(verified=int(time.time()), backup="ok")
        except ERRORS as err:
            state["backup"] = type(err).__name__
        save_status(state)


def report():
    state = json.loads((STATE / "status.json").read_text())
    lines = (STATE / "uptime.tsv").read_text().splitlines()
    points = [(int(t), status) for t, status in (row.split("\t") for row in lines)]
    times = [state["start"]] + [p[0] for p in points]
    end = min(int(time.time()), state["start"] + 72 * 3600)
    times.append(end)
    gap = max(b - a for a, b in zip(times, times[1:]))
    print("Elapsed seconds", end - state["start"], "of", 72 * 3600)
    print("Successful samples", sum(x == "ok" for _, x in points), "of", len(points))
    print("Largest gap in seconds", gap)
    print("Last check UTC", datetime.fromtimestamp(state["last"], timezone.utc).isoformat())
    print("Current", state["result"], "backup", state.get("backup", "unknown"))
    print("Profile UTC", state.get("profile_utc", "unknown"))


def remind(state, now):
    expiry = STATE / "installed-expiry"
    if not expiry.exists():
        return
    value = expiry.read_text().strip()
    state["profile_utc"] = value
    deadline = datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    # Give the first scheduled night a chance before interrupting the user.
    lead = 24 if (HOME / "Library/LaunchAgents/org.quietdock.renew.plist").is_file() else 48
    if deadline - now > lead * 3600 or now - state.get("notice", 0) < 86400:
        return
    stamp = datetime.fromtimestamp(deadline).strftime("%d.%m %H:%M")
    message = f"Срок подписи iPhone до {stamp}. Подключите телефон и запустите Renew.command на Mac."
    result = sp.run(["/usr/bin/osascript", "-e", f'display notification "{message}" with title "QuietDock"'],
                    timeout=10, check=False)
    if result.returncode == 0:
        state["notice"] = now


def enable():
    configure()
    label = "org.quietdock.maintenance"
    service = f"gui/{os.getuid()}"
    folder = HOME / "Library/LaunchAgents"
    folder.mkdir(exist_ok=True)
    plist = folder / (label + ".plist")
    target = STATE / "maintenance.py"
    if plist.exists() and (not target.exists() or plistlib.loads(plist.read_bytes()).get("Label") != label):
        raise ValueError("Existing LaunchAgent")
    runner = "/opt/homebrew/bin/python3"
    sp.run([runner, "-c", "import sys; assert sys.version_info >= (3,12)"], check=True)
    job = dict(Label=label, ProgramArguments=[runner, "-I", str(target), "tick"],
               StartInterval=60, RunAtLoad=True, ProcessType="Background")
    if plist.exists():
        sp.run(["launchctl", "bootout", service, str(plist)], check=False, stderr=sp.DEVNULL)
    shutil.copyfile(__file__, target)
    plist.write_bytes(plistlib.dumps(job))
    sp.run(["launchctl", "bootstrap", service, str(plist)], check=True)


def main():
    os.umask(0o077)
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("configure", "backup", "tick", "enable", "report", "rehearse"))
    action = parser.parse_args().action
    # Published snapshots are immutable. Rehearsals can run alongside sampling.
    lock_name = "rehearse.lock" if action == "rehearse" else "lock"
    with (STATE / lock_name).open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        {"configure": configure, "backup": backup, "tick": tick, "enable": enable, "report": report,
         "rehearse": rehearse}[action]()


if __name__ == "__main__":
    try:
        main()
    except ERRORS as err:
        sys.exit(f"QuietDock maintenance failed: {type(err).__name__}")
