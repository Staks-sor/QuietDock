# SPDX-License-Identifier: GPL-2.0-or-later
import json
from pathlib import Path
import socket
import subprocess as sp
import tempfile
import time
import unittest
from unittest.mock import patch
import urllib.request
import yaml
from guest import agent

ROOT = Path(__file__).resolve().parents[1]


class ServerTests(unittest.TestCase):
    def test_build(self):
        for script in [ROOT/"build.command", ROOT/"guest/init", *ROOT.glob("scripts/*.sh")]:
            sp.run(["bash","-n",str(script)],check=True)
        project = yaml.safe_load((ROOT/"project.yml").read_text())
        self.assertIn("QuietDock",project["targets"])
        svc = yaml.safe_load((ROOT/"guest/compose.yaml").read_text())["services"]["probe"]
        self.assertEqual(svc["restart"],"unless-stopped")
        self.assertEqual(svc["pull_policy"],"never")
        self.assertEqual(svc["ports"],["8080:8080"])
        self.assertEqual(svc["volumes"],["probe-data:/state"])
        self.assertEqual(svc["security_opt"],["no-new-privileges:true"])

    def test_disk(self):
        src = (ROOT/"guest/init").read_text()
        self.assertIn("skip=1024 count=27",src)
        self.assertIn("KERNARIUM NEW USER DATA v1\\n",src)
        self.assertEqual(len(b"KERNARIUM NEW USER DATA v1\n"),27)
        self.assertNotIn("mkfs.ext4 -F",src)

    def test_only_new_disk_can_be_formatted(self):
        src = (ROOT/"guest/init").read_text()
        probe = src[src.index("rc=0\n"):src.index("e2fsck -p")]
        probe = probe.replace("/run/qd-new-disk", "expected")
        harness = """set -euo pipefail
part=partition
blkid() { printf '%s' "$fs_type"; return "$probe_status"; }
fail() { exit 9; }
mkfs.ext4() { echo create; }
""" + probe
        marker = b"KERNARIUM NEW USER DATA v1\n"
        with tempfile.TemporaryDirectory() as d:
            for status, fs, data, expected in [
                (0, "", marker, "create"), (2, "", marker, "create"),
                (0, "ext4", marker, "keep"), (0, "xfs", marker, "reject"),
                (2, "", marker[:-1], "reject"), (0, "", bytes(27), "reject"),
                (4, "", marker, "reject")
            ]:
                with self.subTest(status=status, fs=fs, expected=expected):
                    (Path(d)/"partition").write_bytes(bytes(1024) + data)
                    result = sp.run(["bash", "-c", harness], cwd=d, capture_output=True,
                                    env={"fs_type":fs, "probe_status":str(status), "PATH":"/usr/bin:/bin"})
                    self.assertEqual(result.returncode, 9 if expected == "reject" else 0)
                    self.assertEqual(b"create" in result.stdout, expected == "create")

    def test_transport(self):
        for cid in [2,3]:
            a,b = socket.socketpair()
            with a,b:
                a.settimeout(.2)
                a.sendall(b'{"op":"exec","body":"id"}\n')
                agent.handle(b,cid)
                if cid==2:
                    self.assertIn("error",json.loads(a.recv(400)))
                else:
                    with self.assertRaises(socket.timeout):
                        a.recv(1)

    def test_busy_and_shutdown(self):
        with patch.dict(agent.TASK,busy=True):
            self.assertIn("error",agent.respond({"op":"shutdown"}))
            self.assertFalse(agent.STOP.is_set())
        with patch.object(agent,"STOP") as stop:
            self.assertTrue(agent.respond({"op":"shutdown"})["ok"])
            stop.set.assert_called_once()

    def test_install(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            with patch.object(agent,"run") as run:
                agent.install("first",root)
                run.side_effect=RuntimeError("bad yaml")
                with self.assertRaises(RuntimeError):
                    agent.install("second",root)
                with self.assertRaises(ValueError):
                    agent.install("a"*65537,root)
                self.assertEqual((root/"home.yaml").read_text(),"first")
                self.assertFalse((root/".candidate.yaml").exists())

    def test_offline(self):
        with patch.object(agent,"api",side_effect=OSError("offline")):
            value=agent.respond({"op":"status"})
            self.assertFalse(value["version"])
            self.assertIn("offline",value["log"])

    def test_ssh_rejects_non_public_keys_and_options(self):
        key = "ssh-ed25519 " + "A" * 68
        for value in (None, "", "PRIVATE KEY", "command=id " + key, key + "\n" + key):
            with self.assertRaises(ValueError):
                agent.start_ssh(value)

    def test_status(self):
        with patch.object(agent,"api",side_effect=[{"Version":"1.0"},
             [{"Names":["/nginx"],"Id":"123","Image":"nginx","State":"running"}]]):
            value=agent.respond({"op":"status"})
            self.assertEqual(value["version"],"1.0")
            self.assertEqual(value["containers"][0]["name"],"nginx")

    def test_probe_restarts(self):
        with tempfile.TemporaryDirectory() as d:
            app=str(Path(d)/"probe")
            # Bind loopback on a random free port only for the test.
            with socket.socket() as sock:
                sock.bind(("127.0.0.1",0))
                port=sock.getsockname()[1]
            src=(ROOT/"guest/probe.c").read_text().replace("INADDR_ANY","INADDR_LOOPBACK").replace("htons(8080)",f"htons({port})")
            sp.run(["cc","-Wall","-Wextra","-Werror","-x","c","-","-o",app],input=src,text=True,check=True)
            responses=[]
            for _ in range(2):
                proc=sp.Popen([app],cwd=d)
                try:
                    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
                    # The first launch of a freshly linked executable can take seconds on macOS.
                    deadline = time.monotonic() + 10
                    while True:
                        try:
                            with opener.open(f"http://127.0.0.1:{port}/",timeout=1) as r:
                                responses.append(r.read().decode().strip())
                            break
                        except OSError:
                            self.assertIsNone(proc.poll(), "probe exited before serving HTTP")
                            if time.monotonic() >= deadline:
                                raise
                            time.sleep(.05)
                finally:
                    proc.terminate()
                    proc.wait(3)
            self.assertEqual(len(responses),2)
            self.assertRegex(responses[0],r"^QuietDock OK [a-f0-9]{32}$")
            self.assertEqual(responses[0],responses[1])
