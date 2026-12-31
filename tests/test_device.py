# SPDX-License-Identifier: GPL-2.0-or-later
import subprocess as sp
import plistlib
from pathlib import Path
import unittest
from unittest.mock import patch
from scripts import device

IDENT = '12345678-0000000000000000'
BASE = dict(simulator=False, platform="com.apple.platform.iphoneos", interface="usb",
            available=True, modelCode="iPhone12,1", identifier=IDENT)

@patch("builtins.print", new=lambda *args, **kwargs: None)
class MacInstallerTests(unittest.TestCase):
    def test_syntax(self):
        sp.run(["bash","-n","Install.command"],check=True)
        sp.run(["bash","-n","Renew.command"],check=True)

    def test_usb_target(self):
        self.assertEqual(device.select_device([BASE,dict(BASE,modelCode="iPhone15,1")]),IDENT)
        for change in ({"available":False},{"interface":"wifi"},{"simulator":True},
                       {"modelCode":"iPhone12,3"},{"identifier":"unknown"}):
            self.assertIsNone(device.select_device([dict(BASE,**change)]))

    def test_multiple_targets(self):
        self.assertIsNone(device.select_device([BASE,BASE]))
        self.assertIsNone(device.select_device([]))

    def test_device_pin(self):
        record = {"hardwareProperties": {"udid": IDENT},
                  "connectionProperties": {"pairingState": "paired", "transportType": "wired"},
                  "deviceProperties": {"developerModeStatus": "enabled"}}
        def listing(command, timeout):
            return device.json.dumps([BASE] if command[1] == "xcdevice"
                                     else {"result": {"devices": [record]}})
        with patch.object(device, "PIN") as pin, patch.object(device.sp, "check_output", side_effect=listing):
            pin.read_text.return_value = IDENT + "\n"
            self.assertEqual(device.device(), IDENT)
            record["connectionProperties"]["transportType"] = "localNetwork"
            self.assertIsNone(device.device())
            record["connectionProperties"]["transportType"] = "wired"
            record["deviceProperties"]["developerModeStatus"] = "disabled"
            with self.assertRaisesRegex(ValueError, "режим разработчика"):
                device.device()
            pin.read_text.return_value = "12345678-0000000000000001"
            with self.assertRaisesRegex(ValueError, "USB"):
                device.device()

    def test_teams(self):
        subject="subject=\n    OU=ABCDEFGHIJ\n    CN=Sample\n"
        self.assertEqual(device.select_team([subject,subject]),"ABCDEFGHIJ")
        self.assertIsNone(device.select_team([subject,"OU=1234567890"]))
        self.assertIsNone(device.select_team([]))

    def test_no_team(self):
        with patch.object(device,"device",return_value=IDENT), patch.object(device,"team",return_value=None), patch.object(device.sp,"run") as run:
            with self.assertRaises(ValueError):
                device.build_install()
            run.assert_not_called()

    def test_swapped_phone(self):
        with patch.object(device,"device",side_effect=[IDENT,None]), patch.object(device,"team",return_value="ABCDEFGHIJ"), patch.object(device.sp,"run") as run:
            with self.assertRaises(ValueError):
                device.build_install()
            self.assertEqual([x.args[0][0] for x in run.call_args_list],["xcodebuild","codesign"])

    @patch.object(device.sp, "check_output", return_value=b'{"result":{"apps":[],"matchingBundleIdentifier":"org.quietdock.personal.tabcdefghij"}}')
    def test_install_pipeline(self, listing):
        with patch.object(device,"device",return_value=IDENT), patch.object(device,"team",return_value="ABCDEFGHIJ"), patch.object(device.sp,"run") as run:
            device.build_install()
            build = run.call_args_list[0].args[0]
            self.assertIn("-allowProvisioningDeviceRegistration", build)
            self.assertIn("--bundle-id", listing.call_args.args[0])
            self.assertEqual(build[build.index("-destination") + 1], "platform=iOS,id=" + IDENT)
            self.assertEqual(run.call_args.args[0][:7],
                             ["xcrun","devicectl","device","install","app","--device",IDENT])

    @patch.object(device.sp, "check_output", return_value=b'{"result":{"apps":[{}]}}')
    def test_update_guard(self, listing):
        def copy(command, **kwargs):
            self.assertEqual(command[3:5], ["copy", "from"])
            Path(command[-1]).write_bytes(plistlib.dumps(prefs))

        with patch.object(device.sp, "run", side_effect=copy):
            for first in (True, False):
                for state in ("dimmed", "visible", "inactive", "failed", "idle", "unknown"):
                    prefs = dict(lastServerDisplay=dict(state=state), auto=True)
                    with self.assertRaisesRegex(ValueError, "Установка отменена"):
                        device.require_stopped(IDENT, "test", allow_first_install=first)
                for state, auto in (("idle", False), ("stopped", True)):
                    prefs = dict(lastServerDisplay=dict(state=state), auto=auto)
                    device.require_stopped(IDENT, "test", allow_first_install=first)

    @patch.object(device.sp, "check_output", return_value=b'{"result":{"apps":[]}}')
    def test_incomplete_listing_does_not_allow_install(self, listing):
        with patch.object(device.sp, "run", side_effect=sp.TimeoutExpired("copy", 35)):
            with self.assertRaises(sp.TimeoutExpired):
                device.require_stopped(IDENT, "test", allow_first_install=True)
