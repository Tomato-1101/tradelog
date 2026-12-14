//+------------------------------------------------------------------+
//| MarketGauge.mq5 — 相場の状態（1 分足）を銘柄ごとに 1 行で出す       |
//|  動き : ATR(14) が、ふだん（前 5 日の 1 分足の ATR の中央値）の何倍か |
//|  流れ : 直近 20 本の一方向度（効率比 = 20 本で進んだ幅 ÷ 通った道のり）|
//|         0.30 未満 = もみ合い（緑）/ 0.45 以上 = 一方向（赤）/ 間（黄）|
//|  色の境目は tradelog の復習（12/12・12/14 の 242 回）で、一方向の時の |
//|  逆張りが負けていた所から決めた。復習が増えたら入力で直す           |
//|  左の列（銘柄一覧とポジションの窓）の一番下に描く。売買はしない      |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.00"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input string InpSymbols  = "USTEC,XAUUSD,BTCUSDT,JP225";   // 銘柄（末尾の m などは自動で補う）
input string InpLabels   = "ナスダック,金,BTC,日経";        // 出す名前
input int    InpAtrLen   = 14;     // ATR の本数（1 分足）
input int    InpErLen    = 20;     // 一方向度を見る本数（1 分足）
input int    InpBaseDays = 5;      // 「ふだん」を何日分で測るか
input double InpErRange  = 0.30;   // これ未満 = もみ合い
input double InpErTrend  = 0.45;   // これ以上 = 一方向
input int    InpFontSize = 9;
input string InpFont     = "Meiryo UI";

#define PFX "MG_"

string g_sym[], g_lab[];
double g_base[];          // ふだんの ATR（中央値）
uint   g_baseAt[];        // それを測った時刻
double g_k = 1.0;
int Px(int v) { return (int)MathRound(v * g_k); }

string Resolve(string s)
{
   bool custom;
   if(SymbolExist(s, custom)) return s;
   if(SymbolExist(s + "m", custom)) return s + "m";
   return "";
}

// 1 分足の確定した足から ATR と一方向度を出す。dir は 20 本の進んだ向き（+1 上 / -1 下）
bool Now(string s, double &atr, double &er, int &dir)
{
   int need = MathMax(InpAtrLen, InpErLen) + 1;
   MqlRates r[];
   ArraySetAsSeries(r, true);
   if(CopyRates(s, PERIOD_M1, 1, need, r) < need) return false;
   double sum = 0;
   for(int i = 0; i < InpAtrLen; i++)
      sum += MathMax(r[i].high, r[i + 1].close) - MathMin(r[i].low, r[i + 1].close);
   atr = sum / InpAtrLen;
   double path = 0;
   for(int i = 0; i < InpErLen; i++) path += MathAbs(r[i].close - r[i + 1].close);
   double mv = r[0].close - r[InpErLen].close;
   er  = path > 0 ? MathAbs(mv) / path : 0;
   dir = mv >= 0 ? 1 : -1;
   return atr > 0;
}

// 前 N 日の 1 分足の ATR の中央値。重いので 5 分に 1 回だけ
double Base(string s)
{
   int want = InpBaseDays * 1440 + InpAtrLen + 1;
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(s, PERIOD_M1, 1, want, r);
   if(n < InpAtrLen + 200) return 0;
   double tr[], a[];
   ArrayResize(tr, n);
   tr[0] = r[0].high - r[0].low;
   for(int i = 1; i < n; i++)
      tr[i] = MathMax(r[i].high, r[i - 1].close) - MathMin(r[i].low, r[i - 1].close);
   ArrayResize(a, n - InpAtrLen);
   double sum = 0;
   for(int i = 1; i <= InpAtrLen; i++) sum += tr[i];
   a[0] = sum / InpAtrLen;
   for(int i = InpAtrLen + 1; i < n; i++) { sum += tr[i] - tr[i - InpAtrLen]; a[i - InpAtrLen] = sum / InpAtrLen; }
   ArraySort(a);
   int m = ArraySize(a);
   return (m % 2 == 1) ? a[m / 2] : (a[m / 2 - 1] + a[m / 2]) / 2;
}

void Rect(string name, int x, int y, int w, int h, color bg)
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_BORDER_TYPE, BORDER_FLAT);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, name, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, name, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, name, OBJPROP_COLOR, bg);
}

void Text(string name, int x, int y, string s, color c, int size, string tip = "")
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
   }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, size);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetString(0, name, OBJPROP_TEXT, s);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip == "" ? "\n" : tip);
}

void Draw()
{
   int W = (int)ChartGetInteger(0, CHART_WIDTH_IN_PIXELS, 0);
   int H = (int)ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0);
   int n = ArraySize(g_sym);
   int lh = Px(InpFontSize * 2 + 4), pad = Px(4);
   int w = W - Px(8), x0 = Px(4);
   int total = pad + lh + n * (lh + Px(2)) + pad;
   int y = H - total - Px(4);
   Rect(PFX + "bg", x0, y, w, total, C'22,22,22');
   Text(PFX + "hd", x0 + pad, y + pad, "相場の状態（1分足）  動き＝ふだん比", C'150,150,150', InpFontSize - 1);
   y += pad + lh;
   for(int i = 0; i < n; i++)
   {
      string s = g_sym[i], row = PFX + (string)i;
      double atr = 0, er = 0; int dir = 0;
      if(s == "" || !Now(s, atr, er, dir))
      {
         Rect(row + "bg", x0 + pad, y, w - pad * 2, lh, C'40,40,40');
         Text(row + "nm", x0 + pad * 2, y + Px(3), g_lab[i] + "  データ待ち", C'150,150,150', InpFontSize);
         Text(row + "st", x0 + pad * 2, y + Px(3), "", C'150,150,150', InpFontSize);
         y += lh + Px(2);
         continue;
      }
      if(GetTickCount() - g_baseAt[i] > 300000 || g_base[i] <= 0) { g_base[i] = Base(s); g_baseAt[i] = GetTickCount(); }
      double ratio = g_base[i] > 0 ? atr / g_base[i] : 0;
      color bg; string st;
      if(er < InpErRange)       { bg = C'28,80,45';  st = "もみ合い"; }
      else if(er < InpErTrend)  { bg = C'95,80,25';  st = dir > 0 ? "やや上向き" : "やや下向き"; }
      else                      { bg = C'115,35,35'; st = dir > 0 ? "上へ一方向" : "下へ一方向"; }
      string tip = StringFormat("%s  ATR %s（ふだん %s）  一方向度 %.2f（%.2f 未満=もみ合い / %.2f 以上=一方向）",
                                s, DoubleToString(atr, (int)SymbolInfoInteger(s, SYMBOL_DIGITS)),
                                DoubleToString(g_base[i], (int)SymbolInfoInteger(s, SYMBOL_DIGITS)), er, InpErRange, InpErTrend);
      Rect(row + "bg", x0 + pad, y, w - pad * 2, lh, bg);
      string mv = ratio > 0 ? StringFormat("%.1f倍", ratio) : "—";
      Text(row + "nm", x0 + pad * 2, y + Px(3), g_lab[i] + "  " + mv, C'230,230,230', InpFontSize, tip);
      Text(row + "st", x0 + w - pad * 2 - Px(InpFontSize * 7), y + Px(3), st, C'240,240,240', InpFontSize, tip);
      y += lh + Px(2);
   }
   ChartRedraw(0);
}

int OnInit()
{
   int dpi = TerminalInfoInteger(TERMINAL_SCREEN_DPI);
   g_k = (dpi > 96) ? dpi / 96.0 : 1.0;
   string syms[], labs[];
   int n = StringSplit(InpSymbols, ',', syms);
   int nl = StringSplit(InpLabels, ',', labs);
   ArrayResize(g_sym, n); ArrayResize(g_lab, n); ArrayResize(g_base, n); ArrayResize(g_baseAt, n);
   for(int i = 0; i < n; i++)
   {
      StringTrimLeft(syms[i]); StringTrimRight(syms[i]);
      g_sym[i] = Resolve(syms[i]);
      if(g_sym[i] != "") SymbolSelect(g_sym[i], true);
      g_lab[i] = i < nl ? labs[i] : syms[i];
      g_base[i] = 0; g_baseAt[i] = 0;
   }
   EventSetTimer(1);
   Draw();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); ChartRedraw(0); }
void OnTimer() { Draw(); }
void OnChartEvent(const int id, const long &lp, const double &dp, const string &sp)
{
   if(id == CHARTEVENT_CHART_CHANGE) Draw();
}
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { return rates_total; }
