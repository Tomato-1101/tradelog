//+------------------------------------------------------------------+
//| TodayStats.mq5 — 今日の成績（左の列。相場の状態・理由ボタンの上） |
//|  取引日は日本時間 7:00 から（サーバー時刻 InpDayStart 時）。         |
//|  取引日の中で建てて、閉じ終わったポジションを 1 回と数える。         |
//|  損益はブローカーの数字（損益＋手数料＋スワップ＋fee）を足すだけ。  |
//|  復習（tradelog の mt5:review）と同じ数え方。売買はしない           |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.02"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0
#include <DiagMark.mqh>   // 診断（2026-12-16）: 止まった時にどの処理の中かを残す

input int    InpDayStart  = 22;    // 取引日の始まり（サーバー時刻の時。Exness は GMT+0 なので 22 = 日本時間 7:00）
input int    InpStreakWarn = 3;    // この連敗で黄（注意）
input int    InpStreakStop = 5;    // この連敗で赤（止まれ）
input double InpLotX       = 3.0;  // 持っているロットがいつもの何倍で赤か
input int    InpLotDays    = 14;   // 「いつものロット」を前の何日分から出すか（今日は入れない）
input int    InpHoldWarn   = 60;   // 今持っているポジションがこの秒数を超えたら黄
input int    InpFontSize  = 9;
input string InpFont      = "Meiryo UI";

#define PFX "TS_"
#include <Generic\HashMap.mqh>
// ---------- 変わった設定だけ MT5 に送る（2026-12-15） ----------
// 部品の設定はチャートの処理待ちの列に積まれ、ObjectFind・ChartGetInteger などはその列が空くまで待つ。
// 毎秒すべての部品の全部の設定を送り直し、ObjectFind で有るか確かめると、値動きが速い時に列が伸び、
// この銘柄（ナスダック）のインジケーター全部が待たされて、チャートの足が止まる。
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

double g_k = 1.0;
int Px(int v) { return (int)MathRound(v * g_k); }

// 1 ポジション分
string g_pid[]; string g_sym[]; int g_side[]; double g_vin[]; double g_vout[]; double g_pnl[]; bool g_hasIn[];
long g_open[]; long g_close[];

int Find(string pid) { for(int i = ArraySize(g_pid) - 1; i >= 0; i--) if(g_pid[i] == pid) return i; return -1; }
int Add(string pid)
{
   int i = ArraySize(g_pid);
   ArrayResize(g_pid, i + 1); ArrayResize(g_sym, i + 1); ArrayResize(g_side, i + 1);
   ArrayResize(g_vin, i + 1); ArrayResize(g_vout, i + 1); ArrayResize(g_pnl, i + 1); ArrayResize(g_hasIn, i + 1);
   ArrayResize(g_open, i + 1); ArrayResize(g_close, i + 1);
   g_pid[i] = pid; g_sym[i] = ""; g_side[i] = 0; g_vin[i] = 0; g_vout[i] = 0; g_pnl[i] = 0; g_hasIn[i] = false;
   g_open[i] = 0; g_close[i] = 0;
   return i;
}

datetime DayStart()
{
   datetime now = TimeTradeServer();
   MqlDateTime t; TimeToStruct(now, t);
   t.hour = InpDayStart; t.min = 0; t.sec = 0;
   datetime s = StructToTime(t);
   if(s > now) s -= 86400;
   return s;
}

// 前の日までの「いつものロット」（銘柄ごとの、建てた量の中央値）。取引日が変わった時だけ数え直す
// 2026-12-16: その日の中央値と比べていたので、朝から 3 倍のロット（12/15 の BTC 0.03）だと黙っていた
string g_bSym[]; double g_bMed[]; datetime g_bDay = 0;
void LoadBase(datetime dayStart)
{
   if(g_bDay == dayStart) return;
   g_bDay = dayStart;
   ArrayResize(g_bSym, 0); ArrayResize(g_bMed, 0);
   if(!HistorySelect(dayStart - (datetime)InpLotDays * 86400, dayStart - 1)) { g_bDay = 0; return; }
   string pid[]; string sym[]; double vin[];
   int nd = HistoryDealsTotal();
   for(int i = 0; i < nd; i++)
   {
      ulong t = HistoryDealGetTicket(i);
      long ty = HistoryDealGetInteger(t, DEAL_TYPE);
      if((ty != DEAL_TYPE_BUY && ty != DEAL_TYPE_SELL) || HistoryDealGetInteger(t, DEAL_ENTRY) != DEAL_ENTRY_IN) continue;
      string p = (string)HistoryDealGetInteger(t, DEAL_POSITION_ID);
      int k = -1;
      for(int j = ArraySize(pid) - 1; j >= 0; j--) if(pid[j] == p) { k = j; break; }
      if(k < 0) { k = ArraySize(pid); ArrayResize(pid, k + 1); ArrayResize(sym, k + 1); ArrayResize(vin, k + 1);
                  pid[k] = p; sym[k] = HistoryDealGetString(t, DEAL_SYMBOL); vin[k] = 0; }
      vin[k] += HistoryDealGetDouble(t, DEAL_VOLUME);
   }
   for(int i = 0; i < ArraySize(sym); i++)
   {
      bool seen = false;
      for(int j = 0; j < ArraySize(g_bSym); j++) if(g_bSym[j] == sym[i]) seen = true;
      if(seen) continue;
      double vs[]; int m = 0;
      for(int j = i; j < ArraySize(sym); j++) if(sym[j] == sym[i]) { ArrayResize(vs, m + 1); vs[m++] = vin[j]; }
      if(m < 5) continue;   // 5 回未満の銘柄は「いつも」が決まらない
      ArraySort(vs);
      int b = ArraySize(g_bSym); ArrayResize(g_bSym, b + 1); ArrayResize(g_bMed, b + 1);
      g_bSym[b] = sym[i]; g_bMed[b] = (m % 2 == 1) ? vs[m / 2] : (vs[m / 2 - 1] + vs[m / 2]) / 2;
   }
}
double BaseLot(string sym) { for(int i = 0; i < ArraySize(g_bSym); i++) if(g_bSym[i] == sym) return g_bMed[i]; return 0; }

// 集計の箱
struct Agg { int n; int w; double pnl; double sw; double sl; int nl; };
void AggAdd(Agg &a, double p) { a.n++; a.pnl += p; if(p > 0) { a.w++; a.sw += p; } else if(p < 0) { a.nl++; a.sl += p; } }

string Num(double v, bool sign)
{
   long x = (long)MathRound(MathAbs(v));
   string s = (string)x, o = "";
   int L = StringLen(s);
   for(int i = 0; i < L; i++) { if(i > 0 && (L - i) % 3 == 0) o += ","; o += StringSubstr(s, i, 1); }
   if(v < 0 && x != 0) return "-" + o;
   return (sign && x != 0 ? "+" : "") + o;
}
string g_cur = "円";
string Yen(double v) { return Num(v, true) + g_cur; }
color PnlColor(double v) { return v > 0 ? C'90,210,130' : (v < 0 ? C'255,100,100' : C'200,200,200'); }
string Pct(const Agg &a) { return a.n ? StringFormat("%d%%", (int)MathRound(100.0 * a.w / a.n)) : "-"; }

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

string g_used[], g_prevUsed[];
void Text(string name, int x, int y, string s, color c, int size, bool right = false, string tip = "")
{
   if(Made(name))
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
   }
   SetI(name, OBJPROP_ANCHOR, right ? ANCHOR_RIGHT_UPPER : ANCHOR_LEFT_UPPER);
   SetI(name, OBJPROP_XDISTANCE, x);
   SetI(name, OBJPROP_YDISTANCE, y);
   SetI(name, OBJPROP_FONTSIZE, size);
   SetI(name, OBJPROP_COLOR, c);
   SetS(name, OBJPROP_TEXT, s);
   SetS(name, OBJPROP_TOOLTIP, tip == "" ? "\n" : tip);
   int k = ArraySize(g_used); ArrayResize(g_used, k + 1); g_used[k] = name;
}

// 左の列は狭いので、銘柄は相場の状態（MarketGauge）と同じ短い名前で出す
string Name(string s)
{
   if(StringFind(s, "XAU") == 0) return "金";
   if(StringFind(s, "USTEC") == 0) return "ナスダック";
   if(StringFind(s, "BTC") == 0) return "BTC";
   if(StringFind(s, "JP225") == 0) return "日経";
   return Short(s);
}
// 文字の幅（画面の拡大率込み）
int TW(string t, int size)
{
   uint w = 0, h = 0;
   TextSetFont(InpFont, -size * 10);
   TextGetSize(t, w, h);
   return (int)MathRound(w * g_k);
}
string Short(string s) { if(StringLen(s) > 1 && StringSubstr(s, StringLen(s) - 1) == "m") return StringSubstr(s, 0, StringLen(s) - 1); return s; }

// 他の部品（理由ボタン・相場の状態）の上端。無ければ下端。
// ほかの部品への問い合わせは MT5 を待つので、チャートが変わった時と 5 秒に 1 回だけ聞く
int g_stack = -1; uint g_stackAt = 0;
int StackTop(int H)
{
   if(g_stack >= 0 && GetTickCount() - g_stackAt < 5000) return g_stack;
   g_stackAt = GetTickCount();
   int top = H;
   string names[] = { "ER_hd", "MG_bg" };
   for(int i = 0; i < ArraySize(names); i++)
      if(ObjectFind(0, names[i]) >= 0) top = MathMin(top, (int)ObjectGetInteger(0, names[i], OBJPROP_YDISTANCE));
   g_stack = top;
   return top;
}

void Draw()
{
   // ---- 集める ----
   ArrayResize(g_pid, 0); ArrayResize(g_sym, 0); ArrayResize(g_side, 0); ArrayResize(g_vin, 0);
   ArrayResize(g_vout, 0); ArrayResize(g_pnl, 0); ArrayResize(g_hasIn, 0); ArrayResize(g_open, 0); ArrayResize(g_close, 0);
   datetime from = DayStart(), now = TimeTradeServer();
   LoadBase(from);   // 先に前の日までを数える（下で今日の分を選び直す）
   if(HistorySelect(from, now + 3600))
   {
      int nd = HistoryDealsTotal();
      for(int i = 0; i < nd; i++)
      {
         ulong t = HistoryDealGetTicket(i);
         long ty = HistoryDealGetInteger(t, DEAL_TYPE);
         if(ty != DEAL_TYPE_BUY && ty != DEAL_TYPE_SELL) continue;
         string pid = (string)HistoryDealGetInteger(t, DEAL_POSITION_ID);
         if(pid == "0") continue;
         int k = Find(pid); if(k < 0) k = Add(pid);
         double vol = HistoryDealGetDouble(t, DEAL_VOLUME);
         if(HistoryDealGetInteger(t, DEAL_ENTRY) == DEAL_ENTRY_IN)
         {
            if(!g_hasIn[k]) { g_hasIn[k] = true; g_sym[k] = HistoryDealGetString(t, DEAL_SYMBOL); g_side[k] = ty == DEAL_TYPE_BUY ? 1 : -1;
                              g_open[k] = HistoryDealGetInteger(t, DEAL_TIME_MSC); }
            g_vin[k] += vol;
         }
         else { g_vout[k] += vol; g_close[k] = MathMax(g_close[k], HistoryDealGetInteger(t, DEAL_TIME_MSC)); }
         g_pnl[k] += HistoryDealGetDouble(t, DEAL_PROFIT) + HistoryDealGetDouble(t, DEAL_COMMISSION)
                   + HistoryDealGetDouble(t, DEAL_SWAP) + HistoryDealGetDouble(t, DEAL_FEE);
      }
   }
   Agg all = {0}, buy = {0}, sell = {0};
   string syms[]; Agg bySym[];
   double maxLoss = 0;
   for(int i = 0; i < ArraySize(g_pid); i++)
   {
      if(!g_hasIn[i] || g_vout[i] < g_vin[i] - 1e-9) continue;   // 前の日に建てた物・まだ持っている物は数えない
      double p = g_pnl[i];
      AggAdd(all, p);
      if(g_side[i] > 0) AggAdd(buy, p); else AggAdd(sell, p);
      int s = -1;
      for(int j = 0; j < ArraySize(syms); j++) if(syms[j] == g_sym[i]) s = j;
      if(s < 0) { s = ArraySize(syms); ArrayResize(syms, s + 1); ArrayResize(bySym, s + 1); syms[s] = g_sym[i]; Agg z = {0}; bySym[s] = z; }
      AggAdd(bySym[s], p);
   }
   // ---- 落ち着き ----
   int idx[]; int nc = 0;   // 閉じた物を閉じた順に
   for(int i = 0; i < ArraySize(g_pid); i++) if(g_hasIn[i] && g_vout[i] >= g_vin[i] - 1e-9) { ArrayResize(idx, nc + 1); idx[nc++] = i; }
   for(int a = 1; a < nc; a++) { int v = idx[a], b = a - 1; while(b >= 0 && g_close[idx[b]] > g_close[v]) { idx[b + 1] = idx[b]; b--; } idx[b + 1] = v; }
   int streak = 0, maxStreak = 0, run = 0;   // 0 円の決済は数えない（連敗を切らない）
   for(int a = 0; a < nc; a++) { double p = g_pnl[idx[a]]; if(p < 0) { run++; maxStreak = MathMax(maxStreak, run); } else if(p > 0) run = 0; }
   streak = run;
   int rw = 0, rn = 0;      // 直近 10 回（0 円も 1 回）
   for(int a = nc - 1; a >= 0 && rn < 10; a--) { rn++; if(g_pnl[idx[a]] > 0) rw++; }
   Agg add = {0};           // 負けで終わったポジションを持ったまま入った回
   for(int a = 0; a < nc; a++)
   {
      int i = idx[a];
      for(int b = 0; b < nc; b++)
      {
         int o = idx[b];
         if(o != i && g_open[o] < g_open[i] && g_open[i] < g_close[o] && g_pnl[o] < 0) { AggAdd(add, g_pnl[i]); break; }
      }
   }
   // 今持っている物: 含み損への追加と、いつもより大きいロットと、持っている時間
   string alarm = "";
   long holdMax = 0; string holdSym = "";
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PositionGetTicket(i) == 0) continue;
      long held = (long)now - PositionGetInteger(POSITION_TIME_MSC) / 1000;
      if(held > holdMax) { holdMax = held; holdSym = PositionGetString(POSITION_SYMBOL); }
   }
   int np = PositionsTotal();
   for(int i = 0; i < np && alarm == ""; i++)
   {
      if(PositionGetTicket(i) == 0) continue;
      long ti = PositionGetInteger(POSITION_TIME_MSC);
      string si = PositionGetString(POSITION_SYMBOL);
      double vi = PositionGetDouble(POSITION_VOLUME);
      // その銘柄のいつものロット: 前の日までの中央値。前の日に 5 回未満の銘柄だけ、今日の中央値（5 回以上）で代える
      double med = BaseLot(si);
      if(med <= 0)
      {
         double vs[]; int m = 0;
         for(int a = 0; a < nc; a++) if(g_sym[idx[a]] == si) { ArrayResize(vs, m + 1); vs[m++] = g_vin[idx[a]]; }
         if(m >= 5) { ArraySort(vs); med = (m % 2 == 1) ? vs[m / 2] : (vs[m / 2 - 1] + vs[m / 2]) / 2; }
      }
      if(med > 0 && vi >= med * InpLotX - 1e-9) alarm = StringFormat("止まれ: %s %.2f は%.0f倍", Name(si), vi, vi / med);
      for(int j = 0; j < np && alarm == ""; j++)
      {
         if(j == i || PositionGetTicket(j) == 0) continue;
         if(PositionGetInteger(POSITION_TIME_MSC) < ti && PositionGetDouble(POSITION_PROFIT) < 0)
            alarm = "止まれ: 含み損に追加";
         PositionGetTicket(i);   // 選び直す
      }
   }
   color stC = C'60,60,60'; string stS = "落ち着いている";
   string warn = streak >= InpStreakWarn ? StringFormat("%d 連敗", streak) : "";
   if(holdMax > InpHoldWarn)   // 手法は小さく速く取る形。1 分を超えて持った物は 12/14・12/15 で大きく負けていた
      warn += warn == "" ? StringFormat("%s %d秒 持っている", Name(holdSym), (int)holdMax) : StringFormat("・%d秒 持っている", (int)holdMax);
   if(warn != "") { stC = C'150,110,20'; stS = "注意: " + warn; }
   if(streak >= InpStreakStop) { stC = C'170,40,40'; stS = StringFormat("止まれ: %d 連敗", streak); }
   if(alarm != "") { stC = C'170,40,40'; stS = alarm; }

   double open = 0; int nOpen = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) > 0) { open += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP); nOpen++; }

   // ---- 描く ----
   // 左の列は狭い（全角 16 字ほど）ので、1 行に 1 つずつ縦に並べる。左右に 2 つ並べると重なる（2026-12-15）
   ArrayResize(g_used, 0);
   if(g_W <= 0) ReadSize();
   int W = g_W, H = g_H;
   int fs = InpFontSize, lh = Px(fs * 2 + 2), pad = Px(4);
   int w = W - Px(8), x0 = Px(4), xl = x0 + pad * 2, xr = x0 + w - pad * 2;
   int bh = Px(fs * 2 + 6);
   int nrow = ArraySize(syms) + 2;
   int total = pad + lh + bh + Px(4) + lh * (3 + (add.n ? 1 : 0)) + Px(6) + Px(fs * 3) + lh * 5 + Px(4) + lh * (nrow + 1) + pad;
   int y = StackTop(H) - total - Px(6);
   Rect(PFX + "bg", x0, y, w, total, C'22,22,22');
   int yy = y + pad;
   Text(PFX + "hd", xl - pad, yy, "今日の成績（7:00 から）", C'150,150,150', fs - 1, false, "日本時間 7:00 から、閉じ終わったポジションを 1 回と数える");
   yy += lh;
   Rect(PFX + "st", x0 + pad, yy, w - pad * 2, bh, stC);
   Text(PFX + "stt", xl, yy + Px(3), stS, C'245,245,245', fs, false,
        StringFormat("黄: %d 連敗以上・今のポジションを %d 秒より長く持っている / 赤: %d 連敗以上・含み損のポジションを持ったまま別のポジションを建てた・その銘柄のいつも（前の %d 日の中央値）の %.0f 倍以上のロット",
                     InpStreakWarn, InpHoldWarn, InpStreakStop, InpLotDays, InpLotX));
   yy += bh + Px(4);
   Text(PFX + "s1", xl, yy, StringFormat("連敗 %d（今日の最長 %d）", streak, maxStreak),
        streak >= InpStreakWarn ? C'255,190,80' : C'210,210,210', fs, false, "0 円の決済は数えない");
   yy += lh;
   Text(PFX + "s1r", xl, yy, rn ? StringFormat("直近 %d 回  %d勝 %d敗", rn, rw, rn - rw) : "直近 0 回",
        (rn >= 10 && rw * 2 < rn) ? C'255,190,80' : C'210,210,210', fs, false, "直近 10 回で勝ちが半分未満なら黄");
   yy += lh;
   Text(PFX + "s2", xl, yy, StringFormat("含み損に追加 %d回", add.n), add.n ? PnlColor(add.pnl) : C'210,210,210', fs, false,
        "負けで終わったポジションを持っている間に、別のポジションを建てた回");
   yy += lh;
   if(add.n)
   {
      Text(PFX + "s2b", xl + Px(fs), yy, StringFormat("勝率 %s  %s", Pct(add), Yen(add.pnl)), PnlColor(add.pnl), fs);
      yy += lh;
   }
   yy += Px(6);
   Text(PFX + "pnl", xl, yy, Yen(all.pnl), PnlColor(all.pnl), fs + 6);
   yy += Px(fs * 3);
   double avgW = all.w ? all.sw / all.w : 0, avgL = all.nl ? all.sl / all.nl : 0;
   string payoff = (all.w && all.nl) ? DoubleToString(avgW / -avgL, 2) : "-";
   string pf = all.nl ? DoubleToString(all.sw / -all.sl, 2) : (all.w ? "∞" : "-");
   Text(PFX + "cnt", xl, yy, StringFormat("%d回  勝率 %s", all.n, Pct(all)), C'235,235,235', fs);
   yy += lh;
   Text(PFX + "l1", xl, yy, "平均の勝ち " + Yen(avgW), C'210,210,210', fs, false, "勝った回の平均（0 円は数えない）");
   yy += lh;
   Text(PFX + "l1b", xl, yy, "平均の負け " + Yen(avgL), C'210,210,210', fs, false, "負けた回の平均（0 円は数えない）");
   yy += lh;
   Text(PFX + "l1r", xl, yy, "ペイオフ " + payoff + "   PF " + pf, C'235,235,235', fs, false,
        "ペイオフレシオ＝平均の勝ち ÷ 平均の負け / PF（プロフィットファクター）＝勝ちの合計 ÷ 負けの合計");
   yy += lh;
   Text(PFX + "l2", xl, yy, StringFormat("期待値 %s/回", Yen(all.n ? all.pnl / all.n : 0)), all.n ? PnlColor(all.pnl) : C'210,210,210', fs, false,
        "1 回あたりの平均の損益");
   yy += lh + Px(4);
   // 表: 名前 | 回数 | 勝率 | 損益。列の位置は文字の幅を測って右から決める
   int wP = TW("損益", fs - 1);
   for(int s = 0; s < nrow; s++)
   {
      Agg a = s < ArraySize(syms) ? bySym[s] : (s == ArraySize(syms) ? buy : sell);
      wP = MathMax(wP, TW(Yen(a.pnl), fs));
   }
   int c2 = xr - wP - Px(8), c1 = c2 - TW("100%", fs) - Px(8);
   Text(PFX + "th0", xl, yy, nOpen ? StringFormat("含み %s", Yen(open)) : " ", PnlColor(open), fs - 1, false,
        nOpen ? StringFormat("今持っている %d 件の含み損益", nOpen) : "");
   Text(PFX + "th1", c1, yy, "回数", C'130,130,130', fs - 1, true);
   Text(PFX + "th2", c2, yy, "勝率", C'130,130,130', fs - 1, true);
   Text(PFX + "th3", xr, yy, "損益", C'130,130,130', fs - 1, true);
   yy += lh;
   for(int s = 0; s < nrow; s++)
   {
      string nm; Agg a;
      if(s < ArraySize(syms)) { nm = Name(syms[s]); a = bySym[s]; }
      else if(s == ArraySize(syms)) { nm = "買い"; a = buy; }
      else { nm = "売り"; a = sell; }
      string r = PFX + "r" + (string)s;
      Text(r + "a", xl, yy, nm, s < ArraySize(syms) ? C'230,230,230' : C'170,170,170', fs);
      Text(r + "b", c1, yy, (string)a.n, C'230,230,230', fs, true);
      Text(r + "c", c2, yy, Pct(a), C'230,230,230', fs, true);
      Text(r + "d", xr, yy, Yen(a.pnl), PnlColor(a.pnl), fs, true);
      yy += lh;
   }
   // 使わなくなった行を消す。チャートの全部品を回すと 1 個ごとに MT5 を待つので、前回出した物と比べる
   bool gone = false;
   for(int i = 0; i < ArraySize(g_prevUsed); i++)
   {
      bool used = false;
      for(int j = 0; j < ArraySize(g_used); j++) if(g_used[j] == g_prevUsed[i]) { used = true; break; }
      if(!used) { ObjectDelete(0, g_prevUsed[i]); gone = true; }
   }
   ArrayCopy(g_prevUsed, g_used);
   ArrayResize(g_prevUsed, ArraySize(g_used));
   if(gone) { g_sent.Clear(); g_dirty = true; }   // 消した部品の覚えも消す（次の描画で全部送り直す。行の数が変わった時だけ）
   Redraw();
}

int OnInit()
{
   int dpi = TerminalInfoInteger(TERMINAL_SCREEN_DPI);
   g_k = (dpi > 96) ? dpi / 96.0 : 1.0;
   string c = AccountInfoString(ACCOUNT_CURRENCY);
   g_cur = (c == "JPY") ? "円" : " " + c;
   EventSetTimer(1);
   Draw();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); g_sent.Clear(); ChartRedraw(0); }
void OnTimer() { DG_MARK("TodayStats.OnTimer"); Draw(); }
void OnChartEvent(const int id, const long &lp, const double &dp, const string &sp) { DG_MARK("TodayStats.OnChartEvent"); if(id == CHARTEVENT_CHART_CHANGE) { ReadSize(); g_stack = -1; Draw(); } }
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { DG_MARK("TodayStats.OnCalculate"); return rates_total; }
