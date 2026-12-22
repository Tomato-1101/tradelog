"""損益のダッシュボードの中身を、どこからでも見られる所（apps/mt5/cloud の Cloudflare Worker）へ送る。

- 一つ上のフォルダの cloud.json（url と token）がある時だけ動く。無ければ何もしない。作るのは scripts/mt5.sh cloud。
- 送るのは Windows の画面に出している物と同じ（損益・残高・取引の一覧）。口座番号・サーバー名は元から入っていない。
- 履歴は変わった時だけ、含み損益などの「いまの値」は見ている人がいる間だけ送る。
- ここで何が起きても、読み取りと手元の画面には影響させない（別のスレッドで、Hub から受け取るだけ）。
- WebSocket は標準ライブラリに無いので、送るのに要る分だけ書いてある。
"""
import base64
import hashlib
import json
import logging
import os
import socket
import ssl
import struct
import threading
import time
from urllib.parse import urlsplit

log = logging.getLogger("dashboard")
PING_SEC = 25
DEAD_SEC = 60  # この秒数、相手から何も届かなければつなぎ直す
IO_SEC = 15
MAX_WAIT = 300


def load_config(path):
    try:
        with open(path, encoding="utf-8-sig") as f:
            c = json.load(f)
        return (c["url"], c["token"]) if c["url"] else None  # 配備が済むまで url は空
    except FileNotFoundError:
        return None


class Socket:
    """WebSocket の送り側。1 つのスレッドだけから使う。"""

    def __init__(self, url, token):
        u = urlsplit(url)
        tls = u.scheme == "https"
        if not tls and u.hostname != "127.0.0.1":
            raise ValueError("暗号化しない送り先は手元だけ")
        self.sock = socket.create_connection((u.hostname, u.port or (443 if tls else 80)), IO_SEC)
        try:
            if tls:
                self.sock = ssl.create_default_context().wrap_socket(self.sock, server_hostname=u.hostname)
            key = base64.b64encode(os.urandom(16)).decode()
            self.sock.sendall((f"GET /push HTTP/1.1\r\nHost: {u.netloc}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                               f"Sec-WebSocket-Version: 13\r\nAuthorization: Bearer {token}\r\nUser-Agent: mt5-dashboard\r\n\r\n").encode())
            head = b""
            while b"\r\n\r\n" not in head:
                b = self.sock.recv(4096)
                if not b or len(head) > 65536:
                    raise ConnectionError("返事が途中で切れた")
                head += b
            head, self.buf = head.split(b"\r\n\r\n", 1)
            lines = head.decode("latin-1").split("\r\n")
            fields = {k.strip().lower(): v.strip() for k, _, v in (x.partition(":") for x in lines[1:])}
            want = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            if lines[0].split(" ")[1:2] != ["101"] or fields.get("sec-websocket-accept") != want:
                raise ConnectionError(f"つなげない: {lines[0]}")
        except BaseException:
            self.close()
            raise

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def send(self, data, op=1):
        n = len(data)
        size = struct.pack("!B", 0x80 | n) if n < 126 else struct.pack("!BH", 0x80 | 126, n) if n < 65536 else struct.pack("!BQ", 0x80 | 127, n)
        mask = os.urandom(4)
        pad = (mask * (n // 4 + 1))[:n]
        body = (int.from_bytes(data, "big") ^ int.from_bytes(pad, "big")).to_bytes(n, "big")
        self.sock.sendall(bytes([0x80 | op]) + size + mask + body)

    def receive(self):
        """届いている分だけを [(種類, 中身)] で返す。待たない。"""
        self.sock.settimeout(0)
        try:
            while True:
                b = self.sock.recv(65536)
                if not b:
                    raise ConnectionError("相手が切った")
                self.buf += b
        except (BlockingIOError, ssl.SSLWantReadError):
            pass
        finally:
            self.sock.settimeout(IO_SEC)
        out = []
        while len(self.buf) >= 2:
            op, n, at = self.buf[0] & 0x0F, self.buf[1] & 0x7F, 2
            if n >= 126:
                at = 4 if n == 126 else 10
                if len(self.buf) < at:
                    break
                n = int.from_bytes(self.buf[2:at], "big")
            if len(self.buf) < at + n:
                break
            out.append((op, self.buf[at:at + n]))
            self.buf = self.buf[at + n:]
        return out


class Cloud(threading.Thread):
    def __init__(self, hub, url, token):
        super().__init__(daemon=True, name="cloud")
        self.hub, self.url, self.token = hub, url, token

    def run(self):
        wait = 2
        while True:
            t0 = time.monotonic()
            try:
                self.session()
            except Exception as e:
                log.info("外の画面への送信が切れた: %s: %s", type(e).__name__, e)
            wait = 2 if time.monotonic() - t0 > 60 else min(wait * 2, MAX_WAIT)
            time.sleep(wait)

    def session(self):
        ws = Socket(self.url, self.token)
        try:
            log.info("外の画面への送信を始めた")
            seen, sent, watching = {}, None, False
            heard = pinged = time.monotonic()
            while True:
                items = self.hub.wait_new(seen, 1)
                now = time.monotonic()
                for op, body in ws.receive():
                    heard = now
                    if op == 1 and body.startswith(b"watch "):
                        watching = int(body[6:]) > 0
                    elif op == 8:
                        raise ConnectionError(f"相手が閉じた {int.from_bytes(body[:2], 'big')}")
                    elif op == 9:
                        ws.send(body, 10)
                if now - heard > DEAD_SEC:
                    raise ConnectionError("返事が無い")
                if now - pinged > PING_SEC:
                    ws.send(b"", 9)
                    pinged = now
                for name, ver, body in items:
                    seen[name] = ver
                    # null は「口座が替わった」の合図。次に来る「いまの値」の目印で画面が気づくので、残してある履歴は消さない
                    if name == "history" and body != b"null" and body != sent:
                        ws.send(b"history\n" + body)
                        sent = body
                    elif name == "live" and watching:
                        ws.send(b"live\n" + body)
        finally:
            ws.close()
