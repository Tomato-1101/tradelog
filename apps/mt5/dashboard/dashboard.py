"""MT5 の取引履歴を読み続けて、ブラウザに出す（累計損益のグラフ・数字・取引の一覧）。

- 読み取りだけ。注文・変更・決済の関数は呼ばない（test_dashboard.py で確かめる）。
- 1 秒ごとに口座の数字と約定の件数を見て、件数が変わったら履歴を全部取り直す。画面へは Server-Sent Events で送る。
- 127.0.0.1 だけで待ち受ける（ほかの端末からは開けない。Mac からは SSH の転送を通す）。
- 時刻: Exness のサーバーは GMT+0 で固定（公式の説明と account.json の実測が一致）なので、約定の時刻をそのまま UTC として扱う。
- MT5 が起動していない時は待つだけ。MetaTrader5.initialize() は MT5 を勝手に起動するので、動いているのを確かめてから呼び、
  確かめた直後に閉じられた時のために、このプロセスから別のプログラムを起動できないようにしておく（forbid_children）。
- どこからでも見る画面（apps/mt5/cloud）へは、cloud.json がある時だけ cloud.py が同じ中身を送る。
- 利用者の画面の中で動かす（タスクスケジューラの Interactive）。SSH の中からは動いている MT5 に届かない。
"""
import datetime as dt
import faulthandler
import json
import logging
import logging.handlers
import os
import secrets
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST, PORT = "127.0.0.1", 8770
TERMINAL = r"C:\Program Files\MetaTrader 5 EXNESS\terminal64.exe"
HERE = os.path.dirname(os.path.abspath(__file__))
JST = dt.timezone(dt.timedelta(hours=9))
DAY_START_HOUR_JST = 7  # 取引日の始まり（復習・TodayStats と同じ）
POLL_SEC = 1.0
HANG_SEC = 600  # MT5 の返事がこの秒数無ければ自分を終わらせ、タスクに起こし直してもらう（MT5 には触らない）
REFRESH_SEC = 60  # 件数が変わらなくても履歴を取り直す間隔
SETTLE_SEC = 120  # 履歴と残高が合わない時に、同期の途中とみて待つ長さ。過ぎたら差を添えて出す
CLOUD_CONFIG = os.path.join(os.path.dirname(HERE), "cloud.json")
log = logging.getLogger("dashboard")


# ---------- 集計（MT5 に触らない。Mac でもテストできる） ----------

def net(d):
    """1 約定の損益。ブローカーの数字を足すだけで、自分では計算しない。"""
    return d.profit + d.commission + d.swap + d.fee


def is_trade(d):
    return d.type in (0, 1)  # 0 買い・1 売り。入出金（2）などは成績に入れない


def trading_day(ms):
    return (dt.datetime.fromtimestamp(ms / 1000, JST) - dt.timedelta(hours=DAY_START_HOUR_JST)).date()


def day_start_ms(day):
    return int(dt.datetime.combine(day, dt.time(DAY_START_HOUR_JST), JST).timestamp() * 1000)


def build_trades(deals):
    """閉じ終わったポジションを 1 回と数える（分けて決済した物も 1 回）。時刻は最後の決済、値段はロットで重み付けした平均。"""
    pos = {}
    for d in deals:
        if not is_trade(d) or not d.position_id:
            continue
        p = pos.setdefault(d.position_id, {"symbol": d.symbol, "side": None, "in": 0.0, "out": 0.0, "in_v": 0.0, "out_v": 0.0, "pnl": 0.0, "open": None, "t": (0, 0)})
        if d.entry == 0:
            if p["side"] is None:
                p["side"], p["open"] = "buy" if d.type == 0 else "sell", d.time_msc
            p["in"] += d.volume
            p["in_v"] += d.volume * d.price
        else:
            p["out"] += d.volume
            p["out_v"] += d.volume * d.price
            p["t"] = max(p["t"], (d.time_msc, d.ticket))
        p["pnl"] += net(d)
    done = sorted(((k, p) for k, p in pos.items() if p["in"] > 0 and p["out"] >= p["in"] - 1e-9), key=lambda x: x[1]["t"])
    return [  # 決済した順。同じミリ秒の決済は約定番号の順（グラフと同じ並び）
        {"id": k, "t": p["t"][0], "open": p["open"], "symbol": p["symbol"], "side": p["side"], "lot": round(p["in"], 4), "pnl": round(p["pnl"], 2),
         "in": round(p["in_v"] / p["in"], 5), "out": round(p["out_v"] / p["out"], 5)}
        for k, p in done
    ]


def mean(xs):
    return sum(xs) / len(xs) if xs else None


def results(trades):
    """取引の束の成績。0 円の取引は回数に入れるが、勝ちにも負けにも数えない。"""
    wins = [x["pnl"] for x in trades if x["pnl"] > 0]
    losses = [-x["pnl"] for x in trades if x["pnl"] < 0]
    return {
        "n": len(trades),
        "wins": len(wins),
        "losses": len(losses),
        "pnl": round(sum(x["pnl"] for x in trades), 2),
        "win_rate": len(wins) / len(trades) if trades else None,
        "avg": mean([x["pnl"] for x in trades]),
        "avg_win": mean(wins),
        "avg_loss": mean(losses),
        "payoff": mean(wins) / mean(losses) if wins and losses else None,
        "pf": sum(wins) / sum(losses) if losses else None,
    }


def streaks(trades):
    """最大の連勝・連敗（回数）と、いま続いている連勝（＋）・連敗（−）。0 円で途切れる。"""
    best = {1: 0, -1: 0}
    sign = run = 0
    for x in trades:
        s = (x["pnl"] > 0) - (x["pnl"] < 0)
        run = run + 1 if s == sign else 1
        sign = s
        if s:
            best[s] = max(best[s], run)
    return {"win_streak": best[1], "loss_streak": best[-1], "streak": sign * run}


HOLDS = [(30, "30 秒まで"), (60, "30 秒〜1 分"), (180, "1〜3 分"), (600, "3〜10 分"), (float("inf"), "10 分より長い")]


def hold_sec(x):
    return (x["t"] - x["open"]) / 1000


def breakdown(trades):
    """銘柄・売買・曜日・保有時間・入った時間帯ごとの成績。"""
    def group(key, order=None):
        g = {}
        for x in trades:
            g.setdefault(key(x), []).append(x)
        rows = [{"k": k, **results(v)} for k, v in g.items()]
        rows.sort(key=(lambda r: order(r["k"])) if order else (lambda r: -r["n"]))
        return rows

    hour = lambda x: dt.datetime.fromtimestamp(x["open"] / 1000, JST).hour
    held = lambda x: next(i for i, (sec, _) in enumerate(HOLDS) if hold_sec(x) <= sec)
    same = lambda k: k
    return {
        "symbol": group(lambda x: x["symbol"]),
        "side": group(lambda x: x["side"], same),
        "weekday": [{**r, "k": "月火水木金土日"[r["k"]]} for r in group(lambda x: trading_day(x["t"]).weekday(), same)],
        "hold": [{**r, "k": HOLDS[r["k"]][1]} for r in group(held, same)],
        "hour": [{**r, "k": f"{r['k']} 時台"} for r in group(hour, lambda h: (h - DAY_START_HOUR_JST) % 24)],
    }


def summarize(points, trades):
    """points = [[時刻, 損益, そのうち手数料など], ...]。累計の線と、期間の成績を出す。

    累計・最大の落ち込み・日ごとの損益は約定（実現した損益）から、勝率などの「1 回ごと」の数字は閉じ終わった取引から出す。"""
    curve, total = [], 0.0
    peak, peak_i, dd, dd_from, dd_to = 0.0, 0, 0.0, None, None
    days = {}
    for i, (t, v, _) in enumerate(points, start=1):  # 0 番は「始まりの 0 円」
        total += v
        curve.append([t, round(total, 2), round(v, 2)])
        days[trading_day(t)] = days.get(trading_day(t), 0.0) + v
        if total > peak:
            peak, peak_i = total, i
        elif peak - total > dd + 1e-9:
            dd, dd_from, dd_to = peak - total, peak_i, i
    pnls = [x["pnl"] for x in trades]
    r = results(trades)
    return {
        "curve": curve,
        "total": round(total, 2),
        **r,
        **streaks(trades),
        # いまのペイオフレシオで損益がちょうど 0 になる勝率（0 円の取引は除いて考える）
        "even_rate": 1 / (1 + r["payoff"]) if r["payoff"] else None,
        "best": max(pnls, default=None),
        "worst": min(pnls, default=None),
        "hold_win": mean([hold_sec(x) for x in trades if x["pnl"] > 0]),
        "hold_loss": mean([hold_sec(x) for x in trades if x["pnl"] < 0]),
        "days": len(days),
        "days_won": sum(round(v, 2) > 0 for v in days.values()),
        "days_lost": sum(round(v, 2) < 0 for v in days.values()),
        "day_avg": mean(list(days.values())),
        "cost": round(sum(c for _, _, c in points), 2),
        "dd": round(dd, 2),
        "dd_range": [dd_from, dd_to] if dd_to is not None else None,
        "recovery": total / dd if dd > 0 else None,
        "by": breakdown(trades),
    }


def build_history(deals, now_ms, balance=None, currency="JPY"):
    deals = sorted(deals, key=lambda d: (d.time_msc, d.ticket))
    points = [[d.time_msc, net(d), net(d) - d.profit] for d in deals if is_trade(d) and (d.entry != 0 or net(d) != 0)]
    trades = build_trades(deals)
    today = trading_day(now_ms)
    starts = {"today": day_start_ms(today), "week": day_start_ms(today - dt.timedelta(days=today.weekday())), "all": 0}
    calendar = {}
    for t, v, _ in points:
        calendar.setdefault(trading_day(t).isoformat(), [0.0, 0])[0] += v
    for x in trades:
        calendar[trading_day(x["t"]).isoformat()][1] += 1
    return {
        "day": today.isoformat(),
        "currency": currency,
        "periods": {
            k: {"start": s, **summarize([p for p in points if p[0] >= s], [x for x in trades if x["t"] >= s])}
            for k, s in starts.items()
        },
        "calendar": {k: [round(v, 2), n] for k, (v, n) in calendar.items()},  # 取引日 → [損益, 回数]
        "trades": trades,
        # 残高 − 全部の約定（入出金を含む。残高に入らない信用・ボーナスは除く）の合計。0 でなければ履歴がまだ揃っていない
        "gap": None if balance is None else round(balance - sum(net(d) for d in deals if d.type not in (3, 6)), 2),
    }


# ---------- 画面へ渡す入れ物 ----------

class Hub:
    def __init__(self):
        self.cond = threading.Condition()
        self.data = {"history": (0, None), "live": (0, None)}

    def put(self, **items):
        """一緒に渡した物は、画面にも必ず一緒に届く。"""
        bodies = {k: json.dumps(v, ensure_ascii=False, separators=(",", ":")).encode() for k, v in items.items()}
        with self.cond:
            for k, b in bodies.items():
                self.data[k] = (self.data[k][0] + 1, b)
            self.cond.notify_all()

    def wait_new(self, seen, timeout):
        """seen より新しい物を [(名前, 番号, 中身)] で返す。timeout まで何も無ければ空。"""
        def fresh():
            return [(k, v, b) for k, (v, b) in self.data.items() if b is not None and v != seen.get(k)]
        with self.cond:
            self.cond.wait_for(fresh, timeout)
            return fresh()


# ---------- MT5 を読む ----------

def terminal_ready(path=TERMINAL):
    """この MT5 の窓が画面に出ていて、固まっていないか。

    プロセスの有無ではなく窓で見る。閉じる途中（窓が消えてプロセスだけ残っている間）や固まっている間に
    initialize() を呼ぶと、MT5 を起動し直そうとしてしまうため。"""
    import ctypes
    from ctypes import wintypes
    u32 = ctypes.WinDLL("user32")
    k32 = ctypes.WinDLL("kernel32")
    k32.OpenProcess.restype = wintypes.HANDLE
    k32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    k32.CloseHandle.argtypes = [wintypes.HANDLE]
    k32.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD)]
    found = []

    @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    def each(hwnd, _):
        cls = ctypes.create_unicode_buffer(128)
        u32.GetClassNameW(wintypes.HWND(hwnd), cls, 128)
        if not cls.value.startswith("MetaQuotes::MetaTrader") or not u32.IsWindowVisible(wintypes.HWND(hwnd)):
            return True
        pid = wintypes.DWORD()
        u32.GetWindowThreadProcessId(wintypes.HWND(hwnd), ctypes.byref(pid))
        h = k32.OpenProcess(0x1000, False, pid.value)  # PROCESS_QUERY_LIMITED_INFORMATION
        if h:
            buf, size = ctypes.create_unicode_buffer(1024), wintypes.DWORD(1024)
            if k32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)) and buf.value.lower() == path.lower():
                found.append(not u32.IsHungAppWindow(wintypes.HWND(hwnd)))
            k32.CloseHandle(h)
        return True

    u32.EnumWindows(each, 0)
    return bool(found) and all(found)


def forbid_children():
    """このプロセスから別のプログラムを起動できなくする（Windows のジョブで、同時に動ける数を自分 1 つに限る）。

    窓を確かめてから initialize() までの一瞬に本人が MT5 を閉じても、起動し直させないため。"""
    import ctypes
    from ctypes import wintypes

    class Limits(ctypes.Structure):  # JOBOBJECT_BASIC_LIMIT_INFORMATION
        _fields_ = [("a", ctypes.c_int64), ("b", ctypes.c_int64), ("LimitFlags", wintypes.DWORD), ("c", ctypes.c_size_t), ("d", ctypes.c_size_t),
                    ("ActiveProcessLimit", wintypes.DWORD), ("e", ctypes.c_size_t), ("f", wintypes.DWORD), ("g", wintypes.DWORD)]

    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.CreateJobObjectW.restype = k32.GetCurrentProcess.restype = wintypes.HANDLE
    k32.CreateJobObjectW.argtypes = [wintypes.LPVOID, wintypes.LPCWSTR]
    k32.SetInformationJobObject.argtypes = [wintypes.HANDLE, ctypes.c_int, wintypes.LPVOID, wintypes.DWORD]
    k32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
    job = k32.CreateJobObjectW(None, None)
    lim = Limits(LimitFlags=0x8, ActiveProcessLimit=1)  # JOB_OBJECT_LIMIT_ACTIVE_PROCESS
    if not (job and k32.SetInformationJobObject(job, 2, ctypes.byref(lim), ctypes.sizeof(lim)) and k32.AssignProcessToJobObject(job, k32.GetCurrentProcess())):
        raise ctypes.WinError(ctypes.get_last_error())


class Reader(threading.Thread):
    def __init__(self, hub, mt5, ready=terminal_ready, beat=lambda: None):
        super().__init__(daemon=True, name="mt5")
        self.hub, self.mt5, self.ready, self.beat = hub, mt5, ready, beat
        self.who = None  # いまの口座（サーバー, 番号）。画面には出さず、代わりに口座ごとの使い捨ての目印 acct を付ける
        self.acct = None
        self.count = 0  # 画面に出している履歴の約定の数
        self.shown = False
        self.accepted = 0.0  # 待っても無くならないと分かった、残高との差

    def live(self, state, **more):
        self.hub.put(live={"state": state, "at": int(time.time() * 1000), **more})

    def run(self):
        while True:
            try:
                self.wait_terminal()
                self.session()
                self.mt5.shutdown()
            except Exception:
                log.exception("読み取りで失敗。つなぎ直す")
            self.live("off")
            time.sleep(5)

    def wait_terminal(self):
        """MT5 の窓が 5 回続けて（約 5 秒）使える状態なのを見てから進む。最後に見た直後に initialize() を呼ぶ。"""
        seen = 0
        while True:
            self.beat()
            seen = seen + 1 if self.ready() else 0
            if seen >= 5:
                return
            self.live("off")
            time.sleep(1 if seen else 3)

    def session(self):
        mt5 = self.mt5
        if not mt5.initialize(TERMINAL, timeout=10_000):
            raise RuntimeError(f"initialize: {mt5.last_error()}")
        log.info("MT5 につながった")
        # key: 出している履歴を読んだ時の（約定の件数, 取引日, 残高）。どれか変われば取り直す
        # since: 履歴が揃わなくなった時刻。揃っていれば None
        key, tried, since, failed, before = None, float("-inf"), None, False, time.monotonic()
        first = dt.datetime(2000, 1, 1, tzinfo=dt.timezone.utc)
        while True:
            self.beat()
            t0 = time.monotonic()
            acc, term = mt5.account_info(), mt5.terminal_info()
            if acc is None or term is None:
                log.info("口座を読めない: %s", mt5.last_error())
                return
            who = (acc.server, acc.login)
            if who != self.who:  # 口座が替わった。前の口座の履歴も残高も、新しい口座の数字と並べない
                self.who, self.acct, self.count, self.shown, self.accepted = who, secrets.token_hex(4), 0, False, 0.0
                key, since = None, None
                self.hub.put(history=None, live={"state": "sync", "at": int(time.time() * 1000), "acct": self.acct})
            if not term.connected or t0 - before > 30:  # 切れている間は履歴を触らない。つながった時・スリープから戻った時は取り直す
                key, since = None, None
            before = t0
            if term.connected:
                now_ms = int(time.time() * 1000)
                last = dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=2)
                total, day = mt5.history_deals_total(first, last), trading_day(now_ms)
                wait = REFRESH_SEC if since is None else 1 if t0 - since < 10 else 5
                if (since is None and (total, day, acc.balance) != key) or t0 - tried >= wait:
                    tried = t0
                    deals = mt5.history_deals_get(first, last)
                    acc2 = mt5.account_info()
                    failed = deals is None or total is None or acc2 is None
                    ok = not failed and (acc2.server, acc2.login) == who and len(deals) >= total
                    if ok:
                        h = {"acct": self.acct, **build_history(deals, now_ms, acc2.balance, acc2.currency)}
                        # 残高と合わない履歴は同期の途中とみて、出ているグラフを残したまま待つ。待っても合わなければ差を添えて出す。
                        # ただし、出している物より約定が少ない履歴では置き換えない
                        ok = abs(h["gap"]) < 0.01 or (len(deals) >= self.count and (
                            abs(h["gap"] - self.accepted) < 0.01 or (since is not None and t0 - since >= SETTLE_SEC)))
                    if ok:
                        self.hub.put(history=h)
                        self.count, self.shown, self.accepted = len(deals), True, h["gap"]
                        key, since = (len(deals), day, acc2.balance), None
                    else:
                        if since is None:
                            since = t0
                            log.info("履歴が揃っていない（%s 件中 %s 件）: %s", total, None if deals is None else len(deals), mt5.last_error())
            state = "offline" if not term.connected else "ok" if self.shown and since is None else "bad" if failed else "sync"
            # 履歴を読む間に古くなるので、口座の数字は最後に読み直す。返事が遅れた数字と、替わった口座の数字は出さない
            t1 = time.monotonic()
            acc, positions = mt5.account_info(), mt5.positions_total()
            now = time.monotonic()
            if acc is not None and (acc.server, acc.login) == who and now - t1 < 3:
                self.live(state, acct=self.acct, floating=round(acc.profit, 2), balance=round(acc.balance, 2), equity=round(acc.equity, 2), positions=positions)
            if now - t0 > 1:
                log.info("MT5 の返事が遅い: %.1f 秒", now - t0)
            time.sleep(max(0.2, POLL_SEC - (now - t0)))


# ---------- 配る ----------

def make_handler(hub):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = 30  # 相手が黙ったまま・受け取らないままの接続を残さない

        def log_message(self, *a):
            pass

        def send(self, code, ctype, body):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            # 埋め込めるのは手元の画面（tradelog）だけ
            self.send_header("Content-Security-Policy", "frame-ancestors 'self' http://127.0.0.1:* http://localhost:*")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            # 外のサイトが名前を 127.0.0.1 に向けて読みに来るのを断る
            if (self.headers.get("Host") or "").rsplit(":", 1)[0] not in ("127.0.0.1", "localhost"):
                return self.send(403, "text/plain", b"forbidden")
            path = self.path.split("?", 1)[0]
            if path == "/":
                with open(os.path.join(HERE, "dashboard.html"), "rb") as f:
                    return self.send(200, "text/html; charset=utf-8", f.read())
            if path == "/healthz":
                return self.send(200, "text/plain", b"mt5-dashboard")
            if path == "/events":
                return self.events()
            return self.send(404, "text/plain", b"not found")

        def events(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            seen = {}
            try:
                while True:
                    items = hub.wait_new(seen, 5)
                    if not items:
                        self.wfile.write(b": ping\n\n")
                    for name, ver, body in items:
                        self.wfile.write(b"event: " + name.encode() + b"\ndata: " + body + b"\n\n")
                        seen[name] = ver
                    self.wfile.flush()
            except OSError:
                pass  # 画面が閉じられた

    return Handler


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = False  # Windows では True だと 2 つ目が同じ番号で起動できてしまう

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], OSError):  # 画面が閉じられて切れただけの物は残さない
            log.exception("配信で失敗")


def main():
    h = logging.handlers.RotatingFileHandler(os.path.join(HERE, "dashboard.log"), maxBytes=500_000, backupCount=1, encoding="utf-8")
    logging.basicConfig(level=logging.INFO, handlers=[h], format="%(asctime)s %(message)s")
    try:
        import MetaTrader5 as mt5
    except ImportError:
        log.exception("MetaTrader5 の部品が無い")
        return 1
    try:
        forbid_children()
    except OSError:
        log.exception("別のプログラムの起動を禁じられない。MT5 を勝手に起動する恐れがあるので動かさない")
        return 1
    hub = Hub()
    try:
        srv = Server((HOST, PORT), make_handler(hub))
    except OSError as e:
        log.error("ポート %d を開けない（もう動いている？）: %s", PORT, e)
        return 1
    log.info("起動 http://%s:%d", HOST, PORT)
    # MT5 の呼び出しから戻らなくなった時の備え。Python の中が止まっていても効く
    hang = open(os.path.join(HERE, "hang.log"), "w", encoding="utf-8")
    Reader(hub, mt5, beat=lambda: faulthandler.dump_traceback_later(HANG_SEC, exit=True, file=hang)).start()
    try:
        import cloud
        conf = cloud.load_config(CLOUD_CONFIG)
        if conf:
            cloud.Cloud(hub, *conf).start()
    except Exception:
        log.exception("外の画面への送信を始められない。手元の画面はそのまま動かす")
    srv.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
