//+------------------------------------------------------------------+
//| TodayStats.mq5 — 今日の成績（左の列。相場の状態・理由ボタンの上） |
//|  取引日は日本時間 7:00 から（サーバー時刻 InpDayStart 時）。         |
//|  取引日の中で建てて、閉じ終わったポジションを 1 回と数える。         |
//|  損益はブローカーの数字（損益＋手数料＋スワップ＋fee）を足すだけ。  |
//|  復習（tradelog の mt5:review）と同じ数え方。売買はしない           |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.00"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input int    InpDayStart  = 22;    // 取引日の始まり（サーバー時刻の時。Exness は GMT+0 なので 22 = 日本時間 7:00）
input int    InpStreakWarn = 3;    // この連敗で黄（注意）
input int    InpStreakStop = 5;    // この連敗で赤（止まれ）
input double InpLotX       = 3.0;  // 持っているロットが今日のいつもの何倍で赤か
input int    InpFontSize  = 9;
input string InpFont      = "Meiryo UI";

#define PFX "TS_"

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

string g_used[];
void Text(string name, int x, int y, string s, color c, int size, bool right = false, string tip = "")
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
   }
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, right ? ANCHOR_RIGHT_UPPER : ANCHOR_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, size);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetString(0, name, OBJPROP_TEXT, s);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip == "" ? "\n" : tip);
   int k = ArraySize(g_used); ArrayResize(g_used, k + 1); g_used[k] = name;
}

string Short(string s) { if(StringLen(s) > 1 && StringSubstr(s, StringLen(s) - 1) == "m") return StringSubstr(s, 0, StringLen(s) - 1); return s; }

// 他の部品（理由ボタン・相場の状態）の上端。無ければ下端
int StackTop(int H)
{
   int top = H;
   string names[] = { "ER_hd", "MG_bg" };
   for(int i = 0; i < ArraySize(names); i++)
      if(ObjectFind(0, names[i]) >= 0) top = MathMin(top, (int)ObjectGetInteger(0, names[i], OBJPROP_YDISTANCE));
   return top;
}

void Draw()
{
   // ---- 集める ----
   ArrayResize(g_pid, 0); ArrayResize(g_sym, 0); ArrayResize(g_side, 0); ArrayResize(g_vin, 0);
   ArrayResize(g_vout, 0); ArrayResize(g_pnl, 0); ArrayResize(g_hasIn, 0); ArrayResize(g_open, 0); ArrayResize(g_close, 0);
   datetime from = DayStart(), now = TimeTradeServer();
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
   // 今持っている物: 含み損への追加と、いつもより大きいロット
   string alarm = "";
   int np = PositionsTotal();
   for(int i = 0; i < np && alarm == ""; i++)
   {
      if(PositionGetTicket(i) == 0) continue;
      long ti = PositionGetInteger(POSITION_TIME_MSC);
      string si = PositionGetString(POSITION_SYMBOL);
      double vi = PositionGetDouble(POSITION_VOLUME);
      // その銘柄の今日のロットの中央値
      double vs[]; int m = 0;
      for(int a = 0; a < nc; a++) if(g_sym[idx[a]] == si) { ArrayResize(vs, m + 1); vs[m++] = g_vin[idx[a]]; }
      if(m >= 5)
      {
         ArraySort(vs);
         double med = (m % 2 == 1) ? vs[m / 2] : (vs[m / 2 - 1] + vs[m / 2]) / 2;
         if(med > 0 && vi >= med * InpLotX) alarm = StringFormat("止まれ: %s %.2f ロットはいつもの %.0f 倍", Short(si), vi, vi / med);
      }
      for(int j = 0; j < np && alarm == ""; j++)
      {
         if(j == i || PositionGetTicket(j) == 0) continue;
         if(PositionGetInteger(POSITION_TIME_MSC) < ti && PositionGetDouble(POSITION_PROFIT) < 0)
            alarm = "止まれ: 含み損のポジションに追加している";
         PositionGetTicket(i);   // 選び直す
      }
   }
   color stC = C'60,60,60'; string stS = "落ち着いている";
   if(streak >= InpStreakWarn) { stC = C'150,110,20'; stS = StringFormat("注意: %d 連敗", streak); }
   if(streak >= InpStreakStop) { stC = C'170,40,40'; stS = StringFormat("止まれ: %d 連敗。手法どおりならめったに起きない", streak); }
   if(alarm != "") { stC = C'170,40,40'; stS = alarm; }

   double open = 0; int nOpen = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) > 0) { open += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP); nOpen++; }

   // ---- 描く ----
   ArrayResize(g_used, 0);
   int W = (int)ChartGetInteger(0, CHART_WIDTH_IN_PIXELS, 0);
   int H = (int)ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0);
   int fs = InpFontSize, lh = Px(fs * 2 + 2), pad = Px(4);
   int w = W - Px(8), x0 = Px(4), xl = x0 + pad * 2, xr = x0 + w - pad * 2;
   int bh = Px(fs * 2 + 6);
   int total = pad + lh + bh + Px(4) + lh * 2 + Px(6) + Px(fs * 3) + lh * 2 + Px(4) + lh * (ArraySize(syms) + 3) + pad;
   int y = StackTop(H) - total - Px(6);
   Rect(PFX + "bg", x0, y, w, total, C'22,22,22');
   int yy = y + pad;
   Text(PFX + "hd", xl - pad, yy, "今日の成績（日本時間 7:00 から・閉じた分）", C'150,150,150', fs - 1);
   yy += lh;
   Rect(PFX + "st", x0 + pad, yy, w - pad * 2, bh, stC);
   Text(PFX + "stt", xl, yy + Px(3), stS, C'245,245,245', fs + 1);
   yy += bh + Px(4);
   Text(PFX + "s1", xl, yy, StringFormat("今の連敗 %d  （今日の最長 %d）", streak, maxStreak),
        streak >= InpStreakWarn ? C'255,190,80' : C'210,210,210', fs, false, "0 円の決済は数えない");
   Text(PFX + "s1r", xr, yy, rn ? StringFormat("直近%d回 %d勝%d敗", rn, rw, rn - rw) : "", (rn >= 10 && rw * 2 < rn) ? C'255,190,80' : C'210,210,210', fs, true,
        "直近 10 回で勝ちが半分未満なら黄");
   yy += lh;
   Text(PFX + "s2", xl, yy, add.n ? StringFormat("負けを抱えたまま追加 %d回  勝率 %s  %s", add.n, Pct(add), Yen(add.pnl)) : "負けを抱えたまま追加 0回",
        add.n ? PnlColor(add.pnl) : C'210,210,210', fs, false, "負けで終わったポジションを持っている間に、別のポジションを建てた回");
   yy += lh + Px(6);
   Text(PFX + "pnl", xl, yy, Yen(all.pnl), PnlColor(all.pnl), fs + 6);
   Text(PFX + "cnt", xr, yy + Px(4), StringFormat("%d回  勝率 %s", all.n, Pct(all)), C'235,235,235', fs + 1, true);
   yy += Px(fs * 3);
   double avgW = all.w ? all.sw / all.w : 0, avgL = all.nl ? all.sl / all.nl : 0;
   string payoff = (all.w && all.nl) ? DoubleToString(avgW / -avgL, 2) : "-";
   string pf = all.nl ? DoubleToString(all.sw / -all.sl, 2) : (all.w ? "∞" : "-");
   Text(PFX + "l1", xl, yy, StringFormat("平均 勝ち %s / 負け %s", Yen(avgW), Yen(avgL)), C'210,210,210', fs, false,
        "勝った回の平均と、負けた回の平均（0 円は数えない）");
   Text(PFX + "l1r", xr, yy, "ペイオフ " + payoff, C'235,235,235', fs, true, "ペイオフレシオ＝平均の勝ち ÷ 平均の負け");
   yy += lh;
   Text(PFX + "l2", xl, yy, StringFormat("期待値 %s/回", Yen(all.n ? all.pnl / all.n : 0)), all.n ? PnlColor(all.pnl) : C'210,210,210', fs, false,
        "1 回あたりの平均の損益");
   Text(PFX + "l2r", xr, yy, "PF " + pf, C'235,235,235', fs, true, "プロフィットファクター＝勝ちの合計 ÷ 負けの合計");
   yy += lh + Px(4);
   // 表: 名前 | 回数 | 勝率 | 損益
   int c1 = xr - Px(fs * 14), c2 = xr - Px(fs * 9);
   Text(PFX + "th0", xl, yy, nOpen ? StringFormat("含み %s（%d件）", Yen(open), nOpen) : "", PnlColor(open), fs - 1);
   Text(PFX + "th1", c1, yy, "回数", C'130,130,130', fs - 1, true);
   Text(PFX + "th2", c2, yy, "勝率", C'130,130,130', fs - 1, true);
   Text(PFX + "th3", xr, yy, "損益", C'130,130,130', fs - 1, true);
   yy += lh;
   for(int s = 0; s < ArraySize(syms) + 2; s++)
   {
      string nm; Agg a;
      if(s < ArraySize(syms)) { nm = Short(syms[s]); a = bySym[s]; }
      else if(s == ArraySize(syms)) { nm = "買い"; a = buy; }
      else { nm = "売り"; a = sell; }
      string r = PFX + "r" + (string)s;
      Text(r + "a", xl, yy, nm, s < ArraySize(syms) ? C'230,230,230' : C'170,170,170', fs);
      Text(r + "b", c1, yy, (string)a.n, C'230,230,230', fs, true);
      Text(r + "c", c2, yy, Pct(a), C'230,230,230', fs, true);
      Text(r + "d", xr, yy, Yen(a.pnl), PnlColor(a.pnl), fs, true);
      yy += lh;
   }
   // 使わなくなった行を消す
   for(int i = ObjectsTotal(0, 0, -1) - 1; i >= 0; i--)
   {
      string n = ObjectName(0, i, 0, -1);
      if(StringFind(n, PFX) != 0 || n == PFX + "bg" || n == PFX + "st") continue;
      bool used = false;
      for(int j = 0; j < ArraySize(g_used); j++) if(g_used[j] == n) { used = true; break; }
      if(!used) ObjectDelete(0, n);
   }
   ChartRedraw(0);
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

void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); ChartRedraw(0); }
void OnTimer() { Draw(); }
void OnChartEvent(const int id, const long &lp, const double &dp, const string &sp) { if(id == CHARTEVENT_CHART_CHANGE) Draw(); }
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { return rates_total; }
