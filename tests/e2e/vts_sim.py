#!/usr/bin/env python3
"""VTube Studio の公開 API の代わり (テスト用)。

python3 tests/e2e/vts_sim.py <port> <received.jsonl>

- 認証: AuthenticationTokenRequest でトークンを渡し、AuthenticationRequest で確かめる (接続ごと)
- 認証の前は APIStateRequest と認証の要求だけ。ほかは APIError (errorID 8)
- 認証の後の要求は <名前>Response で返し、受け取ったもの ({pluginName, messageType, data}) を 1 行ずつ記録する
"""
import base64
import hashlib
import json
import socket
import struct
import sys
import threading
import time

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
port, log_path = int(sys.argv[1]), sys.argv[2]
log_lock = threading.Lock()


def recv_exact(c, n):
    b = b""
    while len(b) < n:
        x = c.recv(n - len(b))
        if not x:
            raise ConnectionError
        b += x
    return b


def read_frame(c):
    h = recv_exact(c, 2)
    op, n = h[0] & 0x0F, h[1] & 0x7F
    masked = h[1] & 0x80
    if n == 126:
        n = struct.unpack(">H", recv_exact(c, 2))[0]
    elif n == 127:
        n = struct.unpack(">Q", recv_exact(c, 8))[0]
    mask = recv_exact(c, 4) if masked else b"\0\0\0\0"
    p = bytes(b ^ mask[i % 4] for i, b in enumerate(recv_exact(c, n)))
    return op, p


def send_frame(c, payload, op=1):
    n = len(payload)
    h = bytes([0x80 | op]) + (bytes([n]) if n < 126 else bytes([126]) + struct.pack(">H", n) if n < 65536 else bytes([127]) + struct.pack(">Q", n))
    c.sendall(h + payload)


def reply(c, rid, mt, data):
    send_frame(c, json.dumps({"apiName": "VTubeStudioPublicAPI", "apiVersion": "1.0", "timestamp": int(time.time() * 1000),
                              "requestID": rid, "messageType": mt, "data": data}).encode())


def serve(c):
    try:
        head = b""
        while b"\r\n\r\n" not in head:
            head += c.recv(4096)
        key = [l.split(b":", 1)[1].strip() for l in head.split(b"\r\n") if l.lower().startswith(b"sec-websocket-key:")][0]
        acc = base64.b64encode(hashlib.sha1(key + GUID.encode()).digest())
        c.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + acc + b"\r\n\r\n")
        authed = None
        while True:
            op, p = read_frame(c)
            if op == 8:
                return
            if op == 9:
                send_frame(c, p, 10)
                continue
            m = json.loads(p)
            rid, mt, d = m.get("requestID", ""), m.get("messageType", ""), m.get("data") or {}
            if mt == "APIStateRequest":
                reply(c, rid, "APIStateResponse", {"active": True, "vTubeStudioVersion": "1.28.0", "currentSessionAuthenticated": authed is not None})
            elif mt == "AuthenticationTokenRequest":
                reply(c, rid, "AuthenticationTokenResponse", {"authenticationToken": "tok-" + d.get("pluginName", "")})
            elif mt == "AuthenticationRequest":
                ok = d.get("authenticationToken") == "tok-" + d.get("pluginName", "")
                authed = d.get("pluginName") if ok else None
                reply(c, rid, "AuthenticationResponse", {"authenticated": ok, "reason": "ok" if ok else "bad token"})
            elif authed is None:
                reply(c, rid, "APIError", {"errorID": 8, "message": "not authenticated"})
            else:
                with log_lock, open(log_path, "a") as f:
                    f.write(json.dumps({"pluginName": authed, "messageType": mt, "data": d}, ensure_ascii=False) + "\n")
                reply(c, rid, mt.replace("Request", "Response"), d)
    except (ConnectionError, OSError, ValueError, IndexError):
        pass
    finally:
        c.close()


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(16)
print(f"vts-sim listening on {port}", flush=True)
while True:
    conn, _ = s.accept()
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
