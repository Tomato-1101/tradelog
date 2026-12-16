//+------------------------------------------------------------------+
//| HighLowLines.mq5 — まだ抜かれていない高値・安値に線を引く          |
//|  15 分足・1 時間足の山と谷（前後 3 本より高い/安い足）のうち、      |
//|  その後まだ抜かれていない物を、今の値段に近い順に上下 3 本ずつ。   |
//|  前日（日本時間 7:00 区切り）の高値・安値も引く。                   |
//|  抜かれた線は InpKeepMin 分（既定 15 分）だけ細い破線で残してから消す|
//|  （2026-12-15 本人「突破したらすぐ消えるのを、10〜15 分は残して」）  |
//|  2026-12-15 tradelog で 7 日分の 1 分足を調べた所、15 分足の山と谷 |
//|  は 4 銘柄とも、触れた後にランダムな線より「抜けやすかった」        |
//|  （跳ね返り 42〜53%、ランダム 54〜59%）。跳ね返りの壁と決めつけず、 |
//|  抜けたら走りやすい所として見る。売買はしない                      |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.10"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0
#include <DiagMark.mqh>   // 診断（2026-12-16）: 止まった時にどの処理の中かを残す

input bool   InpM15        = true;   // 15 分足の山と谷
input bool   InpH1         = true;   // 1 時間足の山と谷
input bool   InpPrevDay    = true;   // 前日の高値・安値
input int    InpPivot      = 3;      // 山・谷とみなす前後の本数
input int    InpPerSide    = 3;      // 上下それぞれ何本まで
input int    InpLookback   = 400;    // 何本さかのぼって探すか（各時間足）
input int    InpKeepMin    = 15;     // 抜かれた線を残す分数（0 ならすぐ消す）
input int    InpDayStartSv = 22;     // 1 日の区切り（サーバー時刻の時。Exness は GMT+0 なので 22 時 = 日本時間 7 時）
input color  InpHighColor  = C'255,150,60';
input color  InpLowColor   = C'90,180,255';
input color  InpDayColor   = C'200,200,200';
input int    InpFontSize   = 8;

#define PFX "HLL_"

struct Level { double v; datetime t; string tag; int width; int style; color c; };
Level g_lv[];
datetime g_lastBuild = 0;
// 札はチャートの右端に固定する（チャートを横に動かしても流れない）。キリ番の数字（RoundNumbers）の左に並べる
// （2026-12-15 mt5-scalp-windows 側で直した。tradelog の元にも同じ直しが要る）
double g_k = 1.0;
int    Px(int v) { return (int)MathRound(v * g_k); }
string g_sig = "";                 // 今描いている線の組（変わった時だけ描き直す）
double g_pmax = 0, g_pmin = 0;     // 札の高さを最後に合わせた時の値段の幅
long   g_h = 0;
uint   g_lastPlace = 0;
int    g_tick = 0;

void Add(double v, datetime t, string tag, int width, int style, color c)
{
   int n = ArraySize(g_lv);
   for(int i = 0; i < n; i++) if(MathAbs(g_lv[i].v - v) < _Point * 2) return;   // 1 時間足と同じ値段の 15 分足の線は出さない
   ArrayResize(g_lv, n + 1);
   g_lv[n].v = v; g_lv[n].t = t; g_lv[n].tag = tag; g_lv[n].width = width; g_lv[n].style = style; g_lv[n].c = c;
}

// 線 lvl が抜かれた時刻。tf の足 r[j] の中を 1 分足で調べる（1 時間足の始まりで数えると最大 59 分早くなるため）
datetime BreakTime(ENUM_TIMEFRAMES tf, datetime barT, double lvl, bool up)
{
   MqlRates m[];
   int n = CopyRates(_Symbol, PERIOD_M1, barT, barT + PeriodSeconds(tf) - 1, m);
   for(int i = 0; i < n; i++) if(up ? m[i].high >= lvl : m[i].low <= lvl) return m[i].time;
   return barT;
}

// 抜かれてから InpKeepMin 分以内か。i の山（up）/谷 の後で最初に抜いた足を探す
bool RecentlyBroken(const MqlRates &r[], int n, int i, bool up, ENUM_TIMEFRAMES tf, datetime now)
{
   if(InpKeepMin <= 0) return false;
   double lvl = up ? r[i].high : r[i].low;
   datetime keep = now - InpKeepMin * 60;
   for(int j = i + 1; j < n; j++)
   {
      if(up ? r[j].high < lvl : r[j].low > lvl) continue;
      if(r[j].time + PeriodSeconds(tf) <= keep) return false;   // その足が終わる前に残す時間が過ぎている
      return BreakTime(tf, r[j].time, lvl, up) >= keep;
   }
   return false;
}

// tf の山と谷のうち、今もまだ抜かれていない物を、近い順に上下 InpPerSide 本ずつ足す。
// 抜かれてから InpKeepMin 分以内の物は、細い破線で別に足す（本数には数えない）
void Pivots(ENUM_TIMEFRAMES tf, string name, int width)
{
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, tf, 0, InpLookback, r);
   if(n < InpPivot * 2 + 2) return;
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   datetime now = TimeCurrent();
   double hv[], lv[], bv[]; datetime ht[], lt[], bt[]; bool bu[];
   int k = InpPivot;
   // 最後の足（作りかけ）は山・谷の判定に使わない。右側の k 本が確定している足だけ
   for(int i = k; i + k <= n - 2; i++)
   {
      bool isH = true, isL = true;
      for(int j = i - k; j <= i + k; j++)
      {
         if(j == i) continue;
         if(r[j].high >= r[i].high) isH = false;
         if(r[j].low  <= r[i].low)  isL = false;
      }
      if(isH)
      {
         double mx = bid;
         for(int j = i + 1; j < n; j++) mx = MathMax(mx, r[j].high);
         if(mx < r[i].high) { int m = ArraySize(hv); ArrayResize(hv, m + 1); ArrayResize(ht, m + 1); hv[m] = r[i].high; ht[m] = r[i].time; }
         else if(RecentlyBroken(r, n, i, true, tf, now))
         { int m = ArraySize(bv); ArrayResize(bv, m + 1); ArrayResize(bt, m + 1); ArrayResize(bu, m + 1); bv[m] = r[i].high; bt[m] = r[i].time; bu[m] = true; }
      }
      if(isL)
      {
         double mn = bid;
         for(int j = i + 1; j < n; j++) mn = MathMin(mn, r[j].low);
         if(mn > r[i].low) { int m = ArraySize(lv); ArrayResize(lv, m + 1); ArrayResize(lt, m + 1); lv[m] = r[i].low; lt[m] = r[i].time; }
         else if(RecentlyBroken(r, n, i, false, tf, now))
         { int m = ArraySize(bv); ArrayResize(bv, m + 1); ArrayResize(bt, m + 1); ArrayResize(bu, m + 1); bv[m] = r[i].low; bt[m] = r[i].time; bu[m] = false; }
      }
   }
   // 抜かれていない山は新しい物ほど低い（近い）ので、後ろから取る
   for(int c = 0, i = ArraySize(hv) - 1; i >= 0 && c < InpPerSide; i--, c++) Add(hv[i], ht[i], name + "高", width, STYLE_SOLID, InpHighColor);
   for(int c = 0, i = ArraySize(lv) - 1; i >= 0 && c < InpPerSide; i--, c++) Add(lv[i], lt[i], name + "安", width, STYLE_SOLID, InpLowColor);
   // 破線は太さ 1 でないと点線にならないので 1 にする
   for(int i = 0; i < ArraySize(bv); i++)
      Add(bv[i], bt[i], name + (bu[i] ? "高" : "安") + "抜け", 1, STYLE_DASH, bu[i] ? InpHighColor : InpLowColor);
}

datetime DayStart(datetime t)
{
   MqlDateTime d; TimeToStruct(t, d);
   d.hour = InpDayStartSv; d.min = 0; d.sec = 0;
   datetime s = StructToTime(d);
   if(s > t) s -= 86400;
   return s;
}

void PrevDay()
{
   datetime today = DayStart(TimeCurrent());
   datetime to = today;
   for(int back = 0; back < 6; back++)
   {
      datetime from = to - 86400;
      MqlRates r[];
      int n = CopyRates(_Symbol, PERIOD_M5, from, to - 1, r);
      if(n > 0)
      {
         double hi = r[0].high, lo = r[0].low;
         for(int i = 1; i < n; i++) { hi = MathMax(hi, r[i].high); lo = MathMin(lo, r[i].low); }
         Add(hi, from, "前日高", 1, STYLE_DOT, InpDayColor);
         Add(lo, from, "前日安", 1, STYLE_DOT, InpDayColor);
         return;
      }
      to = from;   // 週末など足が無い日は、さらに前の日へ
   }
}

void Build()
{
   ArrayResize(g_lv, 0);
   if(InpH1)      Pivots(PERIOD_H1, "1時間", 2);
   if(InpM15)     Pivots(PERIOD_M15, "15分", 1);
   if(InpPrevDay) PrevDay();
}

string Sig()
{
   string s = "";
   for(int i = 0; i < ArraySize(g_lv); i++) s += DoubleToString(g_lv[i].v, _Digits) + g_lv[i].tag + ";";
   return s;
}

void Draw()
{
   ObjectsDeleteAll(0, PFX);
   datetime right = iTime(_Symbol, _Period, 0) + PeriodSeconds() * 2;
   for(int i = 0; i < ArraySize(g_lv); i++)
   {
      string ln = PFX + "L" + (string)i, tx = PFX + "T" + (string)i;
      ObjectCreate(0, ln, OBJ_TREND, 0, g_lv[i].t, g_lv[i].v, right, g_lv[i].v);
      ObjectSetInteger(0, ln, OBJPROP_RAY_RIGHT, true);
      ObjectSetInteger(0, ln, OBJPROP_COLOR, g_lv[i].c);
      ObjectSetInteger(0, ln, OBJPROP_WIDTH, g_lv[i].width);
      ObjectSetInteger(0, ln, OBJPROP_STYLE, g_lv[i].style);
      ObjectSetInteger(0, ln, OBJPROP_BACK, true);
      ObjectSetInteger(0, ln, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, ln, OBJPROP_HIDDEN, true);
      ObjectSetString(0, ln, OBJPROP_TOOLTIP, g_lv[i].tag + " " + DoubleToString(g_lv[i].v, _Digits));
      // 札は時刻ではなく画面の右上の角から測る（チャートを動かしても右端に残る）
      ObjectCreate(0, tx, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, tx, OBJPROP_CORNER, CORNER_RIGHT_UPPER);
      ObjectSetInteger(0, tx, OBJPROP_ANCHOR, ANCHOR_RIGHT_LOWER);
      ObjectSetString(0, tx, OBJPROP_TEXT, g_lv[i].tag);
      ObjectSetString(0, tx, OBJPROP_FONT, "Meiryo UI");
      ObjectSetInteger(0, tx, OBJPROP_FONTSIZE, InpFontSize);
      ObjectSetInteger(0, tx, OBJPROP_COLOR, g_lv[i].c);
      ObjectSetInteger(0, tx, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, tx, OBJPROP_HIDDEN, true);
   }
   g_sig = Sig();
   Place(true);
}

// 札を線の高さに合わせる。値段の幅も高さも前と同じなら何もしない
void Place(bool force)
{
   long   h    = ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0);
   double pmax = ChartGetDouble(0, CHART_PRICE_MAX, 0);
   double pmin = ChartGetDouble(0, CHART_PRICE_MIN, 0);
   g_lastPlace = GetTickCount();
   if(h <= 0 || pmax <= pmin) return;
   if(!force && h == g_h && pmax == g_pmax && pmin == g_pmin) return;
   g_h = h; g_pmax = pmax; g_pmin = pmin;
   // キリ番の数字（Arial 8・右端から 4px）の幅を測って、その左に置く
   uint w = 0, th = 0;
   TextSetFont("Arial", -80);
   TextGetSize(DoubleToString(MathRound(SymbolInfoDouble(_Symbol, SYMBOL_BID)), 0), w, th);
   int xd = 4 + (int)MathRound(w * g_k) + Px(6);
   int top = Px(38);   // 右上の残り時間の数字（ScalpPanel）と QuickTrade の札の下から
   for(int i = 0; i < ArraySize(g_lv); i++)
   {
      string tx = PFX + "T" + (string)i;
      int y = (int)MathRound((pmax - g_lv[i].v) * h / (pmax - pmin));
      bool show = g_lv[i].v < pmax && g_lv[i].v > pmin && y >= top;
      ObjectSetInteger(0, tx, OBJPROP_TIMEFRAMES, show ? OBJ_ALL_PERIODS : OBJ_NO_PERIODS);
      ObjectSetInteger(0, tx, OBJPROP_XDISTANCE, xd);
      ObjectSetInteger(0, tx, OBJPROP_YDISTANCE, y);
   }
   ChartRedraw(0);
}

int OnInit()
{
   int dpi = TerminalInfoInteger(TERMINAL_SCREEN_DPI);
   g_k = (dpi > 96) ? dpi / 96.0 : 1.0;
   EventSetMillisecondTimer(500);
   Build(); Draw();
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); ChartRedraw(0); }
// 0.5 秒ごとに札の高さを合わせ、2 秒ごとに線を調べ直す（抜かれた線を消す・新しい山と谷を足す）。
// 線の組が変わった時だけ描き直す（毎回消して描き直すと、同じ銘柄のインジケーターが待たされる）
void OnTimer()
{ DG_MARK("HighLowLines.OnTimer");
   if(++g_tick % 4 == 0) { Build(); if(Sig() != g_sig) { Draw(); return; } }
   Place(false);
}
void OnChartEvent(const int id, const long &lp, const double &dp, const string &sp)
{ DG_MARK("HighLowLines.OnChartEvent");
   // 縦に引いている間は細かく来るので 0.06 秒に 1 回まで（最後の分は 0.5 秒ごとのタイマーで追いつく）
   if(id == CHARTEVENT_CHART_CHANGE && GetTickCount() - g_lastPlace >= 60) Place(false);
}
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { DG_MARK("HighLowLines.OnCalculate"); return rates_total; }
