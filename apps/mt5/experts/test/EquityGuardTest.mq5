//+------------------------------------------------------------------+
//| EquityGuardTest.mq5 — 資金ガードの試験（ストラテジーテスター専用） |
//|  本体をそのまま取り込み、試験用にポジションを建てて、             |
//|  決済の時刻・件数・割合を本体とは別の計算で確かめる               |
//+------------------------------------------------------------------+
#define OnInit       EG_OnInit
#define OnDeinit     EG_OnDeinit
#define OnTick       EG_OnTick
#define OnTimer      EG_OnTimer
#define OnChartEvent EG_OnChartEvent
#include "..\EquityGuard.mq5"
#undef OnInit
#undef OnDeinit
#undef OnTick
#undef OnTimer
#undef OnChartEvent

input group "=== 試験 ==="
input string TName   = "loss";   // 試験の名前
input double TBuy    = 0;        // 買いのロット（1 本あたり）
input int    TBuyN   = 1;
input double TSell   = 0;        // 売りのロット
input bool   TPending = true;    // 予約注文も置く
input string TOther  = "";       // 別の銘柄も 1 本買う
input bool   TReopen = false;    // 全部閉じた後にもう一度建てる
input bool   TButton = false;    // ボタンを押す
input bool   TDead   = false;    // 備えの損切りを置いた後、EA が止まったことにする

int  t_file = INVALID_HANDLE, t_max = 0, t_prev = 0, t_opens = 0, t_step = 0;
bool t_opened = false; datetime t_openAt = 0, t_zeroAt = 0;
double t_worst = 0, t_best = 0, t_before = 0;

void Log(const string s)
{
   string x = TimeToString(TimeCurrent(), TIME_DATE | TIME_SECONDS) + " " + s;
   Print("TEST ", x); FileWriteString(t_file, x + "\r\n"); FileFlush(t_file);
}
// 本体の変数を使わず、口座の数字から出す
double Pct()
{
   double pl = 0;
   for(int i = 0; i < PositionsTotal(); i++) if(PositionGetTicket(i) && InScope(PositionGetString(POSITION_SYMBOL)))
      pl += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
   double b = InpBase == BASE_EQUITY ? AccountInfoDouble(ACCOUNT_EQUITY) : AccountInfoDouble(ACCOUNT_BALANCE) + AccountInfoDouble(ACCOUNT_CREDIT);
   return b > 0 ? pl / b * 100 : 0;
}
bool Open(const string s, const ENUM_ORDER_TYPE ty, const double lot)
{
   MqlTradeRequest q = {}; MqlTradeResult r = {};
   q.action = TRADE_ACTION_DEAL; q.symbol = s; q.volume = lot; q.type = ty; q.deviation = 1000;
   q.price = SymbolInfoDouble(s, ty == ORDER_TYPE_BUY ? SYMBOL_ASK : SYMBOL_BID); q.type_filling = Filling(s, 0);
   bool ok = OrderSend(q, r) && r.retcode == TRADE_RETCODE_DONE;
   if(!ok) Log("OPEN_FAILED " + s + " " + (string)r.retcode + " " + r.comment);
   return ok;
}
void OpenSet()
{
   if(TBuy > 0) for(int i = 0; i < TBuyN; i++) Open(_Symbol, ORDER_TYPE_BUY, TBuy);
   if(TSell > 0) Open(_Symbol, ORDER_TYPE_SELL, TSell);
   if(TOther != "") Open(TOther, ORDER_TYPE_BUY, SymbolInfoDouble(TOther, SYMBOL_VOLUME_MIN));
   if(TPending && t_opens == 0)
   {
      MqlTradeRequest q = {}; MqlTradeResult r = {};
      q.action = TRADE_ACTION_PENDING; q.symbol = _Symbol; q.volume = 0.01; q.type = ORDER_TYPE_BUY_LIMIT;
      q.price = NormalizeDouble(SymbolInfoDouble(_Symbol, SYMBOL_BID) * 0.8, _Digits); q.type_filling = ORDER_FILLING_RETURN;
      if(!OrderSend(q, r)) Log("PENDING_FAILED " + (string)r.retcode);
   }
   t_opens++; t_opened = true; t_openAt = TimeCurrent(); t_worst = 0; t_best = 0;
   Log("OPEN pos=" + (string)PositionsTotal() + " orders=" + (string)OrdersTotal() + " balance=" + DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2));
}
void Around(const bool tick)
{
   double before = Pct(); int n = PositionsTotal(), o = OrdersTotal();
   static int was = 0;
   if(n < was) Log("SERVER_CLOSED pos " + (string)was + "->" + (string)n + " prev=" + DoubleToString(t_before, 4) + " balance=" + DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2));
   if(!TDead || !t_opened || TimeCurrent() - t_openAt < 20) { if(tick) EG_OnTick(); else EG_OnTimer(); }
   int n2 = PositionsTotal(), o2 = OrdersTotal();
   if(n2 != n || o2 != o)
      Log("CLOSE " + (tick ? "tick" : "timer") + " pos " + (string)n + "->" + (string)n2 + " orders " + (string)o + "->" + (string)o2
          + " pct=" + DoubleToString(before, 4) + " prev=" + DoubleToString(t_before, 4) + " best=" + DoubleToString(MathMax(t_best, before), 4)
          + " day=" + DoubleToString(g_dayPct, 4) + " held=" + (string)(long)(TimeCurrent() - t_openAt) + "s why=" + g_note);
   // 業者側に置いた備えの損切り: 値段がそこまで動いた時の合計の割合を、端末の計算機で確かめる
   static int sls = 0; int k = 0; double at = 0, sl = 0;
   for(int i = 0; i < PositionsTotal(); i++) if(PositionGetTicket(i) && PositionGetDouble(POSITION_SL) > 0) { k++; if(PositionGetString(POSITION_SYMBOL) == _Symbol) sl = PositionGetDouble(POSITION_SL); }
   if(k != sls)
   {
      sls = k;
      if(k > 0)
      {
         for(int i = 0; i < PositionsTotal(); i++)
         {
            if(!PositionGetTicket(i) || !InScope(PositionGetString(POSITION_SYMBOL))) continue;
            at += PositionGetDouble(POSITION_SWAP);
            if(PositionGetString(POSITION_SYMBOL) != _Symbol || sl == 0) { at += PositionGetDouble(POSITION_PROFIT); continue; }
            bool buy = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY; double v = 0;
            if(OrderCalcProfit(buy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, PositionGetDouble(POSITION_VOLUME), PositionGetDouble(POSITION_PRICE_OPEN), sl, v)) at += v;
         }
         Log("BACKUP_SL n=" + (string)k + " sl=" + DoubleToString(sl, _Digits) + " total_at_sl=" + DoubleToString(at / AccountInfoDouble(ACCOUNT_BALANCE) * 100, 3) + "%");
      }
   }
   if(n > 0) { t_worst = MathMin(t_worst, before); t_best = MathMax(t_best, before); }
   t_before = before; was = PositionsTotal();
}
int OnInit()
{
   if(!MQLInfoInteger(MQL_TESTER)) { Alert("試験用なので、ストラテジーテスターでだけ動きます"); return INIT_FAILED; }
   t_file = FileOpen("EquityGuardTest_" + TName + ".log", FILE_WRITE | FILE_TXT | FILE_COMMON | FILE_ANSI, 0, CP_UTF8);
   if(TOther != "") SymbolSelect(TOther, true);
   int rc = EG_OnInit();
   Log("INIT " + TName + " rc=" + (string)rc + " symbol=" + _Symbol + " margin_mode=" + (string)AccountInfoInteger(ACCOUNT_MARGIN_MODE));
   // テスターは書かなかった設定に前回の値を使うので、実際に効いた値を残す
   Log("INPUTS loss=" + (string)InpLossPct + " profit=" + (string)InpProfitPct + " backup=" + (string)InpBackupSL + " trail=" + (string)InpTrailStart + "/" + (string)InpTrailBack + " day=" + (string)InpDayLossPct + "/" + (string)InpDayProfitPct
       + " one=" + (string)InpOneLossPct + " min=" + (string)InpMaxMinutes + " scope=" + EnumToString(InpScope) + " base=" + EnumToString(InpBase));
   return rc;
}
void OnDeinit(const int reason)
{
   Log("END opens=" + (string)t_opens + " pos=" + (string)PositionsTotal() + " orders=" + (string)OrdersTotal() + " worst=" + DoubleToString(t_worst, 4) + " best=" + DoubleToString(t_best, 4)
       + " balance=" + DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2));
   FileClose(t_file); EG_OnDeinit(reason);
}
void OnTimer() { Around(false); }
void OnTick()
{
   if(!t_opened) { if(TimeCurrent() % 86400 >= 3600) OpenSet(); }
   Around(true);
   // 見た目を撮る（画面付きで動かした時だけ）
   static int shots = 0;
   for(int i = 1; i <= shots; i++)   // テスターの中のファイルは終わると消えるので、共有の場所へ写す
   {
      string f = "eg_" + TName + (string)i + ".png";
      if(FileIsExist(f) && !FileIsExist(f, FILE_COMMON)) FileCopy(f, 0, f, FILE_COMMON);
   }
   if(MQLInfoInteger(MQL_VISUAL_MODE) && t_opened && shots < 3 && TimeCurrent() - t_openAt > (shots == 0 ? 20 : 300 * shots)) { shots++; Log("SHOT " + (string)ChartScreenShot(0, "eg_" + TName + (string)shots + ".png", 1000, 600)); }
   if(TReopen && t_opens < 3 && PositionsTotal() == 0) { if(t_zeroAt == 0) t_zeroAt = TimeCurrent(); else if(TimeCurrent() - t_zeroAt > 60) { t_zeroAt = 0; OpenSet(); } }
   if(TButton && t_opened)
   {
      long s = TimeCurrent() - t_openAt;   // 1 回だけ → 時間切れ → 2 回続けて
      if((t_step == 0 && s >= 60) || (t_step == 1 && s >= 120) || (t_step == 2 && s >= 122))
      { t_step++; Log("PRESS " + (string)t_step); ObjectSetInteger(0, PFX + "btn", OBJPROP_STATE, true); }
   }
}
