// Windows で動いている MT5 のダッシュボード（apps/mt5/dashboard）を、この Mac の同じ番号で開けるようにする SSH の転送。
// ダッシュボードは Windows の 127.0.0.1 だけで待っている（ほかの端末に見せないため）ので、/mt5 を開いた時に転送を張る。
// 接続先は scripts/win-lib.sh と同じ ~/.config/tradelog/win.conf から読む。
import { spawn, type ChildProcess } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const DASH_PORT = 8770;
export type TunnelStatus = { ok: true } | { ok: false; message: string };

/** KEY=VALUE の行だけ読む（# はコメント、値の $HOME と引用符は開く） */
export function parseWinConf(text: string, home: string): { host: string; user: string; key: string } | null {
  const v: Record<string, string> = {};
  for (const line of text.split('\n')) {
    const m = /^\s*(WIN_[A-Z]+)=("([^"]*)"|'([^']*)'|[^\s#]*)/.exec(line);
    if (m) v[m[1]] = (m[3] ?? m[4] ?? m[2]).replace(/\$\{?HOME\}?/g, home);
  }
  if (!v.WIN_HOST || !v.WIN_USER || v.WIN_HOST.startsWith('-') || v.WIN_USER.startsWith('-')) return null;
  return { host: v.WIN_HOST, user: v.WIN_USER, key: v.WIN_KEY || path.join(home, '.config/tradelog/ssh/win_ed25519') };
}

async function healthy(): Promise<boolean> {
  try {
    const r = await fetch(`http://127.0.0.1:${DASH_PORT}/healthz`, { cache: 'no-store', signal: AbortSignal.timeout(2000) });
    return r.ok && (await r.text()) === 'mt5-dashboard';
  } catch {
    return false;
  }
}

// 開発中の読み込み直しでも二重に張らないよう globalThis に置く
const g = globalThis as unknown as { __mt5Ssh?: ChildProcess; __mt5Wait?: Promise<TunnelStatus> };

async function open(): Promise<TunnelStatus> {
  if (await healthy()) return { ok: true };
  if (!g.__mt5Ssh) {
    const file = process.env.TRADELOG_WIN_CONF ?? path.join(/*turbopackIgnore: true*/ os.homedir(), '.config/tradelog/win.conf');
    const conf = fs.existsSync(/*turbopackIgnore: true*/ file) ? parseWinConf(fs.readFileSync(/*turbopackIgnore: true*/ file, 'utf8'), os.homedir()) : null;
    if (!conf) return { ok: false, message: `Windows の接続先が未設定です（${file}）` };
    const p = spawn(
      '/usr/bin/ssh',
      ['-N', '-L', `127.0.0.1:${DASH_PORT}:127.0.0.1:${DASH_PORT}`, '-i', conf.key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes',
        '-o', 'ExitOnForwardFailure=yes', '-o', 'ConnectTimeout=5', '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=3', `${conf.user}@${conf.host}`],
      { stdio: 'ignore' },
    );
    const gone = () => { if (g.__mt5Ssh === p) g.__mt5Ssh = undefined; };
    p.on('exit', gone);
    p.on('error', gone);
    g.__mt5Ssh = p;
  }
  for (let i = 0; i < 16 && g.__mt5Ssh; i++) {
    await new Promise((r) => setTimeout(r, 500));
    if (await healthy()) return { ok: true };
  }
  return { ok: false, message: g.__mt5Ssh ? 'Windows にはつながりましたが、ダッシュボードが動いていません' : 'Windows につながりません（電源・スリープ・Tailscale を確認）' };
}

/** 転送が生きていればそのまま、無ければ張る。同時に呼ばれても 1 本だけ */
export function ensureTunnel(): Promise<TunnelStatus> {
  g.__mt5Wait ??= open().finally(() => { g.__mt5Wait = undefined; });
  return g.__mt5Wait;
}
