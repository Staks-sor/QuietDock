# SPDX-License-Identifier: GPL-2.0-or-later
import http.client
import json
import socket
import struct
import threading
import unittest
from unittest.mock import Mock

from guest import ocr


class OCRTests(unittest.TestCase):
    def setUp(self):
        self.listener = Mock()
        self.bridge = ocr.VisionBridge(self.listener)
        self.addCleanup(self.bridge.close)

    def connection(self, cid=2):
        a, b = socket.socketpair()
        self.addCleanup(a.close)
        self.addCleanup(b.close)
        self.listener.accept.return_value = (a, (cid, 1234))
        b.settimeout(2)
        return b

    def test_frames(self):
        peer = self.connection()
        for value in ("Накладная № 42", "Итого 150,00"):
            reply = json.dumps({"ok": True, "text": value}, ensure_ascii=False).encode()
            peer.sendall(struct.pack("!I", len(reply)) + reply)
            self.assertEqual(self.bridge.recognize(b"abc")["text"], value)
            self.assertEqual(ocr.receive(peer, 7), b"\0\0\0\x03abc")
        self.listener.accept.assert_called_once()

    def test_invalid_sender(self):
        self.connection(3)
        with self.assertRaises(ConnectionError):
            self.bridge.recognize(b"abc")

    def test_bad_reply_drops_connection(self):
        for frame in (struct.pack("!I", ocr.MAX_REPLY + 1), b"\0\0\0\x03xy", b"\0\0\0\x02{}"):
            peer = self.connection()
            peer.sendall(frame)
            peer.shutdown(socket.SHUT_WR)
            with self.assertRaises(ConnectionError):
                self.bridge.recognize(b"abc")
            self.assertIsNone(self.bridge.conn)

    def post(self, data, mime, path="/ocr", length=None):
        with ocr.HTTPServer(("127.0.0.1", 0), ocr.OCRHandler) as server:
            server.bridge = self.bridge
            server.timeout = 3
            thread = threading.Thread(target=server.handle_request)
            thread.start()
            conn = http.client.HTTPConnection(*server.server_address, timeout=3)
            try:
                headers = {"Content-Type": mime}
                if length:
                    headers["Content-Length"] = str(length)
                conn.request("POST", path, data, headers)
                res = conn.getresponse()
                return res.status, json.loads(res.read())
            finally:
                conn.close()
                thread.join(4)

    def test_http(self):
        img = b"\x89PNG\r\n\x1a\n\xff\0\n"
        self.bridge.recognize = Mock(return_value={"ok": True, "text": "Итого"})
        multi = (b'--test\r\nContent-Disposition: form-data; name="file"; filename="a.png"\r\n'
                 b'Content-Type: image/png\r\n\r\n' + img + b'\r\n--test--\r\n')
        for data, mime in [(img, "image/png"), (multi, "multipart/form-data; boundary=test")]:
            code, reply = self.post(data, mime)
            self.assertEqual((code, reply["text"]), (200, "Итого"))
            self.bridge.recognize.assert_called_with(img)
        self.bridge.recognize.return_value = {"ok": False, "error": "invalid"}
        self.assertEqual(self.post(img, "image/png")[0], 422)
        self.bridge.recognize.side_effect = TimeoutError()
        self.assertEqual(self.post(img, "image/png")[0], 503)

    def test_http_rejects_bad_requests(self):
        self.assertEqual(self.post(b"x", "image/png")[0], 415)
        self.assertEqual(self.post(b"x", "image/png", "/other")[0], 404)
        self.assertEqual(self.post(b"x", "image/png", length=9000000)[0], 413)
        self.assertEqual(self.post(b"x", "multipart/form-data; boundary=x")[0], 400)
        self.listener.accept.assert_not_called()
