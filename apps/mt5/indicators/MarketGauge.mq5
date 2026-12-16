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
#property version   "1.01"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0
#include <DiagMark.mqh>   // 診断（2026-12-16）: 止まった時にどの処理の中かを残す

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
#include <Generic\HashMap.mqh>
// ---------- 変わった設定だけ MT5 に送る（2026-12-15） ----------
// 部品の設定はチャートの処理待ちの列に積まれ、ObjectFind・ChartGetInteger などはその列が空くまで待つ。
// 毎秒すべての部品の全部の設定を送り直し、ObjectFind で有るか確かめると、値動きが速い時に列が伸び、
// この銘柄のインジケーター全部が待たされて、チャートの足が止まる。
// 前回送った値を覚えて変わった物だけ送り、何も変わらなければ描き直しも頼まない
CHashMap<string, string> g_sent;
bool g_dirty = false;
bool Changed(const string key, const string val)
{
   string old;
   if(g_sent.TryGetValue(key, old)) { if(old == val) return false; g_sent.TrySetValue(key, val); }
   else g_sent.Add(key, val);
   g_dirty = true;
   return true;
}
// true = 初めて作る部品（作る処理を続けて書く）
bool Made(const string name) { return Changed(name + "|made", "1"); }
void SetI(const string name, const ENUM_OBJECT_PROPERTY_INTEGER p, const long v)
{ if(Changed(name + "|i" + (string)(int)p, (string)v)) ObjectSetInteger(0, name, p, v); }
void SetS(const string name, const ENUM_OBJECT_PROPERTY_STRING p, const string v)
{ if(Changed(name + "|s" + (string)(int)p, v)) ObjectSetString(0, name, p, v); }
void Redraw() { if(g_dirty) { g_dirty = false; ChartRedraw(0); } }
// チャートの幅・高さ（開いた時と、チャートが変わった時だけ読み直す）
int g_W = 0, g_H = 0;
void ReadSize() { g_W = (int)ChartGetInteger(0, CHART_WIDTH_IN_PIXELS, 0); g_H = (int)ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0); }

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
   if(Made(name))
   {
      ObjectCreate(0, name, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_BORDER_TYPE, BORDER_FLAT);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   }
   SetI(name, OBJPROP_XDISTANCE, x);
   SetI(name, OBJPROP_YDISTANCE, y);
   SetI(name, OBJPROP_XSIZE, w);
   SetI(name, OBJPROP_YSIZE, h);
   SetI(name, OBJPROP_BGCOLOR, bg);
   SetI(name, OBJPROP_COLOR, bg);
}

void Text(string name, int x, int y, string s, color c, int size, string tip = "")
{
   if(Made(name))
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
   }
   SetI(name, OBJPROP_XDISTANCE, x);
   SetI(name, OBJPROP_YDISTANCE, y);
   SetI(name, OBJPROP_FONTSIZE, size);
   SetI(name, OBJPROP_COLOR, c);
   SetS(name, OBJPROP_TEXT, s);
   SetS(name, OBJPROP_TOOLTIP, tip == "" ? "\n" : tip);
}

void Draw()
{
   if(g_W <= 0) ReadSize();
   int W = g_W, H = g_H;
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
   Redraw();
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

void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); g_sent.Clear(); ChartRedraw(0); }
void OnTimer() { DG_MARK("MarketGauge.OnTimer"); Draw(); }
void OnChartEvent(const int id, const long &lp, const double &dp, const string &sp)
{ DG_MARK("MarketGauge.OnChartEvent");
   if(id == CHARTEVENT_CHART_CHANGE) { ReadSize(); Draw(); }
}
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { DG_MARK("MarketGauge.OnCalculate"); return rates_total; }
