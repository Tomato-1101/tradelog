// MT5 のチャートで本人が見ているインジケーターを、MT5 と同じ式で足から計算し直す（復習で「入った瞬間の値」を出すため）。
// 値は足の配列と同じ長さ。計算できない所は NaN。足は古い順。
// 自作の VWAP・RCI は Windows の MQL5\Indicators\VWAP.mq5 / RCI.mq5（本人の MT5 の最新）を写した。

export type Bar = { time: number; open: number; high: number; low: number; close: number; tickVolume: number; spread: number };

const nan = (n: number) => new Array<number>(n).fill(NaN);

export function sma(src: number[], period: number): number[] {
  const out = nan(src.length);
  let sum = 0;
  for (let i = 0; i < src.length; i++) {
    sum += src[i];
    if (i >= period) sum -= src[i - period];
    if (i >= period - 1) out[i] = sum / period;
  }
  return out;
}

/** ボリンジャーバンド。MT5 の標準と同じく母集団の標準偏差（n で割る）。 */
export function bollinger(close: number[], period = 20, dev = 2) {
  const mid = sma(close, period);
  const upper = nan(close.length), lower = nan(close.length);
  for (let i = period - 1; i < close.length; i++) {
    let s = 0;
    for (let k = i - period + 1; k <= i; k++) s += (close[k] - mid[i]) ** 2;
    const sd = Math.sqrt(s / period);
    upper[i] = mid[i] + dev * sd;
    lower[i] = mid[i] - dev * sd;
  }
  return { mid, upper, lower };
}

/**
 * パラボリック SAR（MT5 の Indicators\Examples\ParabolicSAR.mq5 をそのまま写した）。
 * MT5 は最後の足（作りかけ）では向きを変えない。最後の足の点は、ひとつ前の足までで決まった次の SAR。
 * trend: 1=上向き（点が下・買いだけ）、-1=下向き（点が上・売りだけ）。trend[i] は足 i の点の向き。
 */
export function parabolicSar(bars: Bar[], step = 0.02, maximum = 0.2) {
  const n = bars.length;
  const sar = nan(n), ep = nan(n), af = nan(n), trend = new Array<number>(n).fill(0);
  if (n < 3) return { sar, trend };
  const hi = (i: number) => bars[i].high, lo = (i: number) => bars[i].low;
  const getHigh = (cur: number, start: number) => { let r = hi(start); for (let i = start + 1; i <= cur; i++) r = Math.max(r, hi(i)); return r; };
  const getLow = (cur: number, start: number) => { let r = lo(start); for (let i = start + 1; i <= cur; i++) r = Math.min(r, lo(i)); return r; };
  af[0] = step; af[1] = step; sar[0] = hi(0);
  let lastRev = 0, long = false;
  sar[1] = getHigh(1, 0);
  ep[0] = lo(1); ep[1] = lo(1);
  trend[0] = -1;
  for (let i = 1; i < n - 1; i++) {
    if (long) {
      if (sar[i] > lo(i)) { long = false; sar[i] = getHigh(i, lastRev); ep[i] = lo(i); lastRev = i; af[i] = step; }
    } else if (sar[i] < hi(i)) { long = true; sar[i] = getLow(i, lastRev); ep[i] = hi(i); lastRev = i; af[i] = step; }
    if (long) {
      if (hi(i) > ep[i - 1] && i !== lastRev) { ep[i] = hi(i); af[i] = Math.min(af[i - 1] + step, maximum); }
      else if (i !== lastRev) { af[i] = af[i - 1]; ep[i] = ep[i - 1]; }
      sar[i + 1] = sar[i] + af[i] * (ep[i] - sar[i]);
      if (sar[i + 1] > lo(i) || sar[i + 1] > lo(i - 1)) sar[i + 1] = Math.min(lo(i), lo(i - 1));
    } else {
      if (lo(i) < ep[i - 1] && i !== lastRev) { ep[i] = lo(i); af[i] = Math.min(af[i - 1] + step, maximum); }
      else if (i !== lastRev) { af[i] = af[i - 1]; ep[i] = ep[i - 1]; }
      sar[i + 1] = sar[i] + af[i] * (ep[i] - sar[i]);
      if (sar[i + 1] < hi(i) || sar[i + 1] < hi(i - 1)) sar[i + 1] = Math.max(hi(i), hi(i - 1));
    }
    trend[i] = long ? 1 : -1;
  }
  trend[n - 1] = trend[n - 2];
  return { sar, trend };
}

/** ウィリアムズ %R（-100〜0）。 */
export function williamsR(bars: Bar[], period = 14): number[] {
  const out = nan(bars.length);
  for (let i = period - 1; i < bars.length; i++) {
    let hh = -Infinity, ll = Infinity;
    for (let k = i - period + 1; k <= i; k++) { hh = Math.max(hh, bars[k].high); ll = Math.min(ll, bars[k].low); }
    out[i] = hh === ll ? -50 : -100 * (hh - bars[i].close) / (hh - ll);
  }
  return out;
}

/** ストキャスティクス（MT5 既定: 安値/高値・単純平均）。%K は slowing 本の分子・分母の合計の比。 */
export function stochastic(bars: Bar[], kPeriod = 5, dPeriod = 3, slowing = 3) {
  const n = bars.length;
  const num = nan(n), den = nan(n), k = nan(n);
  for (let i = kPeriod - 1; i < n; i++) {
    let hh = -Infinity, ll = Infinity;
    for (let j = i - kPeriod + 1; j <= i; j++) { hh = Math.max(hh, bars[j].high); ll = Math.min(ll, bars[j].low); }
    num[i] = bars[i].close - ll; den[i] = hh - ll;
  }
  for (let i = kPeriod - 1 + slowing - 1; i < n; i++) {
    let a = 0, b = 0;
    for (let j = i - slowing + 1; j <= i; j++) { a += num[j]; b += den[j]; }
    k[i] = b === 0 ? 100 : (100 * a) / b;
  }
  const d = nan(n);
  for (let i = 0; i < n; i++) {
    if (i < dPeriod - 1) continue;
    let s = 0, ok = true;
    for (let j = i - dPeriod + 1; j <= i; j++) { if (Number.isNaN(k[j])) { ok = false; break; } s += k[j]; }
    if (ok) d[i] = s / dPeriod;
  }
  return { k, d };
}

/** CCI（典型価格・平均偏差 × 0.015）。 */
export function cci(bars: Bar[], period = 14): number[] {
  const tp = bars.map((b) => (b.high + b.low + b.close) / 3);
  const m = sma(tp, period);
  const out = nan(bars.length);
  for (let i = period - 1; i < bars.length; i++) {
    let md = 0;
    for (let k = i - period + 1; k <= i; k++) md += Math.abs(tp[k] - m[i]);
    md /= period;
    out[i] = md === 0 ? 0 : (tp[i] - m[i]) / (0.015 * md);
  }
  return out;
}

/** RCI（RCI.mq5 の CalcRCI を写した。同値は平均順位、-100〜+100）。 */
export function rci(close: number[], period: number): number[] {
  const out = nan(close.length);
  for (let i = period - 1; i < close.length; i++) {
    let sum = 0;
    for (let a = 0; a < period; a++) {
      const pa = close[i - a];
      let higher = 0, equal = 0;
      for (let b = 0; b < period; b++) {
        const pb = close[i - b];
        if (pb > pa) higher++;
        else if (pb === pa) equal++;
      }
      const d = a + 1 - (higher + (equal + 1) / 2);
      sum += d * d;
    }
    out[i] = (1 - (6 * sum) / (period * (period * period - 1))) * 100;
  }
  return out;
}

/** VWAP（VWAP.mq5 を写した。サーバーの日付で毎日やり直し、出来高はティック数）。 */
export function vwap(bars: Bar[]): number[] {
  const out = nan(bars.length);
  let pv = 0, vol = 0;
  for (let i = 0; i < bars.length; i++) {
    const v = bars[i].tickVolume > 0 ? bars[i].tickVolume : 1;
    const tp = (bars[i].high + bars[i].low + bars[i].close) / 3;
    const newDay = i === 0 || Math.floor(bars[i].time / 86400) !== Math.floor(bars[i - 1].time / 86400);
    pv = (newDay ? 0 : pv) + tp * v;
    vol = (newDay ? 0 : vol) + v;
    out[i] = pv / vol;
  }
  return out;
}

/** ATR（単純平均）。距離を銘柄に関係なく比べるための物差し。 */
export function atr(bars: Bar[], period = 14): number[] {
  const tr = bars.map((b, i) => (i === 0 ? b.high - b.low : Math.max(b.high, bars[i - 1].close) - Math.min(b.low, bars[i - 1].close)));
  return sma(tr, period);
}

/** フラクタル（前後 2 本より高い/安い足）。確定は 2 本後なので、使う時は i+2 本目の終わりまで待つ。 */
export function fractals(bars: Bar[]) {
  const up: boolean[] = new Array(bars.length).fill(false), down: boolean[] = new Array(bars.length).fill(false);
  for (let i = 2; i < bars.length - 2; i++) {
    const h = bars[i].high, l = bars[i].low;
    up[i] = h > bars[i - 1].high && h > bars[i - 2].high && h >= bars[i + 1].high && h >= bars[i + 2].high;
    down[i] = l < bars[i - 1].low && l < bars[i - 2].low && l <= bars[i + 1].low && l <= bars[i + 2].low;
  }
  return { up, down };
}

/** キリ番の刻み（RoundNumbers.mq5 の PickSteps と同じ。細い/中/太）。 */
export function roundSteps(symbol: string, price: number): [number, number, number] {
  const s = symbol.toUpperCase();
  if (s.includes('BTC')) return price > 1_000_000 ? [100000, 500000, 1000000] : [1000, 5000, 10000];
  if (s.includes('XAU') || s.includes('GOLD')) return [10, 50, 100];
  if (s.includes('USTEC') || s.includes('NAS') || s.includes('NDX') || s.includes('NQ')) return [100, 500, 1000];
  if (s.includes('225') || s.includes('NIKKEI')) return [100, 500, 1000];
  if (s.includes('JPY') && price > 0 && price < 1000) return [0.5, 1, 5];
  if (price <= 0) return [0, 0, 0];
  const step = 10 ** (Math.floor(Math.log10(price)) - 2);
  return [step, step * 5, step * 10];
}
