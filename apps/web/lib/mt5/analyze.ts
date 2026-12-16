// MT5 の書き出し（scripts/mt5.sh export → data/mt5/<取引日>/）から、1 日の復習の材料を作る。
// 損益はブローカーの数字（profit + commission + swap + fee）をそのまま足すだけで、自分では計算しない。
// 「入った瞬間に見えていた値」は、その 1 分足の始まりから約定までのティックで作りかけの足を作り、その足までで計算する。

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { parse } from 'csv-parse/sync';
import {
  type Bar, atr, bollinger, cci, fractals, parabolicSar, rci, roundSteps, sma, stochastic, vwap, williamsR,
} from './indicators';

export type Deal = {
  ticket: string; order: string; timeMs: number; type: number; entry: number; positionId: string; reason: number;
  volume: number; price: number; commission: number; swap: number; profit: number; fee: number; symbol: string; comment: string;
};
export type Tick = { timeMs: number; bid: number; ask: number };
export type SymbolInfo = { digits: number; point: number; trade_tick_value: number; trade_tick_size: number; trade_contract_size: number };
export type Account = { currency: string; server_offset_sec: number; day: string; day_start_hour_jst: number; range_server: [string, string] };

export type DayData = {
  dir: string; account: Account; deals: Deal[]; symbols: Record<string, SymbolInfo>;
  rates: Record<string, Record<string, Bar[]>>; ticks: Record<string, Tick[]>;
  /** 入りの理由（MT5 の EntryReason のボタン）。ポジション ID → 理由。後から押した方が勝つ */
  reasons: Record<string, string>;
  /** 「自由に書く」窓で入りに付けた文（ボタンに無い理由）。ポジション ID → 書いた順 */
  notes: Record<string, string[]>;
  /** 入りが無い時に書いたメモ（entry_notes.csv）。時刻はサーバー時刻の文字列のまま */
  memos: { at: string; atJst: string; symbol: string; text: string }[];
};

/** EntryReason のボタン（InpReasons の初期値と同じ）。これに無い理由は「自由に書く」窓の文として分ける。
 *  ボタンを変えたらここも揃える（12-16 から自由に書いた文も同じ entry_reasons.csv に入るため） */
export const ENTRY_BUTTONS = ['オシの勢い', '線タッチ逆張り', '押し目・戻り', 'キリ番で反発', 'キリ番を抜け', '高安の攻防', 'なんとなく'];

const num = (s: string) => (s === '' || s == null ? NaN : Number(s));

function readCsv(file: string): Record<string, string>[] {
  const buf = fs.readFileSync(file);
  const text = file.endsWith('.gz') ? zlib.gunzipSync(buf).toString('utf8') : buf.toString('utf8');
  return parse(text, { columns: true, skip_empty_lines: true });
}

export function loadDay(dir: string): DayData {
  const account = JSON.parse(fs.readFileSync(path.join(dir, 'account.json'), 'utf8')) as Account;
  const symbols = JSON.parse(fs.readFileSync(path.join(dir, 'symbols.json'), 'utf8')) as Record<string, SymbolInfo>;
  const deals: Deal[] = readCsv(path.join(dir, 'deals.csv')).map((r) => ({
    ticket: r.ticket, order: r.order, timeMs: num(r.time_msc), type: num(r.type), entry: num(r.entry), positionId: r.position_id,
    reason: num(r.reason), volume: num(r.volume), price: num(r.price), commission: num(r.commission), swap: num(r.swap),
    profit: num(r.profit), fee: num(r.fee), symbol: r.symbol, comment: r.comment ?? '',
  }));
  const rates: DayData['rates'] = {};
  const ticks: DayData['ticks'] = {};
  for (const f of fs.readdirSync(dir)) {
    let m = f.match(/^rates_(M1|M5|M15|H1)_(.+)\.csv\.gz$/);
    if (m) {
      (rates[m[2]] ??= {})[m[1]] = readCsv(path.join(dir, f)).map((r) => ({
        time: num(r.time), open: num(r.open), high: num(r.high), low: num(r.low), close: num(r.close),
        tickVolume: num(r.tick_volume), spread: num(r.spread),
      }));
      continue;
    }
    m = f.match(/^ticks_(.+)\.csv\.gz$/);
    if (m) ticks[m[1]] = readCsv(path.join(dir, f)).map((r) => ({ timeMs: num(r.time_msc), bid: num(r.bid), ask: num(r.ask) }));
  }
  const reasons: Record<string, string> = {};
  const notes: Record<string, string[]> = {};
  const rf = path.join(dir, 'entry_reasons.csv');
  if (fs.existsSync(rf)) for (const r of readCsv(rf)) {
    if (!r.position_id || !r.reason) continue;
    if (ENTRY_BUTTONS.includes(r.reason)) reasons[r.position_id] = r.reason;
    else (notes[r.position_id] ??= []).push(r.reason);
  }
  const mf = path.join(dir, 'entry_notes.csv');
  const memos = fs.existsSync(mf)
    ? readCsv(mf).filter((r) => r.text).map((r) => ({ at: r.noted_at, atJst: r.noted_at_jst, symbol: r.symbol, text: r.text }))
    : [];
  return { dir, account, deals, symbols, rates, ticks, reasons, notes, memos };
}

// ---------- ポジション ----------

export type Position = {
  id: string; symbol: string; side: 'buy' | 'sell'; openMs: number; closeMs: number | null; volume: number;
  entryPrice: number; exitPrice: number | null; pnl: number; closed: boolean; deals: Deal[];
  openReason: number; closeReason: number | null;
};

const DEAL_BUY = 0, DEAL_SELL = 1, ENTRY_IN = 0;

/** 約定を position_id でまとめる。売買以外（入出金など）は除く。 */
export function buildPositions(deals: Deal[]): Position[] {
  const by = new Map<string, Deal[]>();
  for (const d of deals) {
    if (d.type !== DEAL_BUY && d.type !== DEAL_SELL) continue;
    if (!d.positionId || d.positionId === '0') continue;
    const a = by.get(d.positionId) ?? [];
    a.push(d);
    by.set(d.positionId, a);
  }
  const out: Position[] = [];
  for (const [id, ds] of by) {
    ds.sort((a, b) => a.timeMs - b.timeMs);
    const ins = ds.filter((d) => d.entry === ENTRY_IN);
    const outs = ds.filter((d) => d.entry !== ENTRY_IN);
    if (ins.length === 0) continue; // 建てが範囲の外（前の日に建てた物）
    const volIn = ins.reduce((s, d) => s + d.volume, 0);
    const volOut = outs.reduce((s, d) => s + d.volume, 0);
    const vwapOf = (xs: Deal[]) => xs.reduce((s, d) => s + d.price * d.volume, 0) / xs.reduce((s, d) => s + d.volume, 0);
    out.push({
      id, symbol: ins[0].symbol, side: ins[0].type === DEAL_BUY ? 'buy' : 'sell', openMs: ins[0].timeMs,
      closeMs: outs.length ? outs[outs.length - 1].timeMs : null, volume: volIn, entryPrice: vwapOf(ins),
      exitPrice: outs.length ? vwapOf(outs) : null, pnl: ds.reduce((s, d) => s + d.profit + d.commission + d.swap + d.fee, 0),
      closed: outs.length > 0 && Math.abs(volOut - volIn) < 1e-9, deals: ds, openReason: ins[0].reason,
      closeReason: outs.length ? outs[outs.length - 1].reason : null,
    });
  }
  return out.sort((a, b) => a.openMs - b.openMs);
}

export const REASON_LABEL: Record<number, string> = { 0: 'PC', 1: 'スマホ', 2: 'Web', 3: 'EA', 4: 'SL', 5: 'TP', 6: 'ロスカット', 7: '丸め', 8: '変動証拠金' };

// ---------- 入った瞬間の状態 ----------

const OSC = ['wpr', 'stochK', 'cci', 'rci9'] as const;
type OscName = (typeof OSC)[number];
const OSC_LABEL: Record<OscName, string> = { wpr: '%R(14)', stochK: 'ストキャス(5,3,3)', cci: 'CCI(14)', rci9: 'RCI短(9)' };
export { OSC, OSC_LABEL };

export type LevelHit = { name: string; price: number; distAtr: number };

export type EntryContext = {
  atr: number; spread: number | null;
  sarTrend: number; sarAligned: boolean; m5SarAligned: boolean | null; m15SarAligned: boolean | null;
  osc: Record<OscName, { now: number; slope3: number; aligned: boolean }>; rci14: number;
  oscAlignedCount: number; oscAllAligned: boolean; fromExtreme: boolean;
  levels: Record<string, number>; // VWAP・平均線・BB の今の値
  touched: string[];               // 直近 3 本（作りかけの足を含む）で触れた線
  touchReversal: string[];         // 触れて、入った方向へ跳ね返している線（買いなら線より上で買った）
  nearestRound: LevelHit & { tier: string };
  priorLevels: { above: LevelHit | null; below: LevelHit | null };
  priorBreak: string | null;       // 直近 3 本で抜けた前の高値/安値（入った方向に抜けた物）
  priorBounce: string | null;      // 前の高値/安値に 0.3ATR 以内まで寄ってから入った方向へ戻した
  aboveMa200: boolean | null; ma20Slope: number;
  /** 直前 20 本（確定した 1 分足）の一方向度＝進んだ幅÷通った道のり。MT5 の MarketGauge と同じ式 */
  er20: number;
  /** 直前 20 本の進んだ向きと同じ向きに入ったか（追いかけ）。逆なら逆張り */
  er20Chase: boolean;
  bbPos: number;                   // BB の中での位置（0=下限 1=上限）
};

function barIndexAt(bars: Bar[], tSec: number): number {
  let lo = 0, hi = bars.length - 1, ans = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (bars[mid].time <= tSec) { ans = mid; lo = mid + 1; } else hi = mid - 1;
  }
  return ans;
}

function ticksBetween(ticks: Tick[], fromMs: number, toMs: number): Tick[] {
  let lo = 0, hi = ticks.length;
  while (lo < hi) { const m = (lo + hi) >> 1; if (ticks[m].timeMs < fromMs) lo = m + 1; else hi = m; }
  const out: Tick[] = [];
  for (let i = lo; i < ticks.length && ticks[i].timeMs <= toMs; i++) out.push(ticks[i]);
  return out;
}

/** 約定の瞬間までの足（最後は作りかけ）。チャートは売値（bid）で描かれる。 */
function barsAsSeen(bars: Bar[], ticks: Tick[], tMs: number, lookback = 320): { win: Bar[]; closedIdx: number } | null {
  const tSec = Math.floor(tMs / 1000);
  const i = barIndexAt(bars, tSec);
  if (i < 30) return null;
  const win = bars.slice(Math.max(0, i - lookback), i + 1).map((b) => ({ ...b }));
  const cur = win[win.length - 1];
  const ts = ticksBetween(ticks, cur.time * 1000, tMs);
  if (ts.length) {
    cur.high = Math.max(...ts.map((t) => t.bid));
    cur.low = Math.min(...ts.map((t) => t.bid));
    cur.close = ts[ts.length - 1].bid;
    cur.open = Math.min(Math.max(cur.open, cur.low), cur.high);
    cur.high = Math.max(cur.high, cur.open);
    cur.low = Math.min(cur.low, cur.open);
    cur.tickVolume = ts.length;
  }
  return { win, closedIdx: win.length - 2 };
}

function higherTfSar(bars: Bar[] | undefined, tMs: number): number | null {
  if (!bars) return null;
  const i = barIndexAt(bars, Math.floor(tMs / 1000)); // 作りかけの足（MT5 はこの足では向きを変えない）
  if (i < 5) return null;
  const { trend } = parabolicSar(bars.slice(Math.max(0, i - 300), i + 1));
  return trend[trend.length - 1];
}

/** 前の高値・安値の候補（前の取引日の高安、今日ここまでの高安、5 分足・15 分足の確定したフラクタル 24 時間分）。 */
function priorLevelList(d: DayData, symbol: string, tMs: number): { name: string; price: number }[] {
  const out: { name: string; price: number }[] = [];
  const m5 = d.rates[symbol]?.M5;
  const dayStartSec = Date.parse(d.account.range_server[0] + 'Z') / 1000;
  const tSec = Math.floor(tMs / 1000);
  if (m5) {
    const prev = m5.filter((b) => b.time >= dayStartSec - 86400 && b.time < dayStartSec);
    if (prev.length) {
      out.push({ name: '前日高値', price: Math.max(...prev.map((b) => b.high)) });
      out.push({ name: '前日安値', price: Math.min(...prev.map((b) => b.low)) });
    }
    const today = m5.filter((b) => b.time >= dayStartSec && b.time + 300 <= tSec);
    if (today.length) {
      out.push({ name: '当日高値', price: Math.max(...today.map((b) => b.high)) });
      out.push({ name: '当日安値', price: Math.min(...today.map((b) => b.low)) });
    }
  }
  for (const [tf, sec] of [['M5', 300], ['M15', 900]] as const) {
    const bars = d.rates[symbol]?.[tf];
    if (!bars) continue;
    const i = barIndexAt(bars, tSec);
    const from = Math.max(0, barIndexAt(bars, tSec - 86400));
    const seg = bars.slice(from, i + 1);
    const f = fractals(seg);
    for (let k = 0; k < seg.length; k++) {
      if (seg[k].time + 3 * sec > tSec) break; // まだ確定していない
      if (f.up[k]) out.push({ name: `${tf}の戻り高値`, price: seg[k].high });
      if (f.down[k]) out.push({ name: `${tf}の押し安値`, price: seg[k].low });
    }
  }
  return out;
}

export function entryContext(d: DayData, p: Position): EntryContext | null {
  const m1 = d.rates[p.symbol]?.M1;
  const ticks = d.ticks[p.symbol] ?? [];
  if (!m1) return null;
  const seen = barsAsSeen(m1, ticks, p.openMs);
  if (!seen) return null;
  const { win } = seen;
  const L = win.length - 1;
  const close = win.map((b) => b.close);
  const dir = p.side === 'buy' ? 1 : -1;
  const a = atr(win, 14)[L - 1] || NaN;
  const { trend } = parabolicSar(win);
  const w = williamsR(win, 14), st = stochastic(win, 5, 3, 3), c = cci(win, 14), r9 = rci(close, 9), r14 = rci(close, 14);
  const series: Record<OscName, number[]> = { wpr: w, stochK: st.k, cci: c, rci9: r9 };
  const osc = {} as EntryContext['osc'];
  for (const k of OSC) {
    const s = series[k];
    const slope3 = s[L] - s[L - 3];
    osc[k] = { now: s[L], slope3, aligned: Math.sign(slope3) === dir };
  }
  const oscAlignedCount = OSC.filter((k) => osc[k].aligned).length;
  const back = (s: number[]) => s.slice(L - 5, L + 1);
  const fromExtreme = dir > 0
    ? Math.min(...back(w)) <= -80 || Math.min(...back(st.k)) <= 20 || Math.min(...back(c)) <= -100 || Math.min(...back(r9)) <= -80
    : Math.max(...back(w)) >= -20 || Math.max(...back(st.k)) >= 80 || Math.max(...back(c)) >= 100 || Math.max(...back(r9)) >= 80;

  const bb = bollinger(close, 20, 2);
  const lv: Record<string, number> = {
    VWAP: vwap(win)[L], MA20: sma(close, 20)[L], MA50: sma(close, 50)[L], MA100: sma(close, 100)[L], MA200: sma(close, 200)[L],
    BB上: bb.upper[L], BB下: bb.lower[L],
  };
  const recent = win.slice(L - 2, L + 1);
  const touched: string[] = [], touchReversal: string[] = [];
  for (const [name, v] of Object.entries(lv)) {
    if (!Number.isFinite(v)) continue;
    if (recent.some((b) => b.low <= v && v <= b.high)) {
      touched.push(name);
      if ((dir > 0 && p.entryPrice >= v) || (dir < 0 && p.entryPrice <= v)) touchReversal.push(name);
    }
  }
  // キリ番
  const [minor, mid, major] = roundSteps(p.symbol, p.entryPrice);
  const near = Math.round(p.entryPrice / minor) * minor;
  const tier = Math.abs(near / major - Math.round(near / major)) < 1e-9 ? '太' : Math.abs(near / mid - Math.round(near / mid)) < 1e-9 ? '中' : '細';
  const nearestRound = { name: `キリ番${near}`, price: near, distAtr: (p.entryPrice - near) / a, tier };
  if (recent.some((b) => b.low <= near && near <= b.high)) {
    touched.push(`キリ番(${tier})`);
    if ((dir > 0 && p.entryPrice >= near) || (dir < 0 && p.entryPrice <= near)) touchReversal.push(`キリ番(${tier})`);
  }
  // 前の高値・安値
  const pl = priorLevelList(d, p.symbol, p.openMs);
  let above: LevelHit | null = null, below: LevelHit | null = null;
  for (const x of pl) {
    const dist = (x.price - p.entryPrice) / a;
    if (x.price >= p.entryPrice && (!above || x.price < above.price)) above = { ...x, distAtr: dist };
    if (x.price < p.entryPrice && (!below || x.price > below.price)) below = { ...x, distAtr: dist };
  }
  let priorBreak: string | null = null, priorBounce: string | null = null;
  const lo3 = Math.min(...recent.map((b) => b.low)), hi3 = Math.max(...recent.map((b) => b.high));
  for (const x of pl) {
    if (dir > 0 && lo3 < x.price && p.entryPrice > x.price && x.price > p.entryPrice - 1.0 * a && win[L - 3].close < x.price) priorBreak ??= x.name;
    if (dir < 0 && hi3 > x.price && p.entryPrice < x.price && x.price < p.entryPrice + 1.0 * a && win[L - 3].close > x.price) priorBreak ??= x.name;
    if (dir > 0 && Math.abs(lo3 - x.price) <= 0.3 * a && p.entryPrice > x.price) priorBounce ??= x.name;
    if (dir < 0 && Math.abs(hi3 - x.price) <= 0.3 * a && p.entryPrice < x.price) priorBounce ??= x.name;
  }
  const t0 = ticksBetween(ticks, p.openMs - 5000, p.openMs);
  const spread = t0.length ? t0[t0.length - 1].ask - t0[t0.length - 1].bid : null;
  const m5s = higherTfSar(d.rates[p.symbol]?.M5, p.openMs), m15s = higherTfSar(d.rates[p.symbol]?.M15, p.openMs);
  const ma20 = sma(close, 20);
  const k = L - 1; // 確定した最後の足
  let path = 0;
  for (let i = k - 19; i <= k; i++) path += Math.abs(close[i] - close[i - 1]);
  const mv = close[k] - close[k - 20];
  const er20 = path > 0 ? Math.abs(mv) / path : 0;
  return {
    atr: a, spread, sarTrend: trend[L], sarAligned: trend[L] === dir,
    m5SarAligned: m5s == null ? null : m5s === dir, m15SarAligned: m15s == null ? null : m15s === dir,
    osc, rci14: r14[L], oscAlignedCount, oscAllAligned: oscAlignedCount === OSC.length, fromExtreme,
    levels: lv, touched, touchReversal, nearestRound, priorLevels: { above, below }, priorBreak, priorBounce,
    aboveMa200: Number.isFinite(lv.MA200) ? (p.entryPrice > lv.MA200) === (dir > 0) : null,
    ma20Slope: (ma20[L] - ma20[L - 5]) / a,
    er20, er20Chase: mv * dir > 0,
    bbPos: (p.entryPrice - lv.BB下) / (lv.BB上 - lv.BB下),
  };
}

// ---------- 入ってからの値動き ----------

export type Excursion = {
  mae: number; mfe: number; maeJpy: number; mfeJpy: number; realized: number; givebackJpy: number;
  secToMfe: number; secToMae: number; holdSec: number; after5mFavor: number; after5mFavorJpy: number; yenPerPrice: number;
};

export function excursion(d: DayData, p: Position): Excursion | null {
  if (!p.closed || p.closeMs == null || p.exitPrice == null) return null;
  const ticks = ticksBetween(d.ticks[p.symbol] ?? [], p.openMs, p.closeMs);
  const dir = p.side === 'buy' ? 1 : -1;
  const si = d.symbols[p.symbol];
  const realized = (p.exitPrice - p.entryPrice) * dir;
  // 1 価格あたりの円。実際の損益から逆算できればそれを使う（為替の換算が入るため）
  const fromPnl = Math.abs(realized) > 1e-9 ? p.deals.reduce((s, x) => s + x.profit, 0) / realized : NaN;
  const yenPerPrice = Number.isFinite(fromPnl) && fromPnl > 0 ? fromPnl : (si.trade_tick_value / si.trade_tick_size) * p.volume;
  let mae = 0, mfe = 0, tMae = p.openMs, tMfe = p.openMs;
  for (const t of ticks) {
    const v = ((dir > 0 ? t.bid : t.ask) - p.entryPrice) * dir;
    if (v < mae) { mae = v; tMae = t.timeMs; }
    if (v > mfe) { mfe = v; tMfe = t.timeMs; }
  }
  mae = Math.min(mae, realized); mfe = Math.max(mfe, realized);
  // 決済後 5 分で入った方向にどこまで進んだか（早すぎる利確・損切りの確認）
  const m1 = d.rates[p.symbol]?.M1 ?? [];
  const cs = Math.floor(p.closeMs / 1000);
  const after = m1.filter((b) => b.time + 60 > cs && b.time <= cs + 300);
  const after5mFavor = after.length ? Math.max(...after.map((b) => (dir > 0 ? b.high : -b.low))) * 1 - (dir > 0 ? p.exitPrice : -p.exitPrice) : 0;
  return {
    mae, mfe, maeJpy: mae * yenPerPrice, mfeJpy: mfe * yenPerPrice, realized, givebackJpy: (mfe - realized) * yenPerPrice,
    secToMfe: (tMfe - p.openMs) / 1000, secToMae: (tMae - p.openMs) / 1000, holdSec: (p.closeMs - p.openMs) / 1000,
    after5mFavor, after5mFavorJpy: after5mFavor * yenPerPrice, yenPerPrice,
  };
}

// ---------- 集計 ----------

export type Trade = Position & { ctx: EntryContext | null; ex: Excursion | null; why: string | null; notes: string[] };

export function analyzeDay(d: DayData): Trade[] {
  const [fromS, toS] = d.account.range_server.map((s) => Date.parse(s + 'Z'));
  return buildPositions(d.deals)
    .filter((p) => p.openMs >= fromS && p.openMs < toS)
    .map((p) => ({ ...p, ctx: entryContext(d, p), ex: excursion(d, p), why: d.reasons[p.id] ?? null, notes: d.notes[p.id] ?? [] }));
}

export type Group = { n: number; wins: number; pnl: number; winRate: number; avg: number };
export function group(ts: Trade[]): Group {
  const n = ts.length, wins = ts.filter((t) => t.pnl > 0).length, pnl = ts.reduce((s, t) => s + t.pnl, 0);
  return { n, wins, pnl, winRate: n ? wins / n : NaN, avg: n ? pnl / n : NaN };
}

export const jst = (ms: number) => new Date(ms + 9 * 3600_000).toISOString().slice(11, 19);
export const jstHour = (ms: number) => new Date(ms + 9 * 3600_000).getUTCHours();

// ---------- 落ち着きの警告（MT5 の TodayStats）の見直し用 ----------

export type CalmTag = { streak: number; hold: 'loser' | 'winner' | 'none'; recentLow: boolean | null };
type CalmIn = { openMs: number; closeMs: number | null; pnl: number };

/** 入った時点の状態。連敗は入る前に閉じた物を閉じた順に数え、0 円は飛ばす。hold は入った時に持っていた物の最後の結果（画面では含み損益で見る）。
 *  recentLow は入る前に閉じた直近 10 回で勝ちが半分未満か（10 回たまっていなければ null）。TodayStats と同じ数え方 */
export function calmTags<T extends CalmIn>(ts: T[]): CalmTag[] {
  const closed = ts.filter((t) => t.closeMs != null).sort((a, b) => a.closeMs! - b.closeMs!);
  return ts.map((t) => {
    const before = closed.filter((p) => p !== t && p.closeMs! <= t.openMs);
    let streak = 0;
    for (let i = before.length - 1; i >= 0; i--) {
      if (before[i].pnl < 0) streak++;
      else if (before[i].pnl > 0) break;
    }
    const last = before.slice(-10);
    const held = ts.filter((o) => o !== t && o.openMs < t.openMs && (o.closeMs ?? Infinity) > t.openMs);
    const hold = held.some((o) => o.pnl < 0) ? 'loser' : held.length ? 'winner' : 'none';
    return { streak, hold, recentLow: last.length < 10 ? null : last.filter((p) => p.pnl > 0).length * 2 < 10 };
  });
}
