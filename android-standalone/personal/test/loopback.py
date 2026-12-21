"""Disposable HTTPS/WSS relay. Only accepts emulator fixtures via adb reverse; logs no payloads."""
import base64
import hashlib
import hmac
import time
import re
import http.server
import json
import ssl
import sys
import threading
from pathlib import Path

directory = Path(sys.argv[1])
lock = threading.Lock()
connections = 0


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def proof(self, payload):
        stamp = self.headers.get("Authorization", "")
        if not re.fullmatch(r"Bearer [0-9]{10}\.[a-f0-9-]{36}\.[A-Za-z0-9_-]{43}", stamp):
            return None
        issued, signature = stamp[7:].rsplit(".", 1)
        key = hmac.digest(hashlib.sha256(b"synthetic-upgrade-credential").digest(),
                          b"AirSIM/Role/v1\nagent", "sha256")
        def mac(data):
            return base64.urlsafe_b64encode(hmac.digest(key, data, "sha256")).decode().rstrip("=")
        message = ("AirSIM/Request/v1\n"+self.command+"\n"+self.path+"\n"+issued+"\n").encode()+payload
        if abs(int(issued[:10])-time.time())>90 or not hmac.compare_digest(mac(message),signature):
            return None
        return lambda status,data: mac(("AirSIM/Response/v1\n"+signature+"\n"+str(status)+"\n").encode()+data)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        proof = self.proof(raw)
        data = json.loads(raw)
        if self.path == "/v2/commands/pull" and set(data)=={"route"}:
            event = "pull"
        elif self.path == "/v2/events/update" and set(data)=={"wake","route","box"} and data["wake"]=="snapshot":
            event = "heartbeat"
        elif self.path == "/v2/events/update" and set(data)=={"wake","id","box","n","ct"} and data["wake"]=="alert":
            event = "encrypted-sms"
        else:
            event = None
        if not proof or not event or any(marker in raw for marker in (
            b"fixture", b"synthetic-", b"SYNTHETIC-BOUND-ROW", b"device_secret", b"agent_id", b"sim_slots")):
            print("FAIL private transport",flush=True)
            self.send_error(403)
            return
        print(event,flush=True)
        body = b'{"pushed":true}' if event == "encrypted-sms" else b'{"ok":true,"commands":[]}'
        status = 202 if event == "encrypted-sms" else 200
        self.send_response(status)
        self.send_header("X-AirSIM-Proof",proof(status,body))
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        global connections
        if not re.fullmatch(r"/v2/commands/connect\?route=[A-Za-z0-9_-]{43}",self.path) or not self.proof(b""):
            print("FAIL private socket",flush=True)
            self.send_error(403)
            return
        nonce = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        proof = base64.b64encode(hashlib.sha1(nonce.encode()).digest()).decode()
        self.protocol_version = "HTTP/1.1"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", proof)
        self.end_headers()
        with lock:
            connections += 1
            current = connections
        print("authenticated-wss", current, flush=True)
        if current == 1:
            print("drop-first-socket", flush=True)
            return
        self.connection.settimeout(40)
        while self.connection.recv(1024):
            pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 45763), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(directory / "assets/loopback.crt", directory / "loopback.key")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.serve_forever()
