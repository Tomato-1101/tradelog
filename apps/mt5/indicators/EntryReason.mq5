//+------------------------------------------------------------------+
//| EntryReason.mq5 — 入った直後に「なぜ入ったか」をボタン 1 回で残す   |
//|  左の列のチャートに付ける（MarketGauge の上に並ぶ）。               |
//|  押すと、直前 InpWindowSec 秒に建てたポジション（まだ理由が無い物。 |
//|  全部付いていたら付け直し）に、その理由を付ける。                   |
//|  記録先: MQL5\Files\tradelog\entry_reasons.csv                      |
//|  （tradelog の scripts/mt5.sh export が一緒に取ってきて、復習で     |
//|   理由ごとの成績を出す）。売買はしない                              |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.00"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input string InpReasons   = "オシの勢い,線タッチ逆張り,押し目・戻り,キリ番で反発,キリ番を抜け,高安の攻防,なんとなく"; // ボタン（, 区切り）
input int    InpWindowSec = 90;    // 何秒前までの入りに付けるか
input int    InpBottom    = 140;   // チャートの下端からの距離（MarketGauge の高さ分）
input int    InpCols      = 2;     // ボタンの列の数
input int    InpFontSize  = 9;
input string InpFont      = "Meiryo UI";

#define PFX  "ER_"
#define FILE "tradelog\\entry_reasons.csv"

string g_rs[];
double g_k = 1.0;
int Px(int v) { return (int)MathRound(v * g_k); }

string g_tagPos[];   // 理由を付けたポジション ID
string g_tagWhy[];

int FindTag(string pos) { for(int i = ArraySize(g_tagPos) - 1; i >= 0; i--) if(g_tagPos[i] == pos) return i; return -1; }
void SetTag(string pos, string why)
{
   int i = FindTag(pos);
   if(i < 0) { i = ArraySize(g_tagPos); ArrayResize(g_tagPos, i + 1); ArrayResize(g_tagWhy, i + 1); g_tagPos[i] = pos; }
   g_tagWhy[i] = why;
}

void LoadTags()
{
   ArrayResize(g_tagPos, 0); ArrayResize(g_tagWhy, 0);
   int h = FileOpen(FILE, FILE_READ | FILE_TXT | FILE_SHARE_READ | FILE_SHARE_WRITE, 0, CP_UTF8);
   if(h == INVALID_HANDLE) return;
   while(!FileIsEnding(h))
   {
      string ln = FileReadString(h), f[];
      if(StringSplit(ln, ',', f) >= 4 && f[0] != "position_id") SetTag(f[0], f[3]);
   }
   FileClose(h);
}

bool Append(string line)
{
   bool isNew = !FileIsExist(FILE);
   int h = FileOpen(FILE, FILE_READ | FILE_WRITE | FILE_TXT | FILE_SHARE_READ, 0, CP_UTF8);
   if(h == INVALID_HANDLE) { Print("EntryReason: 書けない ", GetLastError()); return false; }
   FileSeek(h, 0, SEEK_END);
   if(isNew) FileWriteString(h, "position_id,deal_time_msc,symbol,reason,tagged_at\r\n");
   FileWriteString(h, line + "\r\n");
   FileClose(h);
   return true;
}

// 直前 sec 秒の建て（DEAL_ENTRY_IN の買い・売り）。新しい順
int RecentEntries(int sec, ulong &tk[])
{
   ArrayResize(tk, 0);
   datetime now = TimeTradeServer();
   if(!HistorySelect(now - sec - 5, now + 60)) return 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
   {
      ulong t = HistoryDealGetTicket(i);
      if(HistoryDealGetInteger(t, DEAL_ENTRY) != DEAL_ENTRY_IN) continue;
      long ty = HistoryDealGetInteger(t, DEAL_TYPE);
      if(ty != DEAL_TYPE_BUY && ty != DEAL_TYPE_SELL) continue;
      if((datetime)HistoryDealGetInteger(t, DEAL_TIME) < now - sec) continue;
      int n = ArraySize(tk); ArrayResize(tk, n + 1); tk[n] = t;
   }
   return ArraySize(tk);
}

void Tag(string why)
{
   ulong tk[];
   int n = RecentEntries(InpWindowSec, tk);
   if(n == 0) { Status(StringFormat("直前 %d 秒に入りが無い", InpWindowSec), C'255,170,60'); return; }
   bool anyFree = false;
   for(int i = 0; i < n; i++) if(FindTag((string)HistoryDealGetInteger(tk[i], DEAL_POSITION_ID)) < 0) anyFree = true;
   int done = 0;
   for(int i = 0; i < n; i++)
   {
      string pos = (string)HistoryDealGetInteger(tk[i], DEAL_POSITION_ID);
      if(anyFree && FindTag(pos) >= 0) continue;   // まだ理由の無い物があれば、それだけに付ける
      string line = StringFormat("%s,%I64d,%s,%s,%s", pos, HistoryDealGetInteger(tk[i], DEAL_TIME_MSC),
                                 HistoryDealGetString(tk[i], DEAL_SYMBOL), why, TimeToString(TimeTradeServer(), TIME_DATE | TIME_SECONDS));
      if(Append(line)) { SetTag(pos, why); done++; }
   }
   Draw();
}

string g_msg = ""; color g_msgC = clrNONE; uint g_msgAt = 0;
void Status(string s, color c) { g_msg = s; g_msgC = c; g_msgAt = GetTickCount(); Draw(); }

void Label(string name, int x, int y, string s, color c)
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, InpFontSize);
   }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetString(0, name, OBJPROP_TEXT, s);
}

void Button(string name, int x, int y, int w, int h, string s, bool on)
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_BUTTON, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, InpFontSize);
      ObjectSetInteger(0, name, OBJPROP_BORDER_COLOR, C'60,60,60');
   }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, name, OBJPROP_YSIZE, h);
   ObjectSetString(0, name, OBJPROP_TEXT, s);
   ObjectSetInteger(0, name, OBJPROP_BGCOLOR, on ? C'40,90,150' : C'38,38,38');
   ObjectSetInteger(0, name, OBJPROP_COLOR, on ? C'240,240,240' : C'220,220,220');
   ObjectSetInteger(0, name, OBJPROP_STATE, false);
}

void Draw()
{
   int W = (int)ChartGetInteger(0, CHART_WIDTH_IN_PIXELS, 0);
   int H = (int)ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0);
   int n = ArraySize(g_rs), cols = MathMax(1, InpCols), rows = (n + cols - 1) / cols;
   int bh = Px(InpFontSize * 2 + 4), gap = Px(3), x0 = Px(4), w = W - Px(8);
   int lh = Px(InpFontSize * 2 + 4);
   int top = H - Px(InpBottom) - (lh + rows * (bh + gap));

   // 直前の入りと、その理由
   ulong tk[];
   string why = "";
   string head;
   color hc = C'150,150,150';
   if(RecentEntries(InpWindowSec, tk) > 0)
   {
      ulong t = tk[0];
      string pos = (string)HistoryDealGetInteger(t, DEAL_POSITION_ID);
      int k = FindTag(pos);
      why = k >= 0 ? g_tagWhy[k] : "";
      string side = HistoryDealGetInteger(t, DEAL_TYPE) == DEAL_TYPE_BUY ? "買" : "売";
      head = StringFormat("入り %s %s %s ×%d → %s", TimeToString((datetime)HistoryDealGetInteger(t, DEAL_TIME), TIME_SECONDS),
                          HistoryDealGetString(t, DEAL_SYMBOL), side, ArraySize(tk), why == "" ? "理由を押す" : why);
      hc = why == "" ? C'255,170,60' : C'150,150,150';
   }
   else head = "入りの理由（入った直後に押す）";
   if(g_msg != "" && GetTickCount() - g_msgAt < 3000) { head = g_msg; hc = g_msgC; }
   Label(PFX + "hd", x0, top, head, hc);

   int bw = (w - gap * (cols - 1)) / cols;
   for(int i = 0; i < n; i++)
   {
      int r = i / cols, c = i % cols;
      Button(PFX + "b" + (string)i, x0 + c * (bw + gap), top + lh + r * (bh + gap), bw, bh, g_rs[i], g_rs[i] == why);
   }
   ChartRedraw(0);
}

int OnInit()
{
   int dpi = TerminalInfoInteger(TERMINAL_SCREEN_DPI);
   g_k = (dpi > 96) ? dpi / 96.0 : 1.0;
   int n = StringSplit(InpReasons, ',', g_rs);
   for(int i = 0; i < n; i++) { StringTrimLeft(g_rs[i]); StringTrimRight(g_rs[i]); }
   FolderCreate("tradelog");
   LoadTags();
   EventSetTimer(1);
   Draw();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); ChartRedraw(0); }
void OnTimer() { Draw(); }
void OnChartEvent(const int id, const long &lp, const double &dp, const string &sp)
{
   if(id == CHARTEVENT_CHART_CHANGE) { Draw(); return; }
   if(id != CHARTEVENT_OBJECT_CLICK || StringFind(sp, PFX + "b") != 0) return;
   int i = (int)StringToInteger(StringSubstr(sp, StringLen(PFX) + 1));
   if(i >= 0 && i < ArraySize(g_rs)) Tag(g_rs[i]);
}
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { return rates_total; }
