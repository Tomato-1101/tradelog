import { describe, expect, it } from 'vitest';
import { parseWinConf } from '@/lib/mt5/tunnel';

describe('win.conf の読み取り', () => {
  it('コメントを飛ばし、引用符と $HOME を開く。鍵は省略できる', () => {
    expect(parseWinConf('# WIN_HOST=old\nWIN_HOST=10.0.0.2 # メモ\nWIN_USER="me"\nWIN_KEY=$HOME/k\n', '/h')).toEqual({ host: '10.0.0.2', user: 'me', key: '/h/k' });
    expect(parseWinConf('WIN_HOST=a\nWIN_USER=b\n', '/h')?.key).toBe('/h/.config/tradelog/ssh/win_ed25519');
  });
  it('足りない・ssh のオプションに見える値は使わない', () => {
    expect(parseWinConf('WIN_HOST=a\n', '/h')).toBeNull();
    expect(parseWinConf('WIN_HOST=a\nWIN_USER=-oProxyCommand=x\n', '/h')).toBeNull();
  });
});
