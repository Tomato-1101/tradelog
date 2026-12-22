"""python3 -m unittest discover apps/mt5/dashboard

実データの照合は data/mt5/<取引日>/deals.csv がある時だけ（TRADELOG_DATA で場所を差し替え）。
正解値は同じ場所の review-data.md（npm run mt5:review の数字）から読む。リポジトリは公開なので、成績の数字をここに書かない。"""
import base64
import csv
import glob
import hashlib
import http.client
import json
import os
import queue
import re
import socket
import subprocess
import threading
import time
import unittest
from collections import namedtuple
from types import SimpleNamespace
from unittest import mock

import cloud
import dashboard as D

Deal = namedtuple("Deal", "ticket time_msc type entry position_id volume price profit commission swap fee symbol")
T0 = 1797204365597  # 2026-12-14 の取引日の中


def deal(ticket, t, type, entry, pos, vol, profit=0.0, commission=0.0, swap=0.0, fee=0.0, symbol="XAUUSDm", price=100.0):
    return Deal(ticket, T0 + int(t * 1000), type, entry, pos, vol, price, profit, commission, swap, fee, symbol)


def data_dir():
    if os.environ.get("TRADELOG_DATA"):
        return os.environ["TRADELOG_DATA"]
    common = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=D.HERE, capture_output=True, text=True).stdout.strip()
    return os.path.join(os.path.dirname(common), "data")


def load(day):
    with open(os.path.join(data_dir(), "mt5", day, "deals.csv"), encoding="utf-8") as f:
        return [Deal(int(r["ticket"]), int(r["time_msc"]), int(r["type"]), int(r["entry"]), int(r["position_id"]), float(r["volume"]), float(r["price"]),
                     float(r["profit"]), float(r["commission"]), float(r["swap"]), float(r["fee"]), r["symbol"]) for r in csv.DictReader(f)]


class Aggregate(unittest.TestCase):
    def test_partial_close_costs_and_deposit(self):
        deals = [
            deal(1, 0, 2, 0, 0, 0, profit=10000, symbol=""),  # 入金は成績に入れない
            deal(2, 1, 0, 0, 7, 0.02, commission=-5),
            deal(3, 2, 1, 1, 7, 0.01, profit=100),
            deal(4, 3, 1, 1, 7, 0.01, profit=-30, swap=-1, fee=-2),
            deal(5, 4, 1, 0, 8, 0.01),  # 保有中
            deal(6, 5, 3, 0, 0, 0, profit=500, symbol=""),  # 信用は残高にも成績にも入らない
        ]
        h = D.build_history(deals, T0 + 9000, balance=10062)
        a = h["periods"]["all"]
        self.assertEqual([c[1] for c in a["curve"]], [-5, 95, 62])
        self.assertEqual((a["total"], a["n"], a["wins"], h["gap"]), (62, 1, 1, 0))
        self.assertEqual(h["trades"][0]["lot"], 0.02)
        self.assertEqual(h["trades"][0]["side"], "buy")

    def test_drawdown_is_peak_to_trough(self):
        s = D.summarize([[i, v, 0] for i, v in enumerate([-10, 60, -30, 10, -40, 100, -20])], [])
        self.assertEqual((s["dd"], s["dd_range"]), (60, [2, 5]))
        self.assertEqual(D.summarize([[0, -10, 0], [1, -5, 0]], [])["dd_range"], [0, 2])
        self.assertIsNone(D.summarize([[0, 10, 0]], [])["dd_range"])

    def test_empty(self):
        a = D.build_history([], T0)["periods"]["all"]
        self.assertEqual((a["curve"], a["win_rate"], a["pf"], a["dd"]), ([], None, None, 0))
        for k in ("payoff", "even_rate", "avg", "best", "worst", "hold_win", "day_avg", "recovery"):
            self.assertIsNone(a[k], k)

    def test_statistics(self):
        # 勝ち 30・10、負け -20・-20・-5、0 円が 1 回。保有は 10 秒ずつ延びる
        pnl = [30, -20, -20, 0, -5, 10]
        deals = []
        for i, v in enumerate(pnl):
            t = i * 1000
            deals += [deal(10 * i + 1, t, i % 2, 0, 100 + i, 0.02, price=100), deal(10 * i + 2, t + 10 * (i + 1), 1 - i % 2, 1, 100 + i, 0.01, price=101),
                      deal(10 * i + 3, t + 10 * (i + 1), 1 - i % 2, 1, 100 + i, 0.01, profit=v + 1, commission=-1, price=103)]
        h = D.build_history(deals, T0 + 9_000_000)
        a = h["periods"]["all"]
        self.assertEqual((a["n"], a["wins"], a["losses"], a["total"], a["pnl"]), (6, 2, 3, -5, -5))
        self.assertAlmostEqual(a["avg_win"], 20)
        self.assertAlmostEqual(a["avg_loss"], 15)
        self.assertAlmostEqual(a["payoff"], 20 / 15)
        self.assertAlmostEqual(a["even_rate"], 15 / 35)
        self.assertAlmostEqual(a["pf"], 40 / 45)
        self.assertAlmostEqual(a["avg"], -5 / 6)
        self.assertEqual((a["best"], a["worst"], a["win_streak"], a["loss_streak"], a["streak"]), (30, -20, 1, 2, 1))
        self.assertEqual((a["hold_win"], a["hold_loss"]), (35, (20 + 30 + 50) / 3))
        self.assertEqual((a["days"], a["days_won"], a["days_lost"], a["day_avg"], a["cost"]), (1, 0, 1, -5, -6))
        self.assertAlmostEqual(a["recovery"], -5 / a["dd"])
        self.assertEqual((h["trades"][0]["in"], h["trades"][0]["out"]), (100, 102))
        self.assertEqual(h["calendar"], {"2026-12-14": [-5, 6]})
        for k, rows in a["by"].items():  # どの分け方でも、足せば全体になる
            self.assertEqual((sum(r["n"] for r in rows), round(sum(r["pnl"] for r in rows), 2)), (6, -5), k)
        self.assertEqual([(r["k"], r["n"]) for r in a["by"]["hold"]], [("30 秒まで", 3), ("30 秒〜1 分", 3)])
        self.assertEqual([r["k"] for r in a["by"]["side"]], ["buy", "sell"])

    def test_same_millisecond_closes_follow_deal_order(self):
        # 決済の約定番号は 13（+10）→ 14（+10）→ 15（-10）。ポジション番号の順（1:+10, 2:-10, 3:+10）に並べない
        deals = [deal(k, 0, 0, 0, k, 0.01) for k in (1, 2, 3)]
        deals += [deal(13, 5, 1, 1, 1, 0.01, profit=10), deal(14, 5, 1, 1, 3, 0.01, profit=10), deal(15, 5, 1, 1, 2, 0.01, profit=-10)]
        a = D.build_history(deals, T0 + 10_000)["periods"]["all"]
        self.assertEqual((a["win_streak"], a["loss_streak"], a["streak"]), (2, 1, -1))

    def test_week_excludes_last_week(self):
        week = 7 * 86400
        deals = [deal(1, -week, 0, 0, 1, 0.01), deal(2, -week + 5, 1, 1, 1, 0.01, profit=9), deal(3, 0, 0, 0, 2, 0.01), deal(4, 5, 1, 1, 2, 0.01, profit=4)]
        p = D.build_history(deals, T0 + 10_000)["periods"]
        self.assertEqual([p[k]["total"] for k in ("today", "week", "all")], [4, 4, 13])

    def test_day_and_week_start_at_7_jst(self):
        day = D.trading_day(T0)
        s = D.day_start_ms(day)
        self.assertEqual(day.isoformat(), "2026-12-14")
        self.assertEqual(D.trading_day(s).isoformat(), "2026-12-14")
        self.assertEqual(D.trading_day(s - 1).isoformat(), "2026-12-13")

    def test_golden(self):
        files = sorted(glob.glob(os.path.join(data_dir(), "mt5", "2026-*", "review-data.md")))
        if not files:
            self.skipTest("実データが無い")
        for f in files:
            day = os.path.basename(os.path.dirname(f))
            with open(f, encoding="utf-8") as fh:
                text = fh.read()
            n, wins = map(int, re.search(r"決済済み (\d+) 回.*?勝ち (\d+)", text).groups())
            pnl, pf = re.search(r"^- 損益 ([+\-−][\d,]+)円.*PF ([\d.]+)", text, re.M).groups()
            a = D.build_history(load(day), T0)["periods"]["all"]
            self.assertEqual((a["n"], a["wins"], a["total"]), (n, wins, int(pnl.replace(",", "").replace("−", "-"))), day)
            self.assertAlmostEqual(a["pf"], float(pf), delta=0.006, msg=day)
        print("実データの照合:", len(files), "日")


class Safety(unittest.TestCase):
    def test_reads_only(self):
        with open(os.path.join(D.HERE, "dashboard.py"), encoding="utf-8") as f:
            used = set(re.findall(r"\bmt5\.(\w+)\(", f.read()))
        self.assertLessEqual(used, {"initialize", "shutdown", "last_error", "account_info", "terminal_info",
                                    "history_deals_total", "history_deals_get", "positions_total"})


class FakeMt5:
    """session() の相手役。steps の順に (口座, 履歴, 残高, ほか) を 1 周ずつ返し、尽きたら MT5 が閉じた形にする。
    ほか: total=件数の答え, connected=サーバーとの接続, then=1 周の最後に読んだ時の (口座, 残高)。
    ここに無い関数（注文など）を呼べば AttributeError で落ちる。"""

    def __init__(self, steps):
        self.steps, self.i, self.late = steps, 0, False

    def step(self):
        login, deals, balance, *more = self.steps[self.i]
        return login, deals, balance, more[0] if more else {}

    def initialize(self, path, timeout):
        return True

    def last_error(self):
        return (0, "")

    def account_info(self):
        if self.i >= len(self.steps):
            return None
        login, _, balance, more = self.step()
        if self.late and "then" in more:
            login, balance = more["then"]
        return SimpleNamespace(server="s", login=login, balance=balance, equity=balance, currency="JPY", profit=1.0)

    def terminal_info(self):
        return SimpleNamespace(connected=self.step()[3].get("connected", True)) if self.i < len(self.steps) else None

    def history_deals_total(self, a, b):
        _, deals, _, more = self.step()
        return more.get("total", len(deals or ()))

    def history_deals_get(self, a, b):
        self.late = True
        return self.step()[1]

    def positions_total(self):
        self.i += 1  # 1 周の最後に呼ばれる
        self.late = False
        return 0


class ReaderTest(unittest.TestCase):
    D5 = (deal(1, 0, 0, 0, 7, 0.01), deal(2, 1, 1, 1, 7, 0.01, profit=5))
    D9 = D5 + (deal(3, 2, 0, 0, 8, 0.01), deal(4, 3, 1, 1, 8, 0.01, profit=4))

    def sessions(self, *runs, tick=6):
        """画面へ送った物の並び。履歴は回数（消した時は None）、いまの値は状態。残高は self.balances に残す。"""
        got, clock, self.balances, self.accts = [], [1000.0], [], []

        def put(**items):
            for k, v in items.items():
                got.append(v["state"] if k == "live" else v and v["periods"]["all"]["n"])
                if k == "live":
                    self.balances.append(v.get("balance"))
                if v:
                    self.accts.append(v.get("acct"))
        fake = SimpleNamespace(sleep=lambda s: clock.__setitem__(0, clock[0] + tick), monotonic=lambda: clock[0], time=time.time)
        with mock.patch.object(D, "time", fake):
            rd = D.Reader(SimpleNamespace(put=put), None)
            for steps in runs:
                rd.mt5 = FakeMt5(steps)
                rd.session()
        return got

    def test_account_switch_drops_old_numbers(self):
        got = self.sessions([(1, self.D5, 5), (2, None, 0), (2, self.D9, 9)])
        self.assertEqual(got, [None, "sync", 1, "ok", None, "sync", "bad", 2, "ok"])
        self.assertEqual(self.balances, [None, 5, None, 0, 9])  # 替わった瞬間に前の口座の残高も消える
        self.assertEqual(len(set(self.accts)), 2)
        self.assertNotIn(None, self.accts)

    def test_switch_while_closed(self):
        self.assertEqual(self.sessions([(1, self.D5, 5)], [(2, None, 0)]), [None, "sync", 1, "ok", None, "sync", "bad"])

    def test_switch_while_reading_sends_neither(self):
        # 履歴を読んでいる間に口座が替わった。どちらの口座の数字も送らず、次の周で切り替える
        got = self.sessions([(1, self.D5, 5, {"then": (2, 9)}), (2, self.D9, 9)])
        self.assertEqual(got, [None, "sync", None, "sync", 2, "ok"])

    def test_failed_read_is_not_ok(self):
        self.assertEqual(self.sessions([(1, None, 0), (1, self.D5, 5)]), [None, "sync", "bad", 1, "ok"])

    def test_half_synced_history_keeps_graph_and_is_not_ok(self):
        self.assertEqual(self.sessions([(1, self.D5, 5)], [(1, (), 5), (1, self.D5, 5)]), [None, "sync", 1, "ok", "sync", 1, "ok"])

    def test_fewer_deals_than_total_is_retried(self):
        steps = [(1, self.D5, 5), (1, self.D5, 9, {"total": 4}), (1, self.D9, 9)]
        self.assertEqual(self.sessions(steps), [None, "sync", 1, "ok", "sync", 2, "ok"])

    def test_balance_ahead_of_history_is_not_ok(self):
        # 再接続の直後、残高だけ先に新しくなって約定の件数はまだ古い。60 秒待たずに気づく
        got = self.sessions([(1, self.D5, 5), (1, self.D5, 9), (1, self.D9, 9)], tick=1)
        self.assertEqual(got, [None, "sync", 1, "ok", "sync", 2, "ok"])

    def test_disconnected_never_replaces_graph(self):
        off = {"connected": False}
        steps = [(1, self.D5, 5)] + [(1, (), 5, off)] * 30 + [(1, (), 5), (1, self.D9, 9)]
        self.assertEqual(self.sessions(steps), [None, "sync", 1, "ok"] + ["offline"] * 30 + ["sync", 2, "ok"])

    def test_lasting_gap_is_shown_but_never_with_fewer_deals(self):
        # 残高との差が消えない時は 120 秒待ってから出す。その後の決済は、差が同じなら待たずに出す
        got = self.sessions([(1, self.D5, 6)] * 22 + [(1, self.D9, 10)])
        self.assertEqual(got, [None, "sync"] + ["sync"] * 20 + [1, "ok", "ok", 2, "ok"])
        got = self.sessions([(1, self.D9, 9)] + [(1, self.D5, 9)] * 40)
        self.assertEqual(got, [None, "sync", 2, "ok"] + ["sync"] * 40)

    def test_balance_is_read_after_history(self):
        self.sessions([(1, self.D5, 5, {"then": (1, 5)}), (1, self.D9, 5, {"then": (1, 9)})])
        self.assertEqual(self.balances, [None, 5, 9])

    def test_waits_for_window_before_connecting(self):
        seen = iter([False, True, True, False, True, True, True, True, True])
        with mock.patch.object(D.time, "sleep"):
            D.Reader(D.Hub(), None, ready=lambda: next(seen)).wait_terminal()
        self.assertEqual(list(seen), [])  # 5 回続くまで進まず、続いたらすぐ進む


class Http(unittest.TestCase):
    def setUp(self):
        self.hub = D.Hub()
        self.srv = D.Server(("127.0.0.1", 0), D.make_handler(self.hub))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()

    def get(self, path, host="127.0.0.1"):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_port, timeout=5)
        c.request("GET", path, headers={"Host": host})
        return c, c.getresponse()

    def test_host_check(self):
        for host, code in (("127.0.0.1:8770", 200), ("localhost", 200), ("evil.example", 403), ("127.0.0.1.evil.example", 403)):
            c, r = self.get("/healthz", host)
            self.assertEqual(r.status, code, host)
            c.close()

    def test_events_push(self):
        self.hub.put(live={"state": "ok"})
        c, r = self.get("/events")
        self.assertEqual([r.readline(), r.readline(), r.readline()], [b"event: live\n", b'data: {"state":"ok"}\n', b"\n"])
        self.hub.put(history={"n": 1})
        self.assertEqual([r.readline(), r.readline()], [b"event: history\n", b'data: {"n":1}\n'])
        c.close()


class FakeRelay:
    """apps/mt5/cloud/worker.js の代わり。受け取った文を self.got に貯め、say() で文を送る。"""

    def __init__(self):
        self.srv = socket.create_server(("127.0.0.1", 0))
        self.url = f"http://127.0.0.1:{self.srv.getsockname()[1]}"
        self.got, self.conn, self.head, self.accepted = queue.Queue(), None, None, threading.Semaphore(0)
        threading.Thread(target=self.loop, daemon=True).start()

    def loop(self):
        while True:
            try:
                c, _ = self.srv.accept()
            except OSError:
                return
            f = c.makefile("rb")
            self.head = b"".join(iter(f.readline, b"\r\n")).decode()
            key = re.search(r"Sec-WebSocket-Key: (\S+)", self.head).group(1)
            ok = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            c.sendall(f"HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: {ok}\r\n\r\n".encode())
            self.conn = c
            self.accepted.release()
            while True:
                h = f.read(2)
                if len(h) < 2:
                    break
                n = h[1] & 0x7F
                n = int.from_bytes(f.read(2 if n == 126 else 8), "big") if n > 125 else n
                mask = f.read(4)
                self.got.put((h[0] & 15, bytes(b ^ mask[i % 4] for i, b in enumerate(f.read(n)))))

    def say(self, text, op=1):
        self.conn.sendall(bytes([0x80 | op, len(text)]) + text)


class CloudTest(unittest.TestCase):
    def setUp(self):
        self.relay, self.hub = FakeRelay(), D.Hub()
        self.addCleanup(self.relay.srv.close)

    def start(self):
        patch = mock.patch.object(cloud.time, "sleep", lambda s: threading.Event().wait(0.05))
        patch.start()
        self.addCleanup(patch.stop)
        cloud.Cloud(self.hub, self.relay.url, "tok").start()
        self.assertTrue(self.relay.accepted.acquire(timeout=5))

    def next(self):
        return self.relay.got.get(timeout=5)

    def test_sends_history_always_and_live_only_while_watched(self):
        big = {"n": "あ" * 40000}  # 65,535 バイトを超える長さ
        self.hub.put(history=None, live={"at": 1})
        self.start()
        self.assertIn("Authorization: Bearer tok", self.relay.head)
        self.hub.put(history=big, live={"at": 2})
        op, body = self.next()
        self.assertEqual((op, json.loads(body.split(b"\n", 1)[1])), (1, big))  # null と、見る人のいない間の「いまの値」は送らない
        self.hub.put(history=big)  # 同じ中身は送らない
        self.relay.say(b"watch 1")
        deadline = time.monotonic() + 5
        while self.relay.got.empty() and time.monotonic() < deadline:
            self.hub.put(live={"at": 3})
            time.sleep(0.05)
        self.assertEqual(self.next(), (1, b'live\n{"at":3}'))

    def test_reconnects_and_resends_history(self):
        self.hub.put(history={"n": 1})
        self.start()
        self.assertEqual(self.next(), (1, b'history\n{"n":1}'))
        self.relay.say(b"\x0f\xa0", 8)
        self.assertTrue(self.relay.accepted.acquire(timeout=5))
        self.assertEqual(self.next(), (1, b'history\n{"n":1}'))

    def test_answers_ping_and_split_frames(self):
        self.start()
        self.relay.conn.sendall(b"\x89")
        time.sleep(0.1)
        self.relay.conn.sendall(b"\x02hi")
        self.assertEqual(self.next(), (10, b"hi"))

    def test_plain_http_only_to_this_machine(self):
        with self.assertRaises(ValueError):
            cloud.Socket("http://example.com", "tok")

    def test_no_config_means_off(self):
        self.assertIsNone(cloud.load_config("/nonexistent/cloud.json"))


if __name__ == "__main__":
    unittest.main()
