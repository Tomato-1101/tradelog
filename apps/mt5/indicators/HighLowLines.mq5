//+------------------------------------------------------------------+
//| HighLowLines.mq5 — まだ抜かれていない高値・安値に線を引く          |
//|  15 分足・1 時間足の山と谷（前後 3 本より高い/安い足）のうち、      |
//|  その後まだ抜かれていない物を、今の値段に近い順に上下 3 本ずつ。   |
//|  前日（日本時間 7:00 区切り）の高値・安値も引く。                   |
//|  抜かれたら消える。                                                 |
//|  2026-12-15 tradelog で 7 日分の 1 分足を調べた所、15 分足の山と谷 |
//|  は 4 銘柄とも、触れた後にランダムな線より「抜けやすかった」        |
//|  （跳ね返り 42〜53%、ランダム 54〜59%）。跳ね返りの壁と決めつけず、 |
//|  抜けたら走りやすい所として見る。売買はしない                      |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.00"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input bool   InpM15        = true;   // 15 分足の山と谷
input bool   InpH1         = true;   // 1 時間足の山と谷
input bool   InpPrevDay    = true;   // 前日の高値・安値
input int    InpPivot      = 3;      // 山・谷とみなす前後の本数
input int    InpPerSide    = 3;      // 上下それぞれ何本まで
input int    InpLookback   = 400;    // 何本さかのぼって探すか（各時間足）
input int    InpDayStartSv = 22;     // 1 日の区切り（サーバー時刻の時。Exness は GMT+0 なので 22 時 = 日本時間 7 時）
input color  InpHighColor  = C'255,150,60';
input color  InpLowColor   = C'90,180,255';
input color  InpDayColor   = C'200,200,200';
input int    InpFontSize   = 8;

#define PFX "HLL_"

struct Level { double v; datetime t; string tag; int width; int style; color c; };
Level g_lv[];
datetime g_lastBuild = 0;

void Add(double v, datetime t, string tag, int width, int style, color c)
{
   int n = ArraySize(g_lv);
   for(int i = 0; i < n; i++) if(MathAbs(g_lv[i].v - v) < _Point * 2) return;   // 1 時間足と同じ値段の 15 分足の線は出さない
   ArrayResize(g_lv, n + 1);
   g_lv[n].v = v; g_lv[n].t = t; g_lv[n].tag = tag; g_lv[n].width = width; g_lv[n].style = style; g_lv[n].c = c;
}

// tf の山と谷のうち、今もまだ抜かれていない物を、近い順に上下 InpPerSide 本ずつ足す
void Pivots(ENUM_TIMEFRAMES tf, string name, int width)
{
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, tf, 0, InpLookback, r);
   if(n < InpPivot * 2 + 2) return;
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double hv[], lv[]; datetime ht[], lt[];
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
      }
      if(isL)
      {
         double mn = bid;
         for(int j = i + 1; j < n; j++) mn = MathMin(mn, r[j].low);
         if(mn > r[i].low) { int m = ArraySize(lv); ArrayResize(lv, m + 1); ArrayResize(lt, m + 1); lv[m] = r[i].low; lt[m] = r[i].time; }
      }
   }
   // 抜かれていない山は新しい物ほど低い（近い）ので、後ろから取る
   for(int c = 0, i = ArraySize(hv) - 1; i >= 0 && c < InpPerSide; i--, c++) Add(hv[i], ht[i], name + "高", width, STYLE_SOLID, InpHighColor);
   for(int c = 0, i = ArraySize(lv) - 1; i >= 0 && c < InpPerSide; i--, c++) Add(lv[i], lt[i], name + "安", width, STYLE_SOLID, InpLowColor);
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
      ObjectCreate(0, tx, OBJ_TEXT, 0, right, g_lv[i].v);
      ObjectSetString(0, tx, OBJPROP_TEXT, g_lv[i].tag);
      ObjectSetString(0, tx, OBJPROP_FONT, "Meiryo UI");
      ObjectSetInteger(0, tx, OBJPROP_FONTSIZE, InpFontSize);
      ObjectSetInteger(0, tx, OBJPROP_COLOR, g_lv[i].c);
      ObjectSetInteger(0, tx, OBJPROP_ANCHOR, ANCHOR_LEFT_LOWER);
      ObjectSetInteger(0, tx, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, tx, OBJPROP_HIDDEN, true);
   }
   ChartRedraw(0);
}

int OnInit() { EventSetTimer(2); Build(); Draw(); return INIT_SUCCEEDED; }
void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); ChartRedraw(0); }
// 2 秒ごとに作り直す（抜かれた線を消す・新しくできた山と谷を足す）
void OnTimer() { Build(); Draw(); }
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { return rates_total; }
