#!/usr/bin/env python3
"""VTube Studio を操作するツールの代わり (テスト用)。

python3 tests/e2e/vts_tool.py <port> '<requests JSON>'   → 応答を 1 行ずつ "<messageType> <errorID or ->" で出す
requests: [{"messageType": "...", "data": {...}}, ...]。"auth": "<pluginName>" の要素は、トークンの取得と認証の 2 つになる
"""
import base64, json, os, socket, struct, sys

port, reqs = int(sys.argv[1]), json.loads(sys.argv[2])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall((f"GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
buf = b""
while b"\r\n\r\n" not in buf:
    buf += s.recv(4096)
assert b" 101 " in buf.split(b"\r\n")[0], buf[:80]
rest = buf.split(b"\r\n\r\n", 1)[1]

def recv_exact(n):
    global rest
    while len(rest) < n:
        x = s.recv(65536)
        if not x:
            raise ConnectionError
        rest += x
    b, rest = rest[:n], rest[n:]
    return b

def send(obj):
    p = json.dumps(obj, ensure_ascii=False).encode()
    m = os.urandom(4)
    n = len(p)
    h = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n))
    s.sendall(h + m + bytes(b ^ m[i % 4] for i, b in enumerate(p)))

def recv():
    h = recv_exact(2)
    n = h[1] & 0x7F
    if n == 126:
        n = struct.unpack(">H", recv_exact(2))[0]
    elif n == 127:
        n = struct.unpack(">Q", recv_exact(8))[0]
    return json.loads(recv_exact(n))

def call(mt, data, i):
    send({"apiName": "VTubeStudioPublicAPI", "apiVersion": "1.0", "requestID": f"r{i}", "messageType": mt, "data": data})
    r = recv()
    return r

i = 0
for q in reqs:
    if "auth" in q:
        i += 1
        r = call("AuthenticationTokenRequest", {"pluginName": q["auth"], "pluginDeveloper": "test"}, i)
        if r["messageType"] != "AuthenticationTokenResponse":
            print(r["messageType"], r["data"].get("errorID", "-"), flush=True)
            continue
        i += 1
        r = call("AuthenticationRequest", {"pluginName": q["auth"], "pluginDeveloper": "test", "authenticationToken": r["data"]["authenticationToken"]}, i)
        print(r["messageType"], r["data"].get("authenticated"), flush=True)
        continue
    for _ in range(q.get("repeat", 1)):
        i += 1
        r = call(q["messageType"], q.get("data", {}), i)
        if q.get("repeat", 1) == 1:
            print(r["messageType"], r["data"].get("errorID", "-"), flush=True)
    if q.get("repeat", 1) > 1:
        print(r["messageType"], r["data"].get("errorID", "-"), "x", q["repeat"], flush=True)
