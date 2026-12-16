// MT5 スキャルピングの 1 日の復習の材料を作る（文章の復習は、この出力を読んで Claude が書く）。
// 使い方: npm run mt5:review -- [取引日 YYYY-MM-DD ...]（既定は今の取引日。日本時間 07:00 区切り）
// 先に scripts/mt5.sh export <取引日> で data/mt5/<取引日>/ を作っておく。
// 出力: data/mt5/<取引日>/review-data.md（集計）と trades.jsonl（1 ポジション 1 行）。どちらも data/ の下なので git に入らない。

import fs from 'node:fs';
import path from 'node:path';
import {
  type CalmTag, type Trade, OSC, calmTags, OSC_LABEL, REASON_LABEL, analyzeDay, group, jst, jstHour, loadDay,
} from '@/lib/mt5/analyze';

const ROOT = path.resolve(__dirname, '../../..');
const yen = (v: number) => `${v >= 0 ? '+' : ''}${Math.round(v).toLocaleString('ja-JP')}円`;
const pct = (v: number) => (Number.isFinite(v) ? `${Math.round(v * 100)}%` : '-');
const f2 = (v: number | null | undefined) => (v == null || !Number.isFinite(v) ? '-' : v.toFixed(2));

function currentDay(): string {
  const t = new Date(Date.now() + 9 * 3600_000 - 7 * 3600_000);
  return t.toISOString().slice(0, 10);
}

function row(label: string, ts: Trade[]): string {
  const g = group(ts);
  return `| ${label} | ${g.n} | ${pct(g.winRate)} | ${yen(g.pnl)} | ${g.n ? yen(g.avg) : '-'} |`;
}
const HEAD = '| 区分 | 回数 | 勝率 | 損益 | 1回平均 |\n|---|---:|---:|---:|---:|';

function split(title: string, ts: Trade[], pred: (t: Trade) => boolean | null, yes: string, no: string): string {
  const has = ts.filter((t) => pred(t) !== null);
  return `### ${title}\n${HEAD}\n${row(yes, has.filter((t) => pred(t) === true))}\n${row(no, has.filter((t) => pred(t) === false))}\n`;
}

function review(day: string): void {
  const dir = path.join(ROOT, 'data/mt5', day);
  if (!fs.existsSync(path.join(dir, 'done.json'))) throw new Error(`${dir} が無い（scripts/mt5.sh export ${day} を先に）`);
  const d = loadDay(dir);
  const trades = analyzeDay(d);
  const closed = trades.filter((t) => t.closed);
  const out: string[] = [];
  const g = group(closed);
  const wins = closed.filter((t) => t.pnl > 0), losses = closed.filter((t) => t.pnl <= 0);
  const sumW = wins.reduce((s, t) => s + t.pnl, 0), sumL = losses.reduce((s, t) => s + t.pnl, 0);
  let eq = 0, peak = 0, dd = 0, ddAt = 0;
  for (const t of closed.slice().sort((a, b) => (a.closeMs ?? 0) - (b.closeMs ?? 0))) {
    eq += t.pnl; peak = Math.max(peak, eq);
    if (peak - eq > dd) { dd = peak - eq; ddAt = t.closeMs ?? 0; }
  }
  out.push(`# MT5 復習データ ${day}（日本時間 07:00〜翌 07:00）\n`);
  out.push(`- 口座 ${d.account.currency}・サーバー時刻のずれ ${d.account.server_offset_sec} 秒`);
  out.push(`- 決済済み ${closed.length} 回（未決済 ${trades.length - closed.length}）・勝ち ${wins.length} / 負け ${losses.length}・勝率 ${pct(g.winRate)}`);
  out.push(`- 損益 ${yen(g.pnl)}（勝ちの合計 ${yen(sumW)}・負けの合計 ${yen(sumL)}・PF ${f2(sumW / -sumL)}）`);
  out.push(`- 平均の勝ち ${yen(wins.length ? sumW / wins.length : 0)}・平均の負け ${yen(losses.length ? sumL / losses.length : 0)}`);
  out.push(`- 1 日の中の最大の落ち込み ${yen(-dd)}（${ddAt ? jst(ddAt) : '-'} 時点）\n`);

  // 損益の流れ（30 分ごと）
  out.push('## 時間帯ごと（入った時刻・日本時間）\n' + HEAD);
  const hours = [...new Set(closed.map((t) => jstHour(t.openMs)))].sort((a, b) => ((a + 17) % 24) - ((b + 17) % 24));
  for (const h of hours) out.push(row(`${h}時台`, closed.filter((t) => jstHour(t.openMs) === h)));
  out.push('\n## 銘柄・方向\n' + HEAD);
  for (const s of [...new Set(closed.map((t) => t.symbol))]) {
    out.push(row(`${s} 買い`, closed.filter((t) => t.symbol === s && t.side === 'buy')));
    out.push(row(`${s} 売り`, closed.filter((t) => t.symbol === s && t.side === 'sell')));
  }
  out.push('\n## 持った時間\n' + HEAD);
  const hb: [string, number, number][] = [['〜15秒', 0, 15], ['15〜60秒', 15, 60], ['1〜3分', 60, 180], ['3〜10分', 180, 600], ['10分〜', 600, 1e9]];
  for (const [l, a, b] of hb) out.push(row(l, closed.filter((t) => t.ex && t.ex.holdSec >= a && t.ex.holdSec < b)));

  // 連敗・負けの直後の入り直し・回数の詰まり
  out.push('\n## 入り方の癖\n');
  const byOpen = closed.slice().sort((a, b) => a.openMs - b.openMs);
  let streak = 0, maxStreak = 0, streakEnd = 0;
  for (const t of byOpen) { streak = t.pnl <= 0 ? streak + 1 : 0; if (streak > maxStreak) { maxStreak = streak; streakEnd = t.openMs; } }
  out.push(`- 最長の連敗 ${maxStreak} 回（${streakEnd ? jst(streakEnd) : '-'} まで）`);
  // 同じ銘柄・同じ方向を 5 秒以内に続けて建てた物は 1 回の判断として数え直す（分けて建てる癖があるため）
  const decisions: Trade[][] = [];
  for (const t of byOpen) {
    const last = decisions.find((g) => g[0].symbol === t.symbol && g[0].side === t.side && t.openMs - g[g.length - 1].openMs <= 5000);
    if (last) last.push(t); else decisions.push([t]);
  }
  const multi = decisions.filter((g) => g.length > 1);
  const dWins = decisions.filter((g) => g.reduce((s, t) => s + t.pnl, 0) > 0).length;
  out.push(`- 判断の回数（5 秒以内に同じ銘柄・同じ方向を続けて建てた物を 1 回と数える）: ${decisions.length} 回・勝率 ${pct(dWins / decisions.length)}。分けて建てた ${multi.length} 回の損益 ${yen(multi.flat().reduce((s, t) => s + t.pnl, 0))}（最大 ${Math.max(0, ...multi.map((g) => g.length))} 本）`);
  const quickAfterLoss = byOpen.filter((t, i) => {
    const prev = byOpen.slice(0, i).filter((p) => p.closeMs != null && p.closeMs <= t.openMs).pop();
    return prev && prev.pnl < 0 && t.openMs - (prev.closeMs as number) < 60_000;
  });
  out.push(`- 負けて 60 秒以内の入り直し: ${row('', quickAfterLoss).split('|').slice(2, 6).map((s) => s.trim()).join(' / ')}（回数/勝率/損益/平均）`);
  const afterBigLoss = byOpen.filter((t, i) => {
    const prev = byOpen.slice(0, i).filter((p) => p.closeMs != null && p.closeMs <= t.openMs && t.openMs - (p.closeMs as number) < 300_000);
    return prev.some((p) => p.pnl < sumL / Math.max(losses.length, 1) * 2);
  });
  out.push(`- 大きな負け（平均の負けの 2 倍超）の後 5 分以内: ${afterBigLoss.length} 回 ${yen(afterBigLoss.reduce((s, t) => s + t.pnl, 0))}`);
  const ten = new Map<number, Trade[]>();
  for (const t of byOpen) { const k = Math.floor(t.openMs / 600_000); ten.set(k, [...(ten.get(k) ?? []), t]); }
  const busy = [...ten.entries()].sort((a, b) => b[1].length - a[1].length).slice(0, 5);
  out.push('- 10 分あたりの回数が多かった所: ' + busy.map(([k, ts]) => `${jst(k * 600_000).slice(0, 5)}〜 ${ts.length}回 ${yen(ts.reduce((s, t) => s + t.pnl, 0))}`).join('、'));
  const overlap = byOpen.filter((t) => byOpen.some((o) => o !== t && o.openMs < t.openMs && (o.closeMs ?? Infinity) > t.openMs));
  out.push(`- 他のポジションを持ったまま入った: ${overlap.length} 回 ${yen(overlap.reduce((s, t) => s + t.pnl, 0))}`);
  const lots = [...new Set(closed.map((t) => `${t.symbol} ${t.volume}`))];
  out.push('- ロット: ' + lots.map((l) => { const ts = closed.filter((t) => `${t.symbol} ${t.volume}` === l); return `${l}（${ts.length}回 ${yen(ts.reduce((s, t) => s + t.pnl, 0))}）`; }).join('、'));
  const reasons = [...new Set(closed.map((t) => t.closeReason ?? -1))];
  out.push('- 決済の仕方: ' + reasons.map((r) => { const ts = closed.filter((t) => (t.closeReason ?? -1) === r); return `${REASON_LABEL[r] ?? r} ${ts.length}回 ${yen(ts.reduce((s, t) => s + t.pnl, 0))}`; }).join('、'));

  // 入りの理由（MT5 の EntryReason で押した物）
  const whyOf = (t: Trade) => t.why ?? (t.notes.length ? '（ボタン無し・文だけ書いた）' : '（押していない・書いていない）');
  const whys = [...new Set(closed.map(whyOf))];
  out.push(`\n## 入りの理由（入った直後に MT5 のボタンで押した物）\n${HEAD}`);
  for (const w of whys) out.push(row(w, closed.filter((t) => whyOf(t) === w)));
  const noted = closed.filter((t) => t.notes.length);
  if (noted.length) {
    out.push(`\n## 自由に書いた理由（「自由に書く」窓。${noted.length} 回）\n\n| 入った時刻 | 銘柄 | 売買 | ボタン | 損益 | 書いた文 |\n|---|---|---|---|---:|---|`);
    for (const t of noted) out.push(`| ${jst(t.openMs)} | ${t.symbol} | ${t.side === 'buy' ? '買い' : '売り'} | ${t.why ?? '-'} | ${yen(t.pnl)} | ${t.notes.join(' / ').replace(/\|/g, '｜')} |`);
  }
  if (d.memos.length) {
    out.push(`\n## 入りが無い時のメモ（${d.memos.length} 件）\n`);
    for (const m of d.memos) out.push(`- ${m.atJst.slice(11, 16)} ${m.symbol}: ${m.text}`);
  }

  // 手法の決まりごと
  const c = closed.filter((t) => t.ctx);
  out.push('\n## 手法の決まりを守れたか（入った瞬間の 1 分足。作りかけの足を含む）\n');
  out.push(split('パラボリック SAR の向きと同じ方向か（1 分足）', c, (t) => t.ctx!.sarAligned, '同じ（守った）', '逆（破った）'));
  out.push(split('5 分足の SAR と同じ方向か', c, (t) => t.ctx!.m5SarAligned, '同じ', '逆'));
  out.push(split('15 分足の SAR と同じ方向か', c, (t) => t.ctx!.m15SarAligned, '同じ', '逆'));
  out.push(`### オシレーター 4 本（${OSC.map((k) => OSC_LABEL[k]).join('・')}）のうち、直近 3 本で入った方向へ傾いていた数\n${HEAD}`);
  for (let k = 4; k >= 0; k--) out.push(row(`${k} 本`, c.filter((t) => t.ctx!.oscAlignedCount === k)));
  out.push('');
  out.push(split('入る前 6 本以内にオシレーターが端（買いなら売られすぎ）にいたか', c, (t) => t.ctx!.fromExtreme, 'いた（端から戻り）', 'いない'));
  out.push(split('線（VWAP・MA・BB・キリ番）に触れて、跳ね返す側で入ったか', c, (t) => t.ctx!.touchReversal.length > 0, '触れて反発側', 'それ以外'));
  out.push(split('前の高値・安値を入った方向へ抜けた直後か', c, (t) => t.ctx!.priorBreak != null, '抜けた直後', 'それ以外'));
  out.push(split('前の高値・安値の近く（0.3ATR 以内）で止まって戻した所か', c, (t) => t.ctx!.priorBounce != null, '攻防で反発', 'それ以外'));
  out.push(split('MA200 の入った方向の側にいたか（買いなら上）', c, (t) => t.ctx!.aboveMa200, 'MA200 の順方向', '逆側'));
  out.push(split('MA20 が入った方向へ傾いていたか', c, (t) => Math.sign(t.ctx!.ma20Slope) === (t.side === 'buy' ? 1 : -1), '傾きと同じ', '逆'));
  out.push('### 直前 20 本の一方向度（MT5 の MarketGauge の色）と入った向き\n一方向度＝20 本で進んだ幅÷通った道のり。0.30 未満＝もみ合い（緑）、0.45 以上＝一方向（赤）。\n' + HEAD);
  for (const [name, chase] of [['逆張り', false], ['追いかけ', true]] as const)
    for (const [lab, lo, hi] of [['もみ合い', 0, 0.3], ['間', 0.3, 0.45], ['一方向', 0.45, 2]] as const)
      out.push(row(`${lab}で${name}`, c.filter((t) => t.ctx!.er20Chase === chase && t.ctx!.er20 >= lo && t.ctx!.er20 < hi)));
  out.push('');
  // 落ち着きの警告の見直し用（本人の方針: 警告の決まりは日が増えるたびに見直して変える）
  const prevDays = fs.readdirSync(path.join(ROOT, 'data/mt5')).filter((d) => /^\d{4}-\d{2}-\d{2}$/.test(d) && d < day)
    .map((d) => path.join(ROOT, 'data/mt5', d, 'trades.jsonl')).filter((f) => fs.existsSync(f));
  const past = prevDays.map((f) => fs.readFileSync(f, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l) as Trade).filter((t) => t.closed));
  out.push(`### 落ち着きの警告（MT5 の TodayStats）の見直し用\n入った時点の状態ごと。左が今日、右が ${prevDays.length + 1} 日分の合計（日ごとに数えて足した）。警告の線（黄 3 連敗・赤 5 連敗・含み損への追加）を変えるかの材料。\n`);
  out.push('| 区分 | 今日 回数 | 勝率 | 損益 | 合計 回数 | 勝率 | 損益 |\n|---|---:|---:|---:|---:|---:|---:|');
  const tagged = [closed, ...past].map((ts) => { const tags = calmTags(ts); return ts.map((t, i) => ({ t, k: tags[i] })); });
  const calmRow = (label: string, f: (k: CalmTag) => boolean) => {
    const a = group(tagged[0].filter((x) => f(x.k)).map((x) => x.t)), b = group(tagged.flat().filter((x) => f(x.k)).map((x) => x.t));
    return `| ${label} | ${a.n} | ${pct(a.winRate)} | ${yen(a.pnl)} | ${b.n} | ${pct(b.winRate)} | ${yen(b.pnl)} |`;
  };
  for (const [l, lo, hi] of [['0 連敗', 0, 0], ['1 連敗', 1, 1], ['2 連敗', 2, 2], ['3〜4 連敗（黄）', 3, 4], ['5 連敗以上（赤）', 5, 999]] as const)
    out.push(calmRow(`入る時点で ${l}`, (k) => k.streak >= lo && k.streak <= hi));
  out.push(calmRow('負けで終わるポジションを持ったまま（赤）', (k) => k.hold === 'loser'));
  out.push(calmRow('勝ちで終わるポジションを持ったまま', (k) => k.hold === 'winner'));
  out.push(calmRow('何も持たずに', (k) => k.hold === 'none'));
  out.push(calmRow('直近 10 回で勝ちが半分未満（黄）', (k) => k.recentLow === true));
  out.push(calmRow('直近 10 回で勝ちが半分以上', (k) => k.recentLow === false));
  out.push('');
  out.push(`### 触れていた線ごと（反発側で入った物）\n${HEAD}`);
  const lines = [...new Set(c.flatMap((t) => t.ctx!.touchReversal))];
  for (const l of lines) out.push(row(l, c.filter((t) => t.ctx!.touchReversal.includes(l))));
  out.push(`\n### BB の中の位置（買いは下限=0、売りは上限=0 に揃えた）\n${HEAD}`);
  const bbAdj = (t: Trade) => (t.side === 'buy' ? t.ctx!.bbPos : 1 - t.ctx!.bbPos);
  for (const [l, a, b] of [['外側（<0）', -9, 0], ['0〜0.3', 0, 0.3], ['0.3〜0.7', 0.3, 0.7], ['0.7〜1', 0.7, 1], ['反対の外（>1）', 1, 9]] as const)
    out.push(row(l, c.filter((t) => bbAdj(t) >= a && bbAdj(t) < b)));
  out.push(`\n### 入った方向の先にある前の高値・安値までの距離（ATR 倍。近いほど頭を抑えられやすい）\n${HEAD}`);
  const room = (t: Trade) => { const x = t.side === 'buy' ? t.ctx!.priorLevels.above : t.ctx!.priorLevels.below; return x ? Math.abs(x.distAtr) : Infinity; };
  for (const [l, a, b] of [['0.5ATR 未満', 0, 0.5], ['0.5〜1.5', 0.5, 1.5], ['1.5〜', 1.5, Infinity]] as const)
    out.push(row(l, c.filter((t) => room(t) >= a && room(t) < b)));

  // 各オシレーター単体
  out.push(`\n### オシレーターごと（入った方向へ傾いていたか）\n| 指標 | 傾き同じ 回数 | 勝率 | 損益 | 逆 回数 | 勝率 | 損益 |\n|---|---:|---:|---:|---:|---:|---:|`);
  for (const k of OSC) {
    const a = group(c.filter((t) => t.ctx!.osc[k].aligned)), b = group(c.filter((t) => !t.ctx!.osc[k].aligned));
    out.push(`| ${OSC_LABEL[k]} | ${a.n} | ${pct(a.winRate)} | ${yen(a.pnl)} | ${b.n} | ${pct(b.winRate)} | ${yen(b.pnl)} |`);
  }
  // 4 本が同じ動きをしているか（傾きの向きの一致率）
  out.push('\n### オシレーター同士の傾きの向きの一致率（高いほど同じ情報）');
  for (let i = 0; i < OSC.length; i++) for (let j = i + 1; j < OSC.length; j++) {
    const same = c.filter((t) => Math.sign(t.ctx!.osc[OSC[i]].slope3) === Math.sign(t.ctx!.osc[OSC[j]].slope3)).length;
    out.push(`- ${OSC_LABEL[OSC[i]]} と ${OSC_LABEL[OSC[j]]}: ${pct(same / c.length)}`);
  }

  // 入ってからの値動き
  const e = closed.filter((t) => t.ex);
  const avg = (xs: number[]) => (xs.length ? xs.reduce((s, v) => s + v, 0) / xs.length : NaN);
  out.push('\n## 入ってからの値動き（ティック）\n');
  out.push(`- 勝ちトレード: 平均で逆行 ${yen(avg(e.filter((t) => t.pnl > 0).map((t) => t.ex!.maeJpy)))}・最大の含み益 ${yen(avg(e.filter((t) => t.pnl > 0).map((t) => t.ex!.mfeJpy)))}・含み益から削った分 ${yen(-avg(e.filter((t) => t.pnl > 0).map((t) => t.ex!.givebackJpy)))}`);
  out.push(`- 負けトレード: 平均で逆行 ${yen(avg(e.filter((t) => t.pnl <= 0).map((t) => t.ex!.maeJpy)))}・最大の含み益 ${yen(avg(e.filter((t) => t.pnl <= 0).map((t) => t.ex!.mfeJpy)))}`);
  const greenToRed = e.filter((t) => t.pnl < 0 && t.ex!.mfeJpy >= Math.abs(t.pnl));
  out.push(`- 一度は負け額以上の含み益があったのに負けた: ${greenToRed.length} 回 ${yen(greenToRed.reduce((s, t) => s + t.pnl, 0))}（取り逃がした含み益 ${yen(greenToRed.reduce((s, t) => s + t.ex!.mfeJpy, 0))}）`);
  const neverGreen = e.filter((t) => t.pnl < 0 && t.ex!.mfeJpy <= 0.1 * Math.abs(t.pnl));
  out.push(`- 入った直後からほぼ一度も含み益にならずに負けた: ${neverGreen.length} 回 ${yen(neverGreen.reduce((s, t) => s + t.pnl, 0))}`);
  const earlyCut = e.filter((t) => t.pnl > 0 && t.ex!.after5mFavorJpy > 2 * t.pnl);
  out.push(`- 利確の後 5 分で、取った分の 2 倍以上さらに伸びた: ${earlyCut.length} 回（取れた分 ${yen(earlyCut.reduce((s, t) => s + t.pnl, 0))}・その後の伸び ${yen(earlyCut.reduce((s, t) => s + t.ex!.after5mFavorJpy, 0))}）`);
  const lateCut = e.filter((t) => t.pnl < 0 && t.ex!.maeJpy < 1.5 * t.pnl);
  out.push(`- 決済より 1.5 倍以上深くまで耐えた負け: ${lateCut.length} 回 ${yen(lateCut.reduce((s, t) => s + t.pnl, 0))}`);
  const spr = c.filter((t) => t.ctx!.spread != null && t.ex);
  out.push(`- 入った時のスプレッドは ATR の平均 ${pct(avg(spr.map((t) => t.ctx!.spread! / t.ctx!.atr)))}`);

  // 大きな負け
  out.push('\n## 大きな負け 12 件\n| 時刻 | 銘柄 | 方向 | 損益 | 持った秒 | 逆行 | 含み益の最大 | SAR | 5分SAR | オシ揃い | 触れた線（反発側） | 先の壁 | 前の高安 |\n|---|---|---|---:|---:|---:|---:|---|---|---:|---|---|---|');
  for (const t of closed.slice().sort((a, b) => a.pnl - b.pnl).slice(0, 12)) {
    const x = t.ctx;
    const wall = x ? (t.side === 'buy' ? x.priorLevels.above : x.priorLevels.below) : null;
    out.push(`| ${jst(t.openMs)} | ${t.symbol} | ${t.side === 'buy' ? '買' : '売'} | ${yen(t.pnl)} | ${Math.round(t.ex?.holdSec ?? 0)} | ${yen(t.ex?.maeJpy ?? 0)} | ${yen(t.ex?.mfeJpy ?? 0)} | ${x ? (x.sarAligned ? '順' : '逆') : '-'} | ${x?.m5SarAligned == null ? '-' : x.m5SarAligned ? '順' : '逆'} | ${x?.oscAlignedCount ?? '-'} | ${x?.touchReversal.join('・') || '-'} | ${wall ? `${wall.name} ${f2(Math.abs(wall.distAtr))}ATR` : '-'} | ${x?.priorBreak ? '抜け:' + x.priorBreak : x?.priorBounce ? '反発:' + x.priorBounce : '-'} |`);
  }
  out.push('\n## 大きな勝ち 8 件\n| 時刻 | 銘柄 | 方向 | 損益 | 持った秒 | 含み益の最大 | SAR | オシ揃い | 触れた線（反発側） | 前の高安 |\n|---|---|---|---:|---:|---:|---|---:|---|---|');
  for (const t of closed.slice().sort((a, b) => b.pnl - a.pnl).slice(0, 8)) {
    const x = t.ctx;
    out.push(`| ${jst(t.openMs)} | ${t.symbol} | ${t.side === 'buy' ? '買' : '売'} | ${yen(t.pnl)} | ${Math.round(t.ex?.holdSec ?? 0)} | ${yen(t.ex?.mfeJpy ?? 0)} | ${x ? (x.sarAligned ? '順' : '逆') : '-'} | ${x?.oscAlignedCount ?? '-'} | ${x?.touchReversal.join('・') || '-'} | ${x?.priorBreak ? '抜け:' + x.priorBreak : x?.priorBounce ? '反発:' + x.priorBounce : '-'} |`);
  }

  fs.writeFileSync(path.join(dir, 'review-data.md'), out.join('\n') + '\n');
  fs.writeFileSync(path.join(dir, 'trades.jsonl'), trades.map((t) => JSON.stringify({ ...t, deals: t.deals.map((x) => x.ticket) })).join('\n') + '\n');
  console.log(`[mt5:review] ${day}: ${closed.length} 回 ${yen(g.pnl)} → ${path.relative(ROOT, path.join(dir, 'review-data.md'))}`);
}

const days = process.argv.slice(2).filter((a) => /^\d{4}-\d{2}-\d{2}$/.test(a));
for (const day of days.length ? days : [currentDay()]) review(day);
