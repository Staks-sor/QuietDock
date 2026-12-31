# SPDX-License-Identifier: GPL-2.0-or-later
import hashlib
import io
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
            self.assertEqual(m.restore_check(archive, manifest), 1)
            with self.assertRaises(ValueError):
                m.restore_check(archive, "wrong")
            with self.assertRaises(ValueError):
                m.restore_check(self.archive(Path(d), "work/../../outside"), "wrong")
            self.assertEqual(list(Path(d).iterdir()), [archive])

    running = b"a"*64 + b" quietdock/probe:1 true false quietdock probe\n"
    ok = running + b"QuietDock OK " + b"b"*32 + b"\n"

    @patch.object(m, "ssh")
    def test_recover_only_same_running_probe(self, ssh):
        state = {}
        ssh.return_value = self.running + b"failed\n"
        for n in range(6):
            t = 5000 + 60*n
            result = m.check(state, t)
            state["last"] = t
            self.assertEqual(result, "recheck" if n == 2 else "probe-error")
        self.assertEqual(sum("docker restart" in c.args[0] for c in ssh.call_args_list), 1)
        ssh.return_value = self.ok
        self.assertEqual(m.check(state, 5360), "ok")
        ssh.return_value = self.ok.replace(b"b"*32, b"c"*32)
        self.assertEqual(m.check(state, 5420), "volume-changed")

    @patch.object(m, "ssh")
    def test_never_start_stopped_or_unreachable(self, ssh):
        ssh.side_effect = [self.running.replace(b"true", b"false"), sp.TimeoutExpired("ssh", 5),
                           self.running.replace(b"quietdock/probe", b"other/probe")]
        state = {}
        for result in ["inactive", "unreachable", "inactive"]:
            self.assertEqual(m.check(state, 4000), result)
        self.assertEqual(ssh.call_count, 3)

    @patch.object(m.sp, "run")
    def test_profile_notice(self, run):
        run.return_value.returncode = 0
        with tempfile.TemporaryDirectory() as d, patch.object(m, "STATE", Path(d)):
            stamp = 1800000000
            expiry = m.datetime.fromtimestamp(stamp, m.timezone.utc).isoformat()
            (m.STATE / "installed-expiry").write_text(expiry)
            state = {}
            m.remind(state, stamp - 49*3600)
            run.assert_not_called()
            m.remind(state, stamp - 48*3600)
            m.remind(state, stamp - 47*3600)
            run.assert_called_once()
