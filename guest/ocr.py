# SPDX-License-Identifier: GPL-2.0-or-later
"""One local HTTP client at a time. iOS opens the private vsock stream."""
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import socket
import struct

PORT = 47002
MAX_IMAGE = 8 << 20
MAX_REPLY = 1 << 20


def receive(conn, length):
    data = bytearray()
    while len(data) < length:
        chunk = conn.recv(min(65536, length - len(data)))
        if not chunk:
            raise ConnectionError("Vision disconnected")
        data.extend(chunk)
    return data


class VisionBridge:
    def __init__(self, listener):
        self.listener = listener
        self.conn = None

    def close(self):
        if self.conn is not None:
            self.conn.close()
            self.conn = None

    def recognize(self, image):
        if self.conn is None:
            conn, address = self.listener.accept()
            if address[0] != 2:
                conn.close()
                raise ConnectionError("Unexpected peer")
            self.conn = conn
            conn.settimeout(45)
        try:
            self.conn.sendall(struct.pack("!I", len(image)))
            self.conn.sendall(image)
            size, = struct.unpack("!I", receive(self.conn, 4))
            if not 0 < size <= MAX_REPLY:
                raise ConnectionError("Invalid response size")
            result = json.loads(receive(self.conn, size))
            if not isinstance(result, dict) or type(result.get("ok")) is not bool:
                raise ConnectionError("Invalid OCR result")
            return result
        except (OSError, ValueError):
            self.close()
            raise


class OCRHandler(BaseHTTPRequestHandler):
    timeout = 15

    def log_message(self, *args):
        pass  # Keep document names and contents out of the guest console.

    def reply(self, status, result):
        data = json.dumps(result, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def fail(self, status, message):
        self.reply(status, {"ok": False, "error": message})

    def do_POST(self):
        if self.path != "/ocr":
            return self.fail(404, "Use POST /ocr")
        if "Transfer-Encoding" in self.headers or len(self.headers.get_all("Content-Length", [])) != 1:
            return self.fail(411, "Content-Length required")
        try:
            size = int(self.headers["Content-Length"])
        except ValueError:
            return self.fail(400, "Invalid Content-Length")
        if not 0 < size <= MAX_IMAGE + 16384:
            return self.fail(413, "Expected one image up to 8 MiB")
        data = self.rfile.read(size)
        if len(data) != size:
            return self.fail(400, "Incomplete body")
        if self.headers.get_content_type() == "multipart/form-data":
            head = self.headers["Content-Type"].encode("latin1")
            msg = BytesParser(policy=default).parsebytes(b"Content-Type: " + head + b"\r\n\r\n" + data)
            parts = list(msg.iter_parts())
            if msg.defects or len(parts) != 1 or parts[0].get_param("name", header="content-disposition") != "file":
                return self.fail(400, "Expected a single file field")
            data = parts[0].get_payload(decode=True) or b""
        if len(data) > MAX_IMAGE:
            return self.fail(413, "Image over 8 MiB")
        if not data.startswith((b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff")):
            return self.fail(415, "Expected PNG or JPEG")
        try:
            result = self.server.bridge.recognize(data)
        except (OSError, ValueError):
            return self.fail(503, "Apple Vision unavailable. Keep QuietDock open and retry.")
        self.reply(200 if result["ok"] else 422, result)


def serve(stop):
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as listener:
        listener.bind((socket.VMADDR_CID_ANY, PORT))
        listener.listen(1)
        listener.settimeout(20)
        with HTTPServer(("127.0.0.1", 8800), OCRHandler) as http:
            http.bridge = VisionBridge(listener)
            http.timeout = 2
            print("QuietDock: OCR ready")
            try:
                while not stop.is_set():
                    http.handle_request()
            finally:
                http.bridge.close()
