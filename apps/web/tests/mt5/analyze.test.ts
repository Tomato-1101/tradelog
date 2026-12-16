import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
import { type Deal, analyzeDay, buildPositions, calmTags, loadDay } from '@/lib/mt5/analyze';
import { type Bar, parabolicSar, rci, roundSteps, sma, stochastic, vwap, williamsR } from '@/lib/mt5/indicators';

const deal = (o: Partial<Deal>): Deal => ({
  ticket: 't', order: 'o', timeMs: 0, type: 0, entry: 0, positionId: 'p', reason: 0, volume: 1, price: 100,
  commission: 0, swap: 0, profit: 0, fee: 0, symbol: 'XAUUSDm', comment: '', ...o,
});

describe('buildPositions', () => {
  it('position_id でまとめ、損益はブローカーの数字（profit+commission+swap+fee）を足すだけ', () => {
    const ps = buildPositions([
      deal({ ticket: '1', positionId: 'A', type: 0, entry: 0, volume: 0.02, price: 100, timeMs: 1000, commission: -1 }),
      deal({ ticket: '2', positionId: 'A', type: 1, entry: 1, volume: 0.01, price: 101, timeMs: 2000, profit: 10 }),
      deal({ ticket: '3', positionId: 'A', type: 1, entry: 1, volume: 0.01, price: 103, timeMs: 3000, profit: 30, swap: -2, fee: -0.5 }),
      deal({ ticket: '4', positionId: 'B', type: 1, entry: 0, volume: 0.01, price: 100, timeMs: 4000 }),
      deal({ ticket: '5', positionId: '0', type: 2, entry: 0, profit: 50000 }), // 入金は除く
      deal({ ticket: '6', positionId: 'C', type: 0, entry: 1, volume: 0.01, timeMs: 500, profit: 99 }), // 前の日に建てた物の決済
    ]);
    expect(ps.map((p) => p.id)).toEqual(['A', 'B']);
    const a = ps[0];
    expect(a.side).toBe('buy');
    expect(a.pnl).toBeCloseTo(36.5, 9);
    expect(a.closed).toBe(true);
    expect(a.exitPrice).toBeCloseTo(102, 9);
    expect(ps[1]).toMatchObject({ side: 'sell', closed: false, closeMs: null });
  });
});

describe('indicators', () => {
  const bars = (closes: number[]): Bar[] => closes.map((c, i) => ({ time: i * 60, open: c, high: c + 1, low: c - 1, close: c, tickVolume: 1, spread: 0 }));

  it('SMA', () => {
    expect(sma([1, 2, 3, 4], 2).slice(1)).toEqual([1.5, 2.5, 3.5]);
  });
  it('RCI: 上がり続けると +100、下がり続けると -100、同値は平均順位', () => {
    expect(rci([1, 2, 3, 4, 5], 5)[4]).toBeCloseTo(100, 9);
    expect(rci([5, 4, 3, 2, 1], 5)[4]).toBeCloseTo(-100, 9);
    // 手計算: 古い順 [1,3,2]。最新(a=0)=2 は 2 位、a=1 の 3 は 1 位、a=2 の 1 は 3 位 → d = 1-2, 2-1, 3-3 → Σd²=2 → (1-12/24)*100=50
    expect(rci([1, 3, 2], 3)[2]).toBeCloseTo(50, 9);
  });
  it('%R とストキャス: 高値で引けると %R=0・%K=100', () => {
    const b = bars([1, 2, 3, 4, 5, 6, 7, 8]).map((x) => ({ ...x, high: x.close, low: x.close - 0.5 }));
    expect(williamsR(b, 5)[7]).toBeCloseTo(0, 9);
    expect(stochastic(b, 5, 3, 3).k[7]).toBeCloseTo(100, 9);
  });
  it('VWAP はサーバーの日付が変わるとやり直す', () => {
    const b: Bar[] = [
      { time: 86400 - 60, open: 10, high: 10, low: 10, close: 10, tickVolume: 1, spread: 0 },
      { time: 86400, open: 20, high: 20, low: 20, close: 20, tickVolume: 3, spread: 0 },
      { time: 86460, open: 40, high: 40, low: 40, close: 40, tickVolume: 1, spread: 0 },
    ];
    expect(vwap(b)).toEqual([10, 20, 25]);
  });
  it('SAR: 上げ続けると下、急落すると上に返る', () => {
    const up = bars([10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]);
    const crash = bars([10, 9]).map((x, k) => ({ ...x, time: 1000 + k }));
    const r = parabolicSar([...up, ...crash]);
    expect(r.trend[10]).toBe(1);
    expect(r.sar[10]).toBeLessThan(up[10].low);
    expect(r.trend[11]).toBe(-1); // 急落した足が確定した所で返る
    // 作りかけの足（最後）では返らない（MT5 と同じ）
    expect(parabolicSar([...up, crash[0]]).trend[11]).toBe(1);
  });
  it('キリ番の刻みは RoundNumbers.mq5 と同じ', () => {
    expect(roundSteps('XAUUSDm', 3700)).toEqual([10, 50, 100]);
    expect(roundSteps('USTECm', 26000)).toEqual([100, 500, 1000]);
    expect(roundSteps('USDJPYm', 155)).toEqual([0.5, 1, 5]);
  });
});

// 実データでの照合（data/ は git に入らないので、手元にある時だけ）。
// 正解値: 12/14 の取引日に建てた全ポジションの、MT5 の約定の損益の合計 -16,600 円（391 約定・195 ポジション。
// 12/15 0 時台の書き出し直し。deals.csv から別の計算で数えた値）。
const DAY = path.resolve(__dirname, '../../../../data/mt5/2026-12-14');
describe.skipIf(!fs.existsSync(path.join(DAY, 'done.json')))('MT5 実データ 2026-12-14', () => {
  it('ポジション数と損益の合計が MT5 の約定と一致する', () => {
    const ts = analyzeDay(loadDay(DAY));
    // 12/14 の取引日（日本時間 07:00 まで）の途中で書き出し直すと回数が増えるので、決まった数ではなく約定との一致で見る
    expect(ts.length).toBeGreaterThanOrEqual(195);
    const d = loadDay(DAY);
    const ids = new Set(ts.map((t) => t.id));
    const fromDeals = d.deals.filter((x) => ids.has(x.positionId) && (x.type === 0 || x.type === 1))
      .reduce((s, x) => s + x.profit + x.commission + x.swap + x.fee, 0);
    expect(Math.round(ts.reduce((s, t) => s + t.pnl, 0))).toBe(Math.round(fromDeals));
    const big = ts.reduce((a, b) => (a.pnl < b.pnl ? a : b));
    expect(big).toMatchObject({ id: '1572842501', symbol: 'USTECm', volume: 3, pnl: -9539 });
    expect(ts.filter((t) => t.ctx).length).toBe(ts.length);
    expect(ts.every((t) => t.ctx!.er20 >= 0 && t.ctx!.er20 <= 1)).toBe(true);
  });
});

describe('入りの理由（EntryReason の CSV）', () => {
  it('ポジション ID で付き、同じポジションを押し直したら後の方が勝つ。押していない物は null', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mt5-why-'));
    fs.writeFileSync(path.join(dir, 'account.json'), JSON.stringify({ range_server: ['2026-12-14T00:00:00', '2026-12-15T00:00:00'] }));
    fs.writeFileSync(path.join(dir, 'symbols.json'), '{}');
    const H = 'ticket,order,time_msc,type,entry,position_id,reason,volume,price,commission,swap,profit,fee,symbol,comment';
    const t0 = Date.parse('2026-12-14T14:31:12Z');
    fs.writeFileSync(path.join(dir, 'deals.csv'), [H,
      `1,1,${t0},0,0,100,0,0.05,26417,0,0,0,0,USTECm,`, `2,2,${t0 + 16000},1,1,100,0,0.05,26453,0,0,290,0,USTECm,`,
      `3,3,${t0 + 60000},1,0,200,0,0.05,26500,0,0,0,0,USTECm,`, `4,4,${t0 + 70000},0,1,200,0,0.05,26490,0,0,50,0,USTECm,`].join('\n'));
    fs.writeFileSync(path.join(dir, 'entry_reasons.csv'), ['position_id,deal_time_msc,symbol,reason,tagged_at',
      `100,${t0},USTECm,なんとなく,2026.12.14 14:31:20`, `100,${t0},USTECm,押し目・戻り,2026.12.14 14:31:25`].join('\n'));
    const ts = analyzeDay(loadDay(dir));
    expect(ts.map((t) => [t.id, t.why])).toEqual([['100', '押し目・戻り'], ['200', null]]);
  });

  it('ボタンに無い理由（自由に書く窓の文）はボタンの理由を上書きせず notes に入る。入りが無い時のメモも読む', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mt5-note-'));
    fs.writeFileSync(path.join(dir, 'account.json'), JSON.stringify({ range_server: ['2026-12-14T00:00:00', '2026-12-15T00:00:00'] }));
    fs.writeFileSync(path.join(dir, 'symbols.json'), '{}');
    const H = 'ticket,order,time_msc,type,entry,position_id,reason,volume,price,commission,swap,profit,fee,symbol,comment';
    const t0 = Date.parse('2026-12-14T14:31:12Z');
    fs.writeFileSync(path.join(dir, 'deals.csv'), [H,
      `1,1,${t0},0,0,100,0,0.05,26417,0,0,0,0,USTECm,`, `2,2,${t0 + 16000},1,1,100,0,0.05,26453,0,0,290,0,USTECm,`,
      `3,3,${t0 + 60000},1,0,200,0,0.05,26500,0,0,0,0,USTECm,`, `4,4,${t0 + 70000},0,1,200,0,0.05,26490,0,0,50,0,USTECm,`].join('\n'));
    fs.writeFileSync(path.join(dir, 'entry_reasons.csv'), ['position_id,deal_time_msc,symbol,reason,tagged_at',
      `100,${t0},USTECm,キリ番で反発,2026.12.14 14:31:20`, `100,${t0},USTECm,前日安値まで来たのでナンピン覚悟で入った,2026.12.14 14:31:40`,
      `200,${t0 + 60000},USTECm,勢いで,2026.12.14 14:32:20`].join('\n'));
    fs.writeFileSync(path.join(dir, 'entry_notes.csv'), ['noted_at,noted_at_jst,symbol,text',
      '2026.12.14 15:35:28,2026.12.15 00:35:28,USTECm,欲張って下がった'].join('\n'));
    const d = loadDay(dir);
    const ts = analyzeDay(d);
    expect(ts.map((t) => [t.id, t.why, t.notes])).toEqual([
      ['100', 'キリ番で反発', ['前日安値まで来たのでナンピン覚悟で入った']], ['200', null, ['勢いで']]]);
    expect(d.memos).toEqual([{ at: '2026.12.14 15:35:28', atJst: '2026.12.15 00:35:28', symbol: 'USTECm', text: '欲張って下がった' }]);
  });
});

describe('calmTags（TodayStats の警告と同じ数え方）', () => {
  it('連敗は入る前に閉じた物だけ・0 円は飛ばす。持っていた物の結果と直近 10 回', () => {
    const t = (o: number, c: number, pnl: number) => ({ openMs: o, closeMs: c, pnl });
    const ts = [t(0, 10, -1), t(20, 30, 0), t(40, 50, -1), t(60, 100, -5), t(70, 80, 3), t(110, 120, 1)];
    expect(calmTags(ts)).toEqual([
      { streak: 0, hold: 'none', recentLow: null },
      { streak: 1, hold: 'none', recentLow: null },
      { streak: 1, hold: 'none', recentLow: null },
      { streak: 2, hold: 'none', recentLow: null },
      { streak: 2, hold: 'loser', recentLow: null },   // 60〜100 の負けを持ったまま
      { streak: 1, hold: 'none', recentLow: null },    // 80 の勝ち → 100 の負けで 1 連敗
    ]);
    const many = Array.from({ length: 11 }, (_, i) => t(i * 10, i * 10 + 5, i < 6 ? -1 : 1));
    expect(calmTags(many)[10].recentLow).toBe(true);   // 前の 10 回は 4 勝 6 敗
  });
});
