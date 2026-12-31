# SPDX-License-Identifier: GPL-2.0-or-later
import json
from pathlib import Path
import unittest
from unittest.mock import patch
from scripts import nightly as n


class NightlyTests(unittest.TestCase):
    def test_schedule(self):
        for now in (0, 3600, 6899):
            self.assertTrue(n.due(now, now + 48*3600))
            self.assertFalse(n.due(now, now + 48*3600 + 1))
        for now in (6900, 7200, 36000, 86399):
            self.assertFalse(n.due(now, now + 300))

    @patch.object(n.time, "sleep")
    @patch.object(n.time, "time", return_value=1800)
    @patch.object(n.device, "device", return_value="phone")
    @patch.object(n.sp, "run")
    @patch.object(n.device, "preferences")
    def test_matching_shutdown(self, preferences, copy, device, clock, sleep):
        ready = dict(auto=True, lastServerDisplay=dict(state="dimmed", renewalID=""))
        request = {}

        def send(command, **kwargs):
            self.assertEqual(command[3:5], ["copy", "to"])
            request.update(json.loads(Path(command[command.index("--source")+1]).read_text()))

        copy.side_effect = send
        for state, match, phone in [("failed", True, "phone"), ("stopped", False, "phone"),
                                    ("stopped", True, "other"), ("stopped", True, "phone")]:
            device.return_value = phone
            replies = iter([ready, None])

            def reply(*args):
                return next(replies) or dict(auto=True, lastServerDisplay=dict(
                    state=state, renewalID=request["id"] if match else "stale"))

            preferences.side_effect = reply
            if state == "stopped" and match and phone == "phone":
                n.request("phone", "app", 4000)
            else:
                with self.assertRaises(ValueError):
                    n.request("phone", "app", 4000)

    @patch.object(n.time, "time", return_value=1800)
    @patch.object(n.sp, "run")
    @patch.object(n.device, "preferences")
    def test_busy_or_legacy_app_is_untouched(self, preferences, copy, clock):
        for state, auto in (("visible", True), ("dimmed", False), ("inactive", True)):
            preferences.return_value = dict(auto=auto, lastServerDisplay=dict(state=state, renewalID=""))
            with self.assertRaises(ValueError):
                n.request("phone", "app", 4000)
        preferences.return_value = dict(auto=True, lastServerDisplay=dict(state="dimmed"))
        with self.assertRaises(ValueError):
            n.request("phone", "app", 4000)
        copy.assert_not_called()

    @patch.object(n.time, "sleep")
    @patch.object(n.device, "preferences", return_value={"lastServerDisplay": {"state": "visible", "renewalID": ""}})
    @patch("scripts.maintenance.check")
    def test_restart_requires_healthy_same_volume(self, check, preferences, sleep):
        import tempfile
        with tempfile.TemporaryDirectory() as folder, patch.object(n, "STATE", Path(folder)), patch("builtins.print"):
            (n.STATE / "status.json").write_text('{"identity":"original"}')
            check.side_effect = ["unreachable", "ok"]
            n.verify("phone", "app")
            check.assert_called_with({"identity": "original"})
            check.side_effect = None
            check.return_value = "volume-changed"
            with self.assertRaises(ValueError):
                n.verify("phone", "app")
