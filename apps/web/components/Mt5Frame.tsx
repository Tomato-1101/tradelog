'use client';
// Windows への転送を保ちながらダッシュボードを出す。中の画面が動き出したら触らない（切れた時の表示も張り直しも中の画面がやる）。
// 読み込みの途中で転送が切れて動き出さなかった時だけ、次につながった時に読み直す。
import { useEffect, useRef, useState } from 'react';
import type { TunnelStatus } from '@/lib/mt5/tunnel';

export default function Mt5Frame({ src }: { src: string }) {
  const [load, setLoad] = useState(0); // 0 はまだ出していない。増やすと読み直す
  const started = useRef(false);
  const [message, setMessage] = useState('Windows につないでいます');
  useEffect(() => {
    started.current = false;
    const onMessage = (e: MessageEvent) => {
      if (e.origin === new URL(src).origin && e.data === 'mt5-ready') started.current = true;
    };
    window.addEventListener('message', onMessage);
    let stop = false;
    let timer: ReturnType<typeof setTimeout>;
    const check = async () => {
      let s: TunnelStatus;
      try {
        s = await (await fetch('/mt5/tunnel', { cache: 'no-store' })).json();
      } catch {
        s = { ok: false, message: 'tradelog の web につながりません' };
      }
      if (stop) return;
      if (s.ok && !started.current) setLoad((n) => n + 1);
      if (!s.ok) {
        setMessage(s.message);
        if (!started.current) setLoad(0); // 動き出す前に切れたら、ブラウザのエラー画面ではなく案内を出す
      }
      timer = setTimeout(check, 10_000);
    };
    void check();
    return () => {
      stop = true;
      window.removeEventListener('message', onMessage);
      clearTimeout(timer);
    };
  }, [src]);
  return load ? <iframe key={load} className="mt5-frame" src={src} title="MT5 の損益" /> : <div className="empty">{message}</div>;
}
