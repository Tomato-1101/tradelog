'use client';
// Windows への転送を保ちながらダッシュボードを出す。一度出したら消さない（切れた時の表示は中の画面が出す）。
import { useEffect, useState } from 'react';
import type { TunnelStatus } from '@/lib/mt5/tunnel';

export default function Mt5Frame({ src }: { src: string }) {
  const [ready, setReady] = useState(false);
  const [message, setMessage] = useState('Windows につないでいます');
  useEffect(() => {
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
      if (s.ok) setReady(true);
      else setMessage(s.message);
      timer = setTimeout(check, 10_000);
    };
    void check();
    return () => {
      stop = true;
      clearTimeout(timer);
    };
  }, []);
  return ready ? <iframe className="mt5-frame" src={src} title="MT5 の損益" /> : <div className="empty">{message}</div>;
}
