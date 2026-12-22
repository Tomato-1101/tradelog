// MT5 の損益のダッシュボードの中継。Windows（apps/mt5/dashboard/cloud.py）が /push へ送り、開いている画面へ配る。
// - 画面は Windows で出している物と同じ dashboard.html。見るのにログインは要らない（2026-12-22 本人が選んだ）。住所は推測できない文字列にし、検索に載せない
// - 書き込めるのは Windows だけ。合言葉は Windows にしか無く、こちらが持つのはそのハッシュ（PUSH_HASH）
// - 最後の履歴を残すので、Windows が消えていても最後の成績は見られる。含み損益など「いまの値」は残さない
import { DurableObject } from 'cloudflare:workers';
import page from '../dashboard/dashboard.html';

const HEADERS = {
  'Cache-Control': 'no-store',
  'X-Robots-Tag': 'noindex, nofollow',
  'Referrer-Policy': 'no-referrer',
  'X-Content-Type-Options': 'nosniff',
  'Content-Security-Policy': "frame-ancestors 'none'",
};
const MAX_VIEWERS = 30;
const GONE_MS = 90_000; // 画面は 10 秒ごとに ping を送る。この間 1 度も無ければ、圏外などで消えた画面とみなす
const CHUNK = 500_000; // 1 行に入る大きさは 2MB まで。履歴が育っても入るよう、文字数で分けて置く

async function sha256(text) {
  const d = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    const reply = (body, status = 200, type = 'text/plain') => new Response(body, { status, headers: { ...HEADERS, 'Content-Type': `${type}; charset=utf-8` } });
    if (pathname === '/push' || pathname === '/live') {
      if (request.headers.get('Upgrade')?.toLowerCase() !== 'websocket') return reply('websocket only', 426);
      if (pathname === '/push') {
        const token = (request.headers.get('Authorization') || '').replace(/^Bearer /, '');
        if (!env.PUSH_HASH || (await sha256(token)) !== env.PUSH_HASH) return reply('forbidden', 403);
      }
      return env.FEED.getByName('main').fetch(request);
    }
    if (request.method !== 'GET' && request.method !== 'HEAD') return reply('method not allowed', 405);
    if (pathname === '/') return reply(page.replace('<html lang="ja">', '<html lang="ja" data-feed="ws">'), 200, 'text/html');
    if (pathname === '/robots.txt') return reply('User-agent: *\nDisallow: /\n');
    return reply('not found', 404);
  },
};

export class Feed extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec('CREATE TABLE IF NOT EXISTS history (i INTEGER PRIMARY KEY, at INTEGER NOT NULL, body TEXT NOT NULL)');
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('ping', 'pong')); // 休んだまま返事をする
  }

  open(tag, except) {
    return this.ctx.getWebSockets(tag).filter((ws) => ws !== except && ws.readyState === WebSocket.OPEN);
  }

  // 切れたと知らされないまま消えた画面を閉じる。閉じたら true
  sweep() {
    const old = Date.now() - GONE_MS;
    const gone = this.open('view').filter((ws) => Math.max(ws.deserializeAttachment(), this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? 0) < old);
    for (const ws of gone) ws.close(4001, 'gone');
    return gone.length > 0;
  }

  send(ws, text) {
    try { ws.send(text); } catch { /* 閉じかけの相手 */ }
  }

  // 見ている人がいる間だけ「いまの値」を送ってもらう
  tellWatch(except) {
    for (const ws of this.open('push')) this.send(ws, `watch ${this.open('view', except).length}`);
  }

  fetch(request) {
    const pushing = new URL(request.url).pathname === '/push';
    this.sweep();
    if (!pushing && this.open('view').length >= MAX_VIEWERS) return new Response('busy', { status: 503 });
    const [client, server] = Object.values(new WebSocketPair());
    if (pushing) for (const ws of this.open('push')) ws.close(4000, 'replaced');
    this.ctx.acceptWebSocket(server, [pushing ? 'push' : 'view']); // 用の無い間は休める受け方（無料枠を減らさない）
    if (!pushing) {
      server.serializeAttachment(Date.now());
      const rows = this.sql.exec('SELECT at, body FROM history ORDER BY i').toArray();
      if (rows.length) this.send(server, `history ${rows[0].at}\n${rows.map((r) => r.body).join('')}`);
    }
    this.tellWatch();
    return new Response(null, { status: 101, webSocket: client });
  }

  webSocketMessage(ws, message) {
    if (!this.ctx.getTags(ws).includes('push')) return ws.close(1008, 'read only'); // 見る側から来てよいのは ping だけ（ここには届かない）。連打で無料枠を使わせない
    if (typeof message !== 'string') return;
    if (message.startsWith('history\n')) {
      const body = message.slice(8), at = Date.now();
      this.ctx.storage.transactionSync(() => {
        this.sql.exec('DELETE FROM history');
        for (let i = 0; i * CHUNK < body.length; i++) this.sql.exec('INSERT INTO history (i, at, body) VALUES (?, ?, ?)', i, at, body.slice(i * CHUNK, (i + 1) * CHUNK));
      });
      message = `history ${at}\n${body}`;
    } else if (!message.startsWith('live\n')) return;
    if (this.sweep()) this.tellWatch();
    for (const v of this.open('view')) this.send(v, message);
  }

  webSocketClose(ws) {
    if (this.ctx.getTags(ws).includes('view')) this.tellWatch(ws);
  }

  webSocketError(ws) {
    this.webSocketClose(ws);
  }
}
