# SPDX-License-Identifier: GPL-2.0-or-later
import json
from pathlib import Path
import re
import socket
import subprocess as sp
import threading
import unittest
from unittest.mock import patch
from guest import agent

ROOT=Path(__file__).resolve().parents[1]

class StackTests(unittest.TestCase):
    def test_api_round_trip(self):
        a,b=socket.socketpair()
        with a,b,patch.object(agent,"api",side_effect=[{"Version":"demo"},[]]):
            thread=threading.Thread(target=agent.handle,args=(b,2))
            thread.start()
            a.settimeout(2)
            a.sendall(b'{"op":"sta')
            a.sendall(b'tus"}\n')
            response=json.loads(a.recv(4096))
            thread.join(2)
            self.assertFalse(thread.is_alive())
            self.assertEqual(response["version"],"demo")
            self.assertFalse(response["busy"])

    def test_contract(self):
        host=(ROOT/"App/Bridge.mm").read_text()
        ui=(ROOT/"App/QuietDock.swift").read_text()
        self.assertIn(f"connect_vsock({agent.PORT},",host)
        self.assertNotIn(".applicationSupportDirectory",ui)
        self.assertIn('image_init = "/opt/qd/init"',host)
        self.assertEqual(set(re.findall(r'send\("([a-z]+)"',ui)),set(agent.ALLOWED)|{"status"})
        self.assertIn("tcp:0.0.0.0:8080-10.0.2.15:8080",host)
        self.assertIn("ip addr replace 10.0.2.15/24",(ROOT/"guest/init").read_text())
        self.assertNotIn("tcp://",(ROOT/"guest/agent.py").read_text())

    def test_first_container(self):
        with patch.object(agent,"run") as run, patch.object(agent.sp,"run",return_value=sp.CompletedProcess([],1)), \
             patch.object(agent,"probe",return_value="ok"), patch.dict(agent.TASK,busy=True):
            agent.operate("deploy",None)
            self.assertEqual(run.call_args_list[0].args[0][:2],["docker","import"])
            self.assertEqual(run.call_args_list[1].args[0][-3:],["up","-d","--force-recreate"])
            self.assertEqual(agent.TASK,dict(busy=False,result="ok"))

    def test_down_keeps_volume(self):
        with patch.object(agent,"run",return_value="") as run, patch.dict(agent.TASK,busy=True):
            agent.operate("remove",None)
            self.assertEqual(run.call_args.args[0],agent.COMPOSE+["down"])
            self.assertFalse(agent.TASK["busy"])

    def test_failures_visible(self):
        with patch.object(agent,"run",side_effect=RuntimeError("test failure")), patch.dict(agent.TASK,busy=True):
            agent.operate("up",None)
            self.assertFalse(agent.TASK["busy"])
            self.assertIn("test failure",agent.TASK["result"])
