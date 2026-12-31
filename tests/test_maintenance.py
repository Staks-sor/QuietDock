# SPDX-License-Identifier: GPL-2.0-or-later
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess as sp
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from scripts import maintenance as m


class MaintenanceTests(unittest.TestCase):
    def archive(self, root, filename):
        path = root / "data.tgz"
        with tarfile.open(path, "w:gz") as obj:
            info = tarfile.TarInfo(filename)
            info.size = 3
            obj.addfile(info, io.BytesIO(b"abc"))
        return path

    def test_restore(self):
        with tempfile.TemporaryDirectory() as d, patch.object(m, "STATE", Path(d)):
            name = m.VOLUME + "/instance"
            archive = self.archive(Path(d), name)
            digest = hashlib.sha256(b"abc").hexdigest()
            manifest = hashlib.sha256(f"{digest}  {name}\n".encode()).hexdigest()
            with archive.open("rb") as f:
                self.assertEqual(m.restore_check(f, manifest), (1, 5))
                with self.assertRaises(ValueError):
                    m.restore_check(f, "wrong")
            with self.archive(Path(d), "work/../../outside").open("rb") as f:
                with self.assertRaisesRegex(ValueError, "Unexpected archive member"):
                    m.restore_check(f, "wrong")
            self.assertEqual(list(Path(d).iterdir()), [archive])

    def snapshot(self):
        root = m.BACKUPS / "20261231T000000Z"
        root.mkdir()
        name = m.VOLUME + "/instance"
        archive = self.archive(root, name)
        digest = hashlib.sha256(b"abc").hexdigest()
        info = dict(files=1, sha256=hashlib.sha256(archive.read_bytes()).hexdigest(),
                    manifest=hashlib.sha256(f"{digest}  {name}\n".encode()).hexdigest())
        entry = root / "metadata.json"
        entry.write_text(json.dumps(info))
        return entry, info

    @patch.object(m, "ssh")
    def test_invalid_backup_stays_on_mac(self, ssh):
        with tempfile.TemporaryDirectory() as d, patch.multiple(m, STATE=Path(d), BACKUPS=Path(d)):
            with self.assertRaisesRegex(ValueError, "No backup"):
                m.rehearse()
            entry, info = self.snapshot()
            for bad in [[], dict(info, files=2), dict(info, manifest="wrong"), dict(info, sha256="wrong")]:
                entry.write_text(json.dumps(bad))
                with self.assertRaises(ValueError):
                    m.rehearse()
            ssh.assert_not_called()

    @patch.object(m, "ssh")
    def test_rehearsal_uses_private_copy_and_requires_probe(self, ssh):
        with tempfile.TemporaryDirectory() as d, patch.multiple(m, STATE=Path(d), BACKUPS=Path(d)):
            entry, info = self.snapshot()

            def verify(command, source, timeout):
                self.assertEqual(source.read(), (entry.parent / "data.tgz").read_bytes())
                self.assertLess(command.index(info["manifest"]), command.index("docker create"))
                self.assertIn(f"src=$tmp/{m.VOLUME},dst=/state,readonly", command)
                self.assertIn("127.0.0.1::8080", command)
                self.assertIn("trap cleanup EXIT", command)
                return b"probe-ok\n"

            ssh.side_effect = verify
            with patch("builtins.print") as output:
                m.rehearse()
                output.assert_called_once()
            ssh.side_effect = None
            ssh.return_value = b""
            with self.assertRaisesRegex(ValueError, "Restore mismatch"):
                m.rehearse()

    def test_rehearsal_does_not_block_observation(self):
        with tempfile.TemporaryDirectory() as d, patch.object(m, "STATE", Path(d)), \
                patch.object(m.sys, "argv", ["maintenance.py", "rehearse"]), \
                patch.object(os, "umask"), patch.object(m, "rehearse") as run:
            with (m.STATE / "lock").open("a") as observer:
                m.fcntl.flock(observer, m.fcntl.LOCK_EX)
                m.main()
                run.assert_called_once()
            with (m.STATE / "rehearse.lock").open("a") as other:
                m.fcntl.flock(other, m.fcntl.LOCK_EX)
                with self.assertRaises(BlockingIOError):
                    m.main()

    running = b"a"*64 + b" quietdock/probe:1 true false quietdock probe\n"
    ok = running + b"QuietDock OK " + b"b"*32 + b"\n"

    @patch.object(m, "ssh")
    def test_mac_only_observes(self, ssh):
        state = {}
        ssh.return_value = self.running + b"failed\n"
        for _ in range(6):
            self.assertEqual(m.check(state), "probe-error")
        self.assertEqual(ssh.call_count, 6)
        for call in ssh.call_args_list:
            self.assertNotIn("restart", call.args[0])
        ssh.return_value = self.ok
        self.assertEqual(m.check(state), "ok")
        ssh.return_value = self.ok.replace(b"b"*32, b"c"*32)
        self.assertEqual(m.check(state), "volume-changed")

    @patch.object(m, "ssh")
    def test_never_start_stopped_or_unreachable(self, ssh):
        ssh.side_effect = [self.running.replace(b"true", b"false"), sp.TimeoutExpired("ssh", 5),
                           self.running.replace(b"quietdock/probe", b"other/probe")]
        state = {}
        for result in ["inactive", "unreachable", "inactive"]:
            self.assertEqual(m.check(state), result)
        self.assertEqual(ssh.call_count, 3)

    @patch.object(m.sp, "run")
    def test_profile_notice(self, run):
        run.return_value.returncode = 0
        with tempfile.TemporaryDirectory() as d, patch.multiple(m, STATE=Path(d), HOME=Path(d)):
            stamp = 1800000000
            expiry = m.datetime.fromtimestamp(stamp, m.timezone.utc).isoformat()
            (m.STATE / "installed-expiry").write_text(expiry)
            state = {}
            m.remind(state, stamp - 49*3600)
            run.assert_not_called()
            m.remind(state, stamp - 48*3600)
            m.remind(state, stamp - 47*3600)
            run.assert_called_once()
            job = Path(d) / "Library/LaunchAgents/org.quietdock.renew.plist"
            job.parent.mkdir(parents=True)
            job.touch()
            run.reset_mock()
            m.remind({}, stamp - 25*3600)
            run.assert_not_called()
            m.remind({}, stamp - 24*3600)
            run.assert_called_once()
