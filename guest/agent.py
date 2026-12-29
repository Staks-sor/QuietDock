# SPDX-License-Identifier: GPL-2.0-or-later
"""Only CID 2 (the embedding app) can request an operation."""
import ctypes
import http.client
import json
import os
from pathlib import Path
import re
import socket
import subprocess as sp
import threading
import time
import urllib.request

PORT = 47001
COMPOSE = ["docker", "compose", "-f", "/opt/qd/compose.yaml"]
USER = ["docker", "compose", "-p", "home", "-f", "/work/home.yaml"]
STOP = threading.Event()
LOCK = threading.Lock()
LOG = Path("/run/engine.log")
TASK = {"busy": False, "result": ""}
ALLOWED = ("deploy", "remove", "check", "shutdown", "install", "up", "down", "ssh")


class Engine(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(3)
        self.sock.connect("/run/docker.sock")


def api(path):
    client = Engine("localhost")
    try:
        client.request("GET", path)
        response = client.getresponse()
        if response.status != 200:
            raise OSError("Docker HTTP %d" % response.status)
        return json.load(response)
    finally:
        client.close()


def run(args, timeout=120):
    with open("/run/operation.log", "wb") as stream:
        r = sp.run(args, stdout=stream, stderr=sp.STDOUT, timeout=timeout,
                   stdin=sp.DEVNULL, env=dict(os.environ, COMPOSE_ANSI="never"))
    text = tail(Path("/run/operation.log"), 3500)
    if r.returncode:
        raise RuntimeError(f"Код {r.returncode}. {text}")
    return text


def tail(path, n):
    try:
        with path.open("rb") as f:
            f.seek(max(0, os.fstat(f.fileno()).st_size - n))
            return f.read(n).decode(errors="replace").strip()
    except OSError:
        return ""


def probe():
    with urllib.request.urlopen("http://127.0.0.1:8080/", timeout=3) as f:
        answer = f.read(128).decode().strip()
    if not re.fullmatch("QuietDock OK [a-f0-9]{32}", answer):
        raise ValueError("На порту 8080 ответил другой сервис")
    return answer


def install(text, root=Path("/work")):
    if not isinstance(text, str) or not text.strip() or len(text.encode()) > 65536:
        raise ValueError("Нужен Compose в UTF-8 до 64 КиБ")
    tmp = root / ".candidate.yaml"
    try:
        with tmp.open("w", encoding="utf-8") as f:
            os.fchmod(f.fileno(), 0o600)
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        run(["docker", "compose", "-p", "home", "-f", str(tmp), "config", "-q"])
        tmp.replace(root / "home.yaml")
    finally:
        tmp.unlink(missing_ok=True)
    return "Файл проверен и сохранён. Нажмите «Запустить проект»."


def start_ssh(key):
    # One explicit public key per boot. Never accept authorized_keys options.
    if not isinstance(key, str) or not re.fullmatch(
            r"ssh-ed25519 [A-Za-z0-9+/]{68}(?: [^\r\n]*)?", key.strip()):
        raise ValueError("Нужна одна строка из открытого ключа ssh-ed25519 (.pub)")
    auth = Path("/run/quietdock.pub")
    if auth.exists():
        raise ValueError("Ключ уже задан. Для замены выключите Ubuntu.")
    host = Path("/data/ssh/host_ed25519")
    host.parent.mkdir(mode=0o700, exist_ok=True)
    if not host.exists():
        run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(host)])
    fingerprint = run(["ssh-keygen", "-lf", str(host) + ".pub"])
    Path("/run/sshd").mkdir(mode=0o755, exist_ok=True)
    try:
        auth.write_text(" ".join(key.split()[:2]) + "\n")
        run(["ssh-keygen", "-lf", str(auth)])
        run(["/usr/sbin/sshd", "-f", "/opt/qd/sshd_config"])
    except Exception:
        auth.unlink(missing_ok=True)
        raise
    return "SSH включён до выключения Ubuntu. Отпечаток сервера\n" + fingerprint


def operate(action, body):
    try:
        if action == "deploy":
            if sp.run(["docker", "image", "inspect", "quietdock/probe:1"],
                      stdout=sp.DEVNULL, stderr=sp.DEVNULL, timeout=30).returncode:
                run(["docker", "import", "/opt/qd/probe.tar", "quietdock/probe:1"])
            run(COMPOSE + ["up", "-d", "--force-recreate"])
            for i in range(10):
                try:
                    msg = probe()
                    break
                except OSError:
                    if i == 9:
                        raise
                    time.sleep(1)
        elif action == "remove":
            msg = run(COMPOSE + ["down"]) or "Проба остановлена"
        elif action == "check":
            msg = probe()
        elif action == "install":
            msg = install(body)
        elif action == "ssh":
            msg = start_ssh(body)
        elif action in ("up", "down"):
            args = ["up", "-d", "--no-build"] if action == "up" else ["down"]
            msg = run(USER + args, timeout=600) or "Готово"
        else:
            raise ValueError("Недопустимая операция")
    except Exception as e:
        msg = f"Ошибка. {e}"
    with LOCK:
        TASK.update(busy=False, result=msg)


def respond(req):
    op = req.get("op")
    if op == "status":
        with LOCK:
            status = TASK.copy()
        status.update(version="", containers=[], log="", installed=Path("/work/home.yaml").is_file())
        try:
            version = api("/version")["Version"]
            data = api("/containers/json?all=1")
            status.update(version=version, containers=[
                {"id": c["Id"][:12], "name": c["Names"][0].lstrip("/")[:90],
                 "state": c["State"], "image": c["Image"][:120]} for c in data[:40]])
        except Exception as e:
            status["log"] = str(e) + "\n" + tail(LOG, 1800)
        return status
    if op not in ALLOWED:
        return {"error": "Неизвестная команда"}
    with LOCK:
        if TASK["busy"]:
            return {"error": "Дождитесь завершения операции"}
        if op == "shutdown":
            STOP.set()
        else:
            TASK.update(busy=True, result="")
            threading.Thread(target=operate, args=(op, req.get("body")), daemon=True).start()
    return {"ok": True}


def handle(conn, cid):
    if cid != 2:
        return
    conn.settimeout(8)
    with conn.makefile("rb") as stream:
        line = stream.readline(150001)
    if len(line) > 150000 or not line.endswith(b"\n"):
        return
    obj = json.loads(line)
    if isinstance(obj, dict):
        conn.sendall(json.dumps(respond(obj), ensure_ascii=False).encode() + b"\n")


def supervise():
    delay = 2
    while not STOP.is_set():
        # A stale PID file can remain after a daemon crash in the same guest.
        Path("/run/docker.pid").unlink(missing_ok=True)
        started = time.monotonic()
        with LOG.open("wb") as log:
            proc = sp.Popen(["dockerd", "--host=unix:///run/docker.sock",
                             "--exec-opt=native.cgroupdriver=cgroupfs",
                             "--storage-driver=overlay2", "--log-level=warn",
                             "--log-opt=max-size=4m", "--log-opt=max-file=2"],
                            stdin=sp.DEVNULL, stdout=log, stderr=sp.STDOUT)
            while proc.poll() is None:
                if STOP.wait(1):
                    proc.terminate()
                    try:
                        proc.wait(45)
                    except sp.TimeoutExpired:
                        proc.kill()
                        proc.wait()
                    return
            print("dockerd exited", proc.returncode, tail(LOG, 800))
        if time.monotonic() - started > 120:
            delay = 2
        STOP.wait(delay)
        delay = min(delay * 2, 60)


def main():
    import ocr
    os.umask(0o022)
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as server:
        server.bind((socket.VMADDR_CID_ANY, PORT))
        server.listen(4)
        server.settimeout(2)
        worker = threading.Thread(target=supervise)
        worker.start()
        threading.Thread(target=ocr.serve, args=(STOP,), daemon=True).start()
        print("QuietDock: vsock ready")
        while not STOP.is_set():
            try:
                c, addr = server.accept()
                with c:
                    handle(c, addr[0])
            except socket.timeout:
                continue
            except (OSError, ValueError, TypeError) as e:
                print("vsock:", e)
        worker.join()
    os.chdir("/")
    os.sync()
    for path in ["/var/lib/containerd", "/var/lib/docker", "/work", "/data"]:
        sp.run(["umount", path], timeout=15, check=False)
    os.sync()
    if ctypes.CDLL(None).reboot(0x4321FEDC) != 0:
        print("Power off failed")
        while True:
            time.sleep(60)


if __name__ == "__main__":
    main()
