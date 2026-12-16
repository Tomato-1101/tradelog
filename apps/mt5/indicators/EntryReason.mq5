//+------------------------------------------------------------------+
//| EntryReason.mq5 — 入った直後に「なぜ入ったか」をボタン 1 回で残す   |
//|  左の列のチャートに付ける（MarketGauge の上に並ぶ）。               |
//|  「自由に書く」で開く窓（tools\note_input.py）に文字数の制限なしで  |
//|  書いて Ctrl+Enter でも、押した時の直前の入りに付く。入りが無ければ  |
//|  押した時刻付きのメモとして entry_notes.csv に残す（12-16）          |
//|  押すと、直前 InpWindowSec 秒に建てたポジション（まだ理由が無い物。 |
//|  全部付いていたら付け直し）に、その理由を付ける。                   |
//|  記録先: MQL5\Files\tradelog\entry_reasons.csv                      |
//|  （tradelog の scripts/mt5.sh export が一緒に取ってきて、復習で     |
//|   理由ごとの成績を出す）。売買はしない                              |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.03"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0
#include <DiagMark.mqh>   // 診断（2026-12-16）: 止まった時にどの処理の中かを残す

input string InpReasons   = "オシの勢い,線タッチ逆張り,押し目・戻り,キリ番で反発,キリ番を抜け,高安の攻防,なんとなく"; // ボタン（, 区切り）
input int    InpWindowSec = 90;    // 何秒前までの入りに付けるか
input int    InpBottom    = 140;   // チャートの下端からの距離（MarketGauge の高さ分）
input int    InpCols      = 2;     // ボタンの列の数
input int    InpFontSize  = 9;
input string InpFont      = "Meiryo UI";

#define PFX  "ER_"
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
#define FILE "tradelog\\entry_reasons.csv"
#define NOTES "tradelog\\entry_notes.csv"

string g_rs[];
double g_k = 1.0;
int Px(int v) { return (int)MathRound(v * g_k); }

string g_tagPos[];   // 理由を付けたポジション ID
string g_tagWhy[];

int FindStr(const string &a[], string v) { for(int i = ArraySize(a) - 1; i >= 0; i--) if(a[i] == v) return i; return -1; }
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
   uint w = FileWriteString(h, line + "\r\n");
   FileClose(h);
   return w > 0;
}

// 直前 sec 秒の建て（DEAL_ENTRY_IN の買い・売り）。新しい順
int RecentEntries(int sec, ulong &tk[])
{
   ArrayResize(tk, 0);
   datetime now = TimeTradeServer();
   if(!HistorySelect(now - sec - 5, now + 60)) return -1;   // 読めない（入り無しの 0 と分ける）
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

int Tag(string why)
{
   ulong tk[];
   int n = RecentEntries(InpWindowSec, tk);
   if(n < 0) { Status("取引の履歴を読めない（もう一度押す）", C'255,100,100'); return 0; }
   if(n == 0) { Status(StringFormat("直前 %d 秒に入りが無い", InpWindowSec), C'255,170,60'); return 0; }
   bool anyFree = false;
   for(int i = 0; i < n; i++) if(FindTag((string)HistoryDealGetInteger(tk[i], DEAL_POSITION_ID)) < 0) anyFree = true;
   int done = 0, want = 0;
   for(int i = 0; i < n; i++)
   {
      string pos = (string)HistoryDealGetInteger(tk[i], DEAL_POSITION_ID);
      if(anyFree && FindTag(pos) >= 0) continue;   // まだ理由の無い物があれば、それだけに付ける
      want++;
      string line = StringFormat("%s,%I64d,%s,%s,%s", pos, HistoryDealGetInteger(tk[i], DEAL_TIME_MSC),
                                 HistoryDealGetString(tk[i], DEAL_SYMBOL), why, TimeToString(TimeTradeServer(), TIME_DATE | TIME_SECONDS));
      if(Append(line)) { SetTag(pos, why); done++; }
   }
   Draw();
   if(done < want) Status(StringFormat("理由を書けない %d/%d 件", want - done, want), C'255,100,100');
   return done;
}

// サーバー時刻 → 日本時間（パソコンの時計との差を 1 時間単位で）
int JstOff() { return (int)MathRound((double)(TimeLocal() - TimeTradeServer()) / 3600.0) * 3600; }
// 左の列は狭いので、銘柄は相場の状態（MarketGauge）と同じ短い名前で出す
string Name(string s)
{
   if(StringFind(s, "XAU") == 0) return "金";
   if(StringFind(s, "USTEC") == 0) return "ナスダック";
   if(StringFind(s, "BTC") == 0) return "BTC";
   if(StringFind(s, "JP225") == 0) return "日経";
   return s;
}

string g_msg = ""; color g_msgC = clrNONE; uint g_msgAt = 0;
void Status(string s, color c) { g_msg = s; g_msgC = c; g_msgAt = GetTickCount(); Draw(); }

void Label(string name, int x, int y, string s, color c)
{
   if(Made(name))
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, InpFontSize);
   }
   SetI(name, OBJPROP_XDISTANCE, x);
   SetI(name, OBJPROP_YDISTANCE, y);
   SetI(name, OBJPROP_COLOR, c);
   SetS(name, OBJPROP_TEXT, s);
}

void Button(string name, int x, int y, int w, int h, string s, bool on)
{
   if(Made(name))
   {
      ObjectCreate(0, name, OBJ_BUTTON, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
      ObjectSetString(0, name, OBJPROP_FONT, InpFont);
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, InpFontSize);
      ObjectSetInteger(0, name, OBJPROP_BORDER_COLOR, C'60,60,60');
   }
   SetI(name, OBJPROP_XDISTANCE, x);
   SetI(name, OBJPROP_YDISTANCE, y);
   SetI(name, OBJPROP_XSIZE, w);
   SetI(name, OBJPROP_YSIZE, h);
   SetS(name, OBJPROP_TEXT, s);
   SetI(name, OBJPROP_BGCOLOR, on ? C'40,90,150' : C'38,38,38');
   SetI(name, OBJPROP_COLOR, on ? C'240,240,240' : C'220,220,220');
   SetI(name, OBJPROP_STATE, false);
}

// 直前に入りが無い時: 書いた時刻（サーバーと日本時間）と一緒にメモに残す
bool Note(string t, datetime at)
{
   bool isNew = !FileIsExist(NOTES);
   int h = FileOpen(NOTES, FILE_READ | FILE_WRITE | FILE_TXT | FILE_SHARE_READ, 0, CP_UTF8);
   if(h == INVALID_HANDLE) { Status("メモを書けない " + (string)GetLastError(), C'255,100,100'); return false; }
   FileSeek(h, 0, SEEK_END);
   if(isNew) FileWriteString(h, "noted_at,noted_at_jst,symbol,text\r\n");
   datetime now = at > 0 ? at : TimeTradeServer();
   uint w = FileWriteString(h, StringFormat("%s,%s,%s,%s\r\n", TimeToString(now, TIME_DATE | TIME_SECONDS),
                            TimeToString(now + JstOff(), TIME_DATE | TIME_SECONDS), _Symbol, t));
   FileClose(h);
   if(w == 0) { Status("メモを書けない（書き直し中）", C'255,100,100'); return false; }
   Status("メモを残した " + TimeToString(now + JstOff(), TIME_MINUTES), C'90,210,130');
   return true;
}

// 自由に書く窓（tools\note_input.py）: MT5 の入力欄は 63 文字までしか入らないので、
// 「自由に書く」ボタンで別の窓を開いて書く（2026-12-16 本人「文字入力は無制限にできたらいい」。MT5 の入力欄は消した）。
// 押す → 付ける先（直前 InpWindowSec 秒の入り）をここで決め、頼みの番号を REQ に書く → 窓の係が REQ を消して窓を開く
// → Ctrl+Enter で note_res_<番号>.txt に 1 行（Esc は空のファイル = やめた）→ 1 秒ごとに読み、保存できてから消す。
// 書いている間に別の入りがあっても、そちらには付けない。番号ごとのファイルなので、別のチャートの頼みや前の文を取り違えない
#define REQ "tradelog\\note_req.txt"
string   g_pTok = "";                 // 窓に頼んでいる番号（空 = 頼んでいない）
string   g_pPos[], g_pSym[]; long g_pMsc[]; bool g_pDone[];   // 付ける先と、書き終えたか
datetime g_pAt = 0;                   // 押したサーバー時刻（入りが無い時のメモの時刻）
string   g_doneTok[];                 // 保存し終えた番号（ファイルを消せずに残っても 2 度書かない）
uint     g_longAt = 0;                // 窓を頼んだ時（窓の係が動いているかを見る）

// 付ける先を決める。まだ理由の無い入りがあればそれだけ、全部付いていたら全部（付け直し）。-1 = 履歴を読めない
int PickTargets()
{
   ArrayResize(g_pPos, 0); ArrayResize(g_pSym, 0); ArrayResize(g_pMsc, 0); ArrayResize(g_pDone, 0);
   ulong tk[];
   int n = RecentEntries(InpWindowSec, tk);
   if(n <= 0) return n;
   bool anyFree = false;
   for(int i = 0; i < n; i++) if(FindTag((string)HistoryDealGetInteger(tk[i], DEAL_POSITION_ID)) < 0) anyFree = true;
   for(int i = 0; i < n; i++)
   {
      string pos = (string)HistoryDealGetInteger(tk[i], DEAL_POSITION_ID);
      if(anyFree && FindTag(pos) >= 0) continue;
      int m = ArraySize(g_pPos);
      ArrayResize(g_pPos, m + 1); ArrayResize(g_pSym, m + 1); ArrayResize(g_pMsc, m + 1); ArrayResize(g_pDone, m + 1);
      g_pPos[m] = pos; g_pSym[m] = HistoryDealGetString(tk[i], DEAL_SYMBOL);
      g_pMsc[m] = HistoryDealGetInteger(tk[i], DEAL_TIME_MSC); g_pDone[m] = false;
   }
   return ArraySize(g_pPos);
}

void LongOpen()
{
   if(g_pTok == "")   // 窓が開いたまま押し直した時は、最初に決めた付ける先のまま
   {
      if(PickTargets() < 0) { Status("取引の履歴を読めない（もう一度押す）", C'255,100,100'); return; }
      g_pAt = TimeTradeServer();
      g_pTok = StringFormat("%I64d-%u", ChartID(), GetTickCount());
   }
   int h = FileOpen(REQ, FILE_WRITE | FILE_TXT | FILE_ANSI | FILE_SHARE_READ, 0, CP_UTF8);
   if(h == INVALID_HANDLE) { Status("窓を頼めない " + (string)GetLastError(), C'255,100,100'); return; }
   FileWriteString(h, g_pTok);
   FileClose(h);
   g_longAt = GetTickCount();
   int n = ArraySize(g_pPos);
   Status(n > 0 ? StringFormat("直前の入り %d 件の理由を書く", n) : "入りが無いので、時刻付きのメモを書く", C'150,150,150');
}

// 窓の文を保存する。全部書けたら true。書けなかった分は次の 1 秒で書き直す（書けた分は 2 度書かない）
bool SavePending(string t)
{
   int n = ArraySize(g_pPos);
   if(n == 0) return Note(t, g_pAt);
   int ok = 0;
   for(int i = 0; i < n; i++)
   {
      if(!g_pDone[i] && Append(StringFormat("%s,%I64d,%s,%s,%s", g_pPos[i], g_pMsc[i], g_pSym[i], t,
                                            TimeToString(TimeTradeServer(), TIME_DATE | TIME_SECONDS))))
      { SetTag(g_pPos[i], t); g_pDone[i] = true; }
      if(g_pDone[i]) ok++;
   }
   Draw();
   if(ok < n) { Status(StringFormat("理由を書けない %d/%d 件（書き直し中）", n - ok, n), C'255,100,100'); return false; }
   Status("理由を付けた", C'90,210,130');
   return true;
}

void LongPoll()
{
   if(g_longAt != 0 && GetTickCount() - g_longAt > 3000)
   {
      g_longAt = 0;
      if(FileIsExist(REQ))
      {
         FileDelete(REQ); g_pTok = "";   // 窓は開いていないので、次に押した時に付ける先を決め直す
         Status("書く窓の係が動いていない（tools\\install_binance_volume.ps1）", C'255,100,100');
      }
   }
   string name, names[];
   long fh = FileFindFirst("tradelog\\note_res_*.txt", name);
   if(fh == INVALID_HANDLE) return;
   do { int m = ArraySize(names); ArrayResize(names, m + 1); names[m] = name; } while(FileFindNext(fh, name));
   FileFindClose(fh);
   string mine = StringFormat("%I64d-", ChartID());
   for(int k = 0; k < ArraySize(names); k++)
   {
      string tok = StringSubstr(names[k], 9, StringLen(names[k]) - 13);   // note_res_<番号>.txt
      if(StringFind(tok, mine) != 0) continue;                           // 別のチャートの頼み
      string path = "tradelog\\" + names[k];
      if(FindStr(g_doneTok, tok) >= 0) { FileDelete(path); continue; }
      // 窓の係は UTF-8 で書く。MT5 は FILE_ANSI を付けないと UTF-16 として読むので付ける
      int h = FileOpen(path, FILE_READ | FILE_TXT | FILE_ANSI | FILE_SHARE_READ | FILE_SHARE_WRITE, 0, CP_UTF8);
      if(h == INVALID_HANDLE) continue;
      string t = "";
      while(!FileIsEnding(h)) t += (t == "" ? "" : " ") + FileReadString(h);
      FileClose(h);
      StringReplace(t, ",", "、"); StringReplace(t, "\r", " "); StringReplace(t, "\n", " ");
      StringTrimLeft(t); StringTrimRight(t);
      if(tok != g_pTok)
      {
         // 書いている間に MT5 やこの部品が付け直された（頼みを忘れた）: 今の時点で付ける先を決める
         if(t == "") { FileDelete(path); continue; }
         if(PickTargets() < 0) continue;
         g_pAt = TimeTradeServer(); g_pTok = tok;
      }
      if(t != "" && !SavePending(t)) continue;   // 書けなかった: ファイルを残して次の 1 秒で書き直す
      if(t == "") Status("書くのをやめた", C'150,150,150');
      int d = ArraySize(g_doneTok);
      if(d >= 50) { ArrayRemove(g_doneTok, 0, 1); d--; }
      ArrayResize(g_doneTok, d + 1); g_doneTok[d] = tok;
      FileDelete(path);
      g_pTok = "";
   }
}

void Draw()
{
   if(g_W <= 0) ReadSize();
   int W = g_W, H = g_H;
   int n = ArraySize(g_rs), cols = MathMax(1, InpCols), rows = (n + cols - 1) / cols;
   int bh = Px(InpFontSize * 2 + 4), gap = Px(3), x0 = Px(4), w = W - Px(8);
   int lh = Px(InpFontSize * 2 + 4);
   int top = H - Px(InpBottom) - (lh + (rows + 1) * (bh + gap));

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
      string wv = why == "" ? "理由" : (StringLen(why) > 7 ? StringSubstr(why, 0, 6) + "…" : why);
      head = StringFormat("入り %s %s %s%s → %s", TimeToString((datetime)HistoryDealGetInteger(t, DEAL_TIME) + JstOff(), TIME_MINUTES),
                          Name(HistoryDealGetString(t, DEAL_SYMBOL)), side, ArraySize(tk) > 1 ? "×" + (string)ArraySize(tk) : "", wv);
      hc = why == "" ? C'255,170,60' : C'150,150,150';
   }
   else head = "入りの理由（入った直後に押す）";
   if(g_msg != "" && GetTickCount() - g_msgAt < 3000) { head = g_msg; hc = g_msgC; }
   Label(PFX + "hd", x0, top, head, hc);
   SetS(PFX + "hd", OBJPROP_TOOLTIP, why == "" ? "\n" : why);   // 理由の全文（見出しは短く切っている）

   int bw = (w - gap * (cols - 1)) / cols;
   for(int i = 0; i < n; i++)
   {
      int r = i / cols, c = i % cols;
      Button(PFX + "b" + (string)i, x0 + c * (bw + gap), top + lh + r * (bh + gap), bw, bh, g_rs[i], g_rs[i] == why);
   }
   // 自由に書く（ボタンに無い理由）。押すと窓が開き、書いて Ctrl+Enter で直前の入りに付ける
   int ey = top + lh + rows * (bh + gap);
   Button(PFX + "lg", x0, ey, w, bh, "自由に書く", false);
   SetS(PFX + "lg", OBJPROP_TOOLTIP, "ボタンに無い理由を書く窓を開く（Ctrl+Enter で記録。入りが無ければ時刻付きのメモ）");
   Redraw();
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

void OnDeinit(const int reason) { EventKillTimer(); ObjectsDeleteAll(0, PFX); g_sent.Clear(); ChartRedraw(0); }
void OnTimer() { DG_MARK("EntryReason.OnTimer"); LongPoll(); Draw(); }
void OnChartEvent(const int id, const long &lp, const double &dp, const string &sp)
{ DG_MARK("EntryReason.OnChartEvent");
   if(id == CHARTEVENT_CHART_CHANGE) { ReadSize(); Draw(); return; }
   if(id == CHARTEVENT_OBJECT_CLICK && sp == PFX + "lg") { ObjectSetInteger(0, sp, OBJPROP_STATE, false); LongOpen(); return; }
   if(id != CHARTEVENT_OBJECT_CLICK || StringFind(sp, PFX + "b") != 0) return;
   int i = (int)StringToInteger(StringSubstr(sp, StringLen(PFX) + 1));
   ObjectSetInteger(0, sp, OBJPROP_STATE, false);   // 押された形を戻す（覚えた値は「戻っている」のままなので直接送る）
   if(i >= 0 && i < ArraySize(g_rs)) Tag(g_rs[i]);
}
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[]) { DG_MARK("EntryReason.OnCalculate"); return rates_total; }
