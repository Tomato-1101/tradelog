// tradelog は MT5 専用（2026-12-22 本人指示）。中身は Windows で動く apps/mt5/dashboard と同じ画面をそのまま出す。
// 前の SBI・ペーパーの画面は、どこからもリンクしていないが /trades・/stats・/review に残してある。
import Mt5Frame from '@/components/Mt5Frame';
import { DASH_PORT } from '@/lib/mt5/tunnel';

export default function Home() {
  return <Mt5Frame src={`http://127.0.0.1:${DASH_PORT}/`} />;
}
