# SPDX-License-Identifier: GPL-2.0-or-later
from pathlib import Path
import re
import unittest

ROOT=Path(__file__).resolve().parents[1]

class StackTests(unittest.TestCase):
    def test_contract(self):
        host=(ROOT/"App/Bridge.mm").read_text()
        ui=(ROOT/"App/QuietDock.swift").read_text()
        agent=(ROOT/"guest/agent/src/main.rs").read_text()
        port=re.search(r"const PORT: u32 = ([0-9]+);",agent)[1]
        allowed=re.search(r"const ALLOWED: .*?= &\[(.*?)\];",agent,re.S)[1]
        self.assertIn(f"connect_vsock({port},",host)
        self.assertIn("connect_vsock(47002,",host)
        self.assertIn("Listener::bind(47002)",agent)
        self.assertIn("tini -- /opt/qd/qd-agent",(ROOT/"guest/init").read_text())
        self.assertNotIn(".applicationSupportDirectory",ui)
        self.assertIn('image_init = "/opt/qd/init"',host)
        self.assertEqual(set(re.findall(r'send\("([a-z]+)"',ui)),set(re.findall(r'"([a-z]+)"',allowed))|{"status"})
        self.assertIn("tcp:0.0.0.0:8080-10.0.2.15:8080",host)
        self.assertIn("ip addr replace 10.0.2.15/24",(ROOT/"guest/init").read_text())
        self.assertNotIn("tcp://",(ROOT/"guest/agent/src/engine.rs").read_text())
