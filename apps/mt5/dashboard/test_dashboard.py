"""python3 -m unittest discover apps/mt5/dashboard

実データの照合は data/mt5/<取引日>/deals.csv がある時だけ（TRADELOG_DATA で場所を差し替え）。
正解値は同じ場所の review-data.md（npm run mt5:review の数字）から読む。リポジトリは公開なので、成績の数字をここに書かない。"""
import csv
import glob
import http.client
import os
import re
import subprocess
import threading
import time
import unittest
from collections import namedtuple
from types import SimpleNamespace
from unittest import mock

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
    """session() の相手役。steps の順に (口座, 履歴, 残高) を 1 周ずつ返し、尽きたら MT5 が閉じた形にする。
    ここに無い関数（注文など）を呼べば AttributeError で落ちる。"""

    def __init__(self, steps):
        self.steps, self.i = steps, 0

    def initialize(self, path, timeout):
        return True

    def last_error(self):
        return (0, "")

    def account_info(self):
        if self.i >= len(self.steps):
            return None
        login, _, balance = self.steps[self.i]
        return SimpleNamespace(server="s", login=login, balance=balance, equity=balance, currency="JPY", profit=1.0)

    def terminal_info(self):
        return SimpleNamespace(connected=True)

    def history_deals_total(self, a, b):
        return len(self.steps[self.i][1] or ())

    def history_deals_get(self, a, b):
        return self.steps[self.i][1]

    def positions_total(self):
        self.i += 1  # 1 周の最後に呼ばれる
        return 0


class ReaderTest(unittest.TestCase):
    D5 = (deal(1, 0, 0, 0, 7, 0.01), deal(2, 1, 1, 1, 7, 0.01, profit=5))

    def sessions(self, *runs):
        got, clock = [], [1000.0]
        hub = SimpleNamespace(put=lambda k, v: got.append(v["state"] if k == "live" else v and v["periods"]["all"]["n"]))
        fake = SimpleNamespace(sleep=lambda s: clock.__setitem__(0, clock[0] + 6), monotonic=lambda: clock[0], time=time.time)
        with mock.patch.object(D, "time", fake):
            rd = D.Reader(hub, None)
            for steps in runs:
                rd.mt5 = FakeMt5(steps)
                rd.session()
        return got

    def test_account_switch_drops_old_history(self):
        self.assertEqual(self.sessions([(1, self.D5, 5), (2, None, 0), (2, self.D5, 5)]), [1, "ok", None, "bad", 1, "ok"])

    def test_switch_while_closed(self):
        self.assertEqual(self.sessions([(1, self.D5, 5)], [(2, None, 0)]), [1, "ok", None, "bad"])

    def test_failed_read_is_not_ok(self):
        self.assertEqual(self.sessions([(1, None, 0), (1, self.D5, 5)]), ["bad", 1, "ok"])

    def test_half_synced_history_does_not_replace_graph(self):
        self.assertEqual(self.sessions([(1, self.D5, 5)], [(1, (), 5), (1, self.D5, 5)]), [1, "ok", "ok", 1, "ok"])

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
        self.hub.put("live", {"state": "ok"})
        c, r = self.get("/events")
        self.assertEqual([r.readline(), r.readline(), r.readline()], [b"event: live\n", b'data: {"state":"ok"}\n', b"\n"])
        self.hub.put("history", {"n": 1})
        self.assertEqual([r.readline(), r.readline()], [b"event: history\n", b'data: {"n":1}\n'])
        c.close()


if __name__ == "__main__":
    unittest.main()
