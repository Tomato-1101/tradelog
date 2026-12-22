// MT5 の損益（リアルタイム）。中身は Windows で動く apps/mt5/dashboard と同じ画面をそのまま出す。
import Mt5Frame from '@/components/Mt5Frame';
import { DASH_PORT } from '@/lib/mt5/tunnel';

export default function Mt5Page() {
  return <Mt5Frame src={`http://127.0.0.1:${DASH_PORT}/`} />;
}
