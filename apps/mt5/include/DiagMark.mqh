//+------------------------------------------------------------------+
//| DiagMark.mqh                                                     |
//| 診断（2026-12-16）: 金とナスダックのインジケーターが同時に数十秒〜  |
//| 数十分止まる件。処理（計算・タイマー・チャートの知らせ）に入った時刻を |
//| グローバル変数 DG_<銘柄>_<チャート>_<部品.処理> に書き、出たら 0 に戻す。|
//| 止まった時に QuickTrade が 0 でない物（＝その処理の中で待っている）を |
//| ログに書き出す。止まり方が分かったら外す                           |
//+------------------------------------------------------------------+
class CDgMark
{
   string m_n;
public:
   CDgMark(const string where)
   {
      m_n = "DG_" + _Symbol + "_" + (string)(ChartID() % 100000) + "_" + where;
      if(!GlobalVariableCheck(m_n)) GlobalVariableTemp(m_n);   // MT5 を閉じたら消える変数にする
      GlobalVariableSet(m_n, (double)GetTickCount());
   }
   ~CDgMark() { GlobalVariableSet(m_n, 0); }
};
#define DG_MARK(where) CDgMark _dg_mark(where)
