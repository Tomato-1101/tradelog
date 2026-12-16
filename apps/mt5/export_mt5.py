"""MT5（Windows）から復習用のデータを書き出す。注文・変更・決済は一切しない（読み取りの関数しか呼ばない）。

Mac の scripts/mt5.sh が request.json を置き、タスクスケジューラ（利用者の画面の中＝動いている MT5 につながる）で起動する。
SSH の中から直接 MetaTrader5.initialize() を呼ぶと、画面の外（セッション 0）から動いている MT5 に届かないので、必ずタスク経由で動かす。

書き出す物（取引日ごと。取引日は日本時間 07:00 から翌 07:00。金の毎日の休場が 07:00 前後なので、夜中の取引は前の日に入る）:
  <out>/<YYYY-MM-DD>/account.json   口座の通貨・サーバー・サーバー時刻のずれ（パスワード等は無い）
  <out>/<YYYY-MM-DD>/deals.csv      約定の全件（ミリ秒）
  <out>/<YYYY-MM-DD>/orders.csv     注文の全件（SL/TP・指値の値段を含む）
  <out>/<YYYY-MM-DD>/symbols.json   取引した銘柄の桁数・契約サイズ等
  <out>/<YYYY-MM-DD>/rates_<TF>_<銘柄>.csv.gz  足（M1 は前 7 日、M5 は前 30 日、M15 は前 60 日、H1 は前 120 日から取引日の終わりまで）
  <out>/<YYYY-MM-DD>/ticks_<銘柄>.csv.gz       売買の前後（建てる 5 分前〜閉じた 5 分後）の売値・買値の全ティック
  <out>/<YYYY-MM-DD>/done.json      終わった印（中身は件数と容量）
"""
import csv
import datetime as dt
import gzip
import json
import os
import sys
import time
import traceback

import MetaTrader5 as mt5

TERMINAL = r"C:\Program Files\MetaTrader 5 EXNESS\terminal64.exe"
JST = dt.timezone(dt.timedelta(hours=9))
DAY_START_HOUR_JST = 7
TICK_PAD_SEC = 300
RATE_SPANS = [("M1", mt5.TIMEFRAME_M1, 7), ("M5", mt5.TIMEFRAME_M5, 30), ("M15", mt5.TIMEFRAME_M15, 60), ("H1", mt5.TIMEFRAME_H1, 120)]

DEAL_FIELDS = ["ticket", "order", "time_msc", "type", "entry", "magic", "position_id", "reason", "volume", "price",
               "commission", "swap", "profit", "fee", "symbol", "comment", "external_id"]
ORDER_FIELDS = ["ticket", "time_setup_msc", "time_done_msc", "type", "type_filling", "type_time", "state", "magic",
                "position_id", "position_by_id", "reason", "volume_initial", "volume_current", "price_open", "sl", "tp",
                "price_current", "price_stoplimit", "symbol", "comment", "external_id"]


def server_offset_sec():
    """サーバー時刻（MT5 が返す時刻）と本当の UTC の差。動いている銘柄の最新ティックで測り、30 分単位に丸める。"""
    best = None
    for s in ("BTCUSDTm", "XAUUSDm", "USDJPYm", "JP225m", "USTECm"):
        t = mt5.symbol_info_tick(s)
        if t is None or not t.time:
            continue
        diff = t.time - time.time()
        # 市場が閉じていると最新ティックが古く、差が大きく出る。一番新しい物を使う
        if best is None or diff > best:
            best = diff
    if best is None:
        return None
    return int(round(best / 1800.0)) * 1800


def day_range_server(day, offset):
    start_jst = dt.datetime.combine(day, dt.time(DAY_START_HOUR_JST), JST)
    start_utc = start_jst.astimezone(dt.timezone.utc).replace(tzinfo=None)
    start_srv = start_utc + dt.timedelta(seconds=offset)
    return start_srv, start_srv + dt.timedelta(days=1)


def as_utc(naive):
    # MetaTrader5 の関数は datetime を UTC として扱う（ここでの値はサーバー時刻そのもの）
    return naive.replace(tzinfo=dt.timezone.utc)


def write_csv(path, fields, rows):
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(fields)
        for r in rows:
            d = r._asdict()
            w.writerow([d.get(k, "") for k in fields])


def write_gz_csv(path, header, rows):
    tmp = path + ".part"
    with gzip.open(tmp, "wt", newline="", encoding="utf-8", compresslevel=9) as f:
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)
    os.replace(tmp, path)


def merge_windows(wins):
    wins = sorted(wins)
    out = []
    for a, b in wins:
        if out and a <= out[-1][1]:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def export_day(day, out_root, offset):
    d_from, d_to = day_range_server(day, offset)
    out = os.path.join(out_root, day.isoformat())
    os.makedirs(out, exist_ok=True)

    deals = mt5.history_deals_get(as_utc(d_from), as_utc(d_to)) or ()
    orders = mt5.history_orders_get(as_utc(d_from), as_utc(d_to)) or ()
    # 取引日の中で建てて翌日に閉じたポジションの決済も拾うため、position_id で後ろへ 2 日まで追う
    pos_ids = {x.position_id for x in deals if x.position_id}
    if pos_ids:
        later = mt5.history_deals_get(as_utc(d_to), as_utc(d_to + dt.timedelta(days=2))) or ()
        extra = [x for x in later if x.position_id in pos_ids]
        known = {x.ticket for x in deals}
        deals = tuple(deals) + tuple(x for x in extra if x.ticket not in known)
    write_csv(os.path.join(out, "deals.csv"), DEAL_FIELDS, deals)
    write_csv(os.path.join(out, "orders.csv"), ORDER_FIELDS, orders)
    # 入りの理由（MT5 の自作インジケーター EntryReason が MQL5\Files\tradelog に書く）のうち、この日のポジションの分
    counts_reasons = 0
    dst = os.path.join(out, "entry_reasons.csv")
    if os.path.exists(dst):
        os.remove(dst)
    src = os.path.join(mt5.terminal_info().data_path, "MQL5", "Files", "tradelog", "entry_reasons.csv")
    if os.path.exists(src) and pos_ids:
        # MQL5 の FileOpen(FILE_TXT) は FILE_ANSI を付けないと UTF-16（先頭 FF FE）で書くので、先頭で見分ける
        with open(src, "rb") as f:
            head = f.read(2)
        enc = "utf-16" if head in (b"\xff\xfe", b"\xfe\xff") else "utf-8-sig"
        with open(src, encoding=enc, newline="") as f:
            rows = [r for r in csv.reader(f) if r and r[0] != "position_id" and r[0].isdigit() and int(r[0]) in pos_ids]
        with open(dst, "w", encoding="utf-8", newline="") as f:
            w = csv.writer(f)
            w.writerow(["position_id", "deal_time_msc", "symbol", "reason", "tagged_at"])
            w.writerows(rows)
        counts_reasons = len(rows)
    # 入りが無い時に「自由に書く」窓で残したメモ（EntryReason が entry_notes.csv に書く。12-16 から）のうち、この取引日の分
    counts_notes = 0
    dst = os.path.join(out, "entry_notes.csv")
    if os.path.exists(dst):
        os.remove(dst)
    src = os.path.join(mt5.terminal_info().data_path, "MQL5", "Files", "tradelog", "entry_notes.csv")
    if os.path.exists(src):
        with open(src, "rb") as f:
            head = f.read(2)
        enc = "utf-16" if head in (b"\xff\xfe", b"\xfe\xff") else "utf-8-sig"
        rows = []
        with open(src, encoding=enc, newline="") as f:
            for r in csv.reader(f):
                if len(r) < 4 or r[0] == "noted_at":
                    continue
                try:
                    at = dt.datetime.strptime(r[0], "%Y.%m.%d %H:%M:%S")   # サーバー時刻
                except ValueError:
                    continue
                if d_from <= at < d_to:
                    rows.append(r[:3] + [",".join(r[3:])])
        if rows:
            with open(dst, "w", encoding="utf-8", newline="") as f:
                w = csv.writer(f)
                w.writerow(["noted_at", "noted_at_jst", "symbol", "text"])
                w.writerows(rows)
        counts_notes = len(rows)

    ai = mt5.account_info()
    acct = {"login": ai.login, "server": ai.server, "currency": ai.currency, "leverage": ai.leverage,
            "company": ai.company, "server_offset_sec": offset, "day": day.isoformat(),
            "day_start_hour_jst": DAY_START_HOUR_JST, "range_server": [d_from.isoformat(), d_to.isoformat()],
            "exported_at_utc": dt.datetime.now(dt.timezone.utc).isoformat()}
    with open(os.path.join(out, "account.json"), "w", encoding="utf-8") as f:
        json.dump(acct, f, ensure_ascii=False, indent=1)

    symbols = sorted({x.symbol for x in deals if x.symbol})
    syminfo = {}
    for s in symbols:
        si = mt5.symbol_info(s)
        if si is None:
            continue
        syminfo[s] = {k: getattr(si, k) for k in ("digits", "point", "trade_contract_size", "trade_tick_value",
                                                   "trade_tick_size", "currency_base", "currency_profit",
                                                   "volume_min", "volume_step", "spread", "description", "path")}
    with open(os.path.join(out, "symbols.json"), "w", encoding="utf-8") as f:
        json.dump(syminfo, f, ensure_ascii=False, indent=1)

    counts = {"deals": len(deals), "orders": len(orders), "reasons": counts_reasons, "notes": counts_notes, "rates": {}, "ticks": {}}
    for s in symbols:
        for name, tf, back in RATE_SPANS:
            r = mt5.copy_rates_range(s, tf, as_utc(d_from - dt.timedelta(days=back)), as_utc(d_to))
            if r is None:
                counts["rates"][f"{name}_{s}"] = f"error {mt5.last_error()}"
                continue
            write_gz_csv(os.path.join(out, f"rates_{name}_{s}.csv.gz"),
                         ["time", "open", "high", "low", "close", "tick_volume", "spread", "real_volume"],
                         ([int(x["time"]), x["open"], x["high"], x["low"], x["close"], int(x["tick_volume"]),
                           int(x["spread"]), int(x["real_volume"])] for x in r))
            counts["rates"][f"{name}_{s}"] = len(r)

        # ポジションごとの時間帯（建てる 5 分前〜閉じた 5 分後）をまとめてティックを取る
        by_pos = {}
        for x in deals:
            if x.symbol == s and x.position_id:
                a, b = by_pos.get(x.position_id, (x.time_msc, x.time_msc))
                by_pos[x.position_id] = (min(a, x.time_msc), max(b, x.time_msc))
        wins = merge_windows([(a // 1000 - TICK_PAD_SEC, b // 1000 + TICK_PAD_SEC) for a, b in by_pos.values()])
        rows = []
        for a, b in wins:
            t = mt5.copy_ticks_range(s, dt.datetime.fromtimestamp(a, dt.timezone.utc),
                                     dt.datetime.fromtimestamp(b, dt.timezone.utc), mt5.COPY_TICKS_ALL)
            if t is None:
                continue
            rows.extend([int(x["time_msc"]), x["bid"], x["ask"], int(x["flags"])] for x in t)
        write_gz_csv(os.path.join(out, f"ticks_{s}.csv.gz"), ["time_msc", "bid", "ask", "flags"], rows)
        counts["ticks"][s] = len(rows)

    size = sum(os.path.getsize(os.path.join(out, f)) for f in os.listdir(out))
    counts["bytes"] = size
    with open(os.path.join(out, "done.json"), "w", encoding="utf-8") as f:
        json.dump(counts, f, ensure_ascii=False, indent=1)
    return counts


def scan_days(n, offset):
    """前 n 日の取引日ごとの「建てた回数」を数える（どの日を書き出す価値があるか決めるため）。"""
    today = (dt.datetime.now(JST) - dt.timedelta(hours=DAY_START_HOUR_JST)).date()
    first, _ = day_range_server(today - dt.timedelta(days=n), offset)
    _, last = day_range_server(today, offset)
    counts = {}
    for x in mt5.history_deals_get(as_utc(first), as_utc(last)) or ():
        if x.entry != 0 or not x.symbol:
            continue
        jst = dt.datetime.fromtimestamp(x.time - offset, dt.timezone.utc).astimezone(JST)
        day = (jst - dt.timedelta(hours=DAY_START_HOUR_JST)).date().isoformat()
        counts[day] = counts.get(day, 0) + 1
    return dict(sorted(counts.items()))


def main():
    base = os.path.dirname(os.path.abspath(__file__))
    req_path = os.path.join(base, "request.json")
    status_path = os.path.join(base, "status.json")
    status = {"started_at": dt.datetime.now(dt.timezone.utc).isoformat(), "ok": False}
    try:
        with open(req_path, encoding="utf-8") as f:
            req = json.load(f)
        out_root = os.path.expandvars(req.get("out", r"%USERPROFILE%\tradelog\data\mt5"))
        days = [dt.date.fromisoformat(x) for x in req.get("days", [])]
        status["request_id"] = req.get("id")
        if not mt5.initialize(path=TERMINAL):
            raise RuntimeError(f"initialize failed: {mt5.last_error()}")
        try:
            offset = server_offset_sec()
            if offset is None:
                raise RuntimeError("サーバー時刻のずれを測れない（ティックが取れない）")
            status["server_offset_sec"] = offset
            if req.get("scan_days"):
                status["scan"] = scan_days(int(req["scan_days"]), offset)
            status["days"] = {d.isoformat(): export_day(d, out_root, offset) for d in days}
            status["ok"] = True
        finally:
            mt5.shutdown()
    except Exception as e:  # 失敗は status.json に書いて Mac に伝える（握り潰さない）
        status["error"] = f"{type(e).__name__}: {e}"
        status["trace"] = traceback.format_exc()
    status["finished_at"] = dt.datetime.now(dt.timezone.utc).isoformat()
    tmp = status_path + ".part"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(status, f, ensure_ascii=False, indent=1)
    os.replace(tmp, status_path)
    return 0 if status["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
