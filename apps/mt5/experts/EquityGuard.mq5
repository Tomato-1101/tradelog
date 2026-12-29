//+------------------------------------------------------------------+
//| EquityGuard.mq5 — 資金ガード（負けを引っ張らないための自動決済）   |
//|  含み損が資産の何%になったら全部決済、含み益が何%で全部利確、など。 |
//|  自分から新しく建てることはない。閉じる・予約注文を消すだけ。       |
//|  使い方: docs/equity-guard.md                                       |
//+------------------------------------------------------------------+
#property copyright "Tomato"
#property version   "1.00"
#property description "含み損・含み益が資産の何%になったら、持っているポジションを自動で全部決済します。"
#property description "新しく建てることはありません。使わない項目は 0 にすると切れます。"
#property description "MT5 が開いていて「アルゴリズム取引」が緑の間だけ働きます。"

enum ENUM_EG_SCOPE { SCOPE_ALL = 0 /*口座の全部のポジション*/, SCOPE_SYMBOL = 1 /*このチャートの銘柄だけ*/ };
enum ENUM_EG_BASE  { BASE_BALANCE = 0 /*残高＋ボーナス（含み損益を入れない）*/, BASE_EQUITY = 1 /*有効証拠金（含み損益を入れる）*/ };

input group "=== 全部決済するライン（0 = 使わない） ==="
input double InpLossPct      = 5.0;   // 含み損が資産の何%になったら全部決済
input double InpProfitPct    = 0.0;   // 含み益が資産の何%になったら全部利確
input bool   InpBackupSL     = true;  // パソコンや MT5 が止まった時の備えに、業者側にも損切りを置く
input group "=== 利益を守る（0 = 使わない） ==="
input double InpTrailStart   = 0.0;   // 含み益が資産の何%を超えたら守り始めるか
input double InpTrailBack    = 30.0;  // 一番良かった利益の何%が消えたら全部利確（30 なら +4% → +2.8%）
input group "=== 今日の合計（確定＋含み。0 = 使わない）届いたら、その日は新しく建ててもすぐ閉じます ==="
input double InpDayLossPct   = 0.0;   // 今日の負けが何%になったら全部決済
input double InpDayProfitPct = 0.0;   // 今日の勝ちが何%になったら全部決済
input int    InpDayStartHour = 0;     // 1日の始まり（MT5 の気配値の時刻で何時か）
input group "=== ポジション1つずつ（0 = 使わない） ==="
input double InpOneLossPct   = 0.0;   // 1つの含み損が資産の何%になったらそれだけ決済
input int    InpMaxMinutes   = 0;     // 何分持ったらそれだけ決済
input group "=== 対象と知らせ方 ==="
input ENUM_EG_SCOPE InpScope = SCOPE_ALL;     // 対象にするポジション
input ENUM_EG_BASE  InpBase  = BASE_BALANCE;  // 「資産」に使う金額
input bool   InpDelPending   = true;  // 全部決済の時に予約注文（指値・逆指値）も消す
input bool   InpPush         = false; // スマホの MT5 にも知らせる
input int    InpX            = 10;    // 表示の位置（左から）
input int    InpY            = 30;    // 表示の位置（上から）

#define PFX "EG_"
#define EG_FONT "Meiryo UI"

// 決済する物の控え。いったんラインに届いたら、途中で値が戻っても全部閉じ終わるまで続ける
struct Target { ulong ticket; bool order; double pl; int tries; long next; long since; string err; double vol; bool sent; long gone; ulong ord; int fill;  long id; long at; };
Target g_t[];
string g_why = "";            // いま決済している理由
bool   g_warned = false;      // 決済できていない知らせを出したか
bool   g_blockedWarned = false;
int    g_reason = -1;
long   g_login = 0; string g_acc = "";   // 口座の番号と、番号＋業者から作った控えの名前
double g_token = 0;
long   g_lockAt = 0;
string g_note = "";           // 最後にした事

// 設定（マイナスで入れても同じ意味にする）
double g_loss, g_profit, g_trStart, g_trBack, g_dayLoss, g_dayProfit, g_oneLoss;

// いまの状態
int    g_n = 0;               // 対象のポジションの数
long   g_slAt = 0;
double g_pl = 0, g_pct = 0, g_base = 0;
double g_peak = 0, g_vol = 0; bool g_armed = false;   // 利益を守る: 一番良かった金額・ロットの合計・守りに入ったか
double g_dayReal = 0, g_dayRealAll = 0, g_dayPct = 0; bool g_dayOk = false;
datetime g_dayFrom = 0; double g_dayBal = 0; int g_dayCnt = -1; long g_dayAt = 0;
long   g_offlineAt = -1000000; // 最後につながっていなかった時
bool   g_daySaved = false, g_dayMatch = false;   // 始まりの残高が端末にあるか・残高と履歴が合っているか
long   g_balAt = 0, g_cntAt = 0;   // 残高・件数が最後に変わった時
double g_prevDay[3];
string g_lock = "";
ulong  g_ids[];               // 前の回に持っていた物
long   g_prevScope = 0; double g_prevStart = 0, g_prevBack = 0;
bool   g_dayTrust = true;     // 残高と履歴が合う業者か
bool   g_sentNow = false;      // この回に決済を送ったか
bool   g_read = true;         // ポジションを全部読めたか
long   g_dayHit = 0, g_dayChg = 0, g_dayOdd = 0; double g_dayOpen = 0; bool g_dayDone = false;
long   g_startAt = 0, g_lostAt = 0; bool g_lostWarned = false; string g_sym = "";

long NowMs() { return MQLInfoInteger(MQL_TESTER) ? (long)TimeCurrent() * 1000 : (long)GetTickCount64(); }
bool InScope(const string s) { return InpScope == SCOPE_ALL || s == _Symbol; }
bool UseDay() { return g_dayLoss > 0 || g_dayProfit > 0; }

string Money(const double v, const bool sign = true)
{
   int d = (int)AccountInfoInteger(ACCOUNT_CURRENCY_DIGITS);
   string s = DoubleToString(MathAbs(v), d), frac = "";
   int p = StringFind(s, ".");
   if(p >= 0) { frac = StringSubstr(s, p); s = StringSubstr(s, 0, p); }
   string o = ""; int L = StringLen(s);
   for(int i = 0; i < L; i++) { if(i > 0 && (L - i) % 3 == 0) o += ","; o += StringSubstr(s, i, 1); }
   return (v < 0 ? "-" : (sign && v > 0 ? "+" : "")) + o + frac + " " + AccountInfoString(ACCOUNT_CURRENCY);
}
// ラインの手前で「-5.00%」と見えないよう、2 桁より下は切り捨てる
string P(const double v)
{
   if(v <= -1e5) return "マイナス（資産より大きい負け）";
   double c = MathFloor(MathAbs(v) * 100 + 1e-6) / 100;
   return StringFormat("%+.2f%%", v < 0 ? -c : c);
}

// 知らせは溜めておき、決済を送った後に出す（知らせのせいで決済を遅らせない）
string g_q[];
void Notify(const string msg)
{
   g_note = TimeToString(TimeLocal(), TIME_MINUTES) + " " + msg;
   int n = ArraySize(g_q); ArrayResize(g_q, n + 1); g_q[n] = msg;
}
void Flush()
{
   for(int i = 0; i < ArraySize(g_q); i++)
   {
      Print("資金ガード: ", g_q[i]);
      Alert("資金ガード: ", g_q[i]);
      if(InpPush && !MQLInfoInteger(MQL_TESTER) && !SendNotification(StringSubstr("資金ガード: " + g_q[i], 0, 250)))
         Print("資金ガード: スマホへの知らせを送れなかった（", GetLastError(), "）。MT5 の設定の「通知機能」を確かめてください");
   }
   ArrayResize(g_q, 0);
}
// 口座の控えの名前。別の業者で番号が同じでも混ざらないように、サーバー名も入れる
string AccKey()
{
   string sv = AccountInfoString(ACCOUNT_SERVER); uint h = 0;
   for(int i = 0; i < StringLen(sv); i++) h = h * 31 + StringGetCharacter(sv, i);
   return (string)AccountInfoInteger(ACCOUNT_LOGIN) + "_" + (string)h;
}

// ---------- 決済できる状態か。空文字ならできる ----------
string Blocked()
{
   if(!AccountInfoInteger(ACCOUNT_LOGIN)) return "口座にログインしていません";
   if(!TerminalInfoInteger(TERMINAL_CONNECTED)) return "業者とつながっていません（つながったら続けます）";
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED)) return "上の「アルゴリズム取引」を押して緑にしてください";
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED)) return "この EA の設定で「アルゴリズム取引を許可」に印を付けてください";
   if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED)) return "この口座は見るだけでログインしています";
   if(!AccountInfoInteger(ACCOUNT_TRADE_EXPERT)) return "この口座は自動売買を認めていません";
   return "";
}

// 本人がアルゴリズム取引を切った（＝やめたい）か
bool TurnedOff() { return !TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED); }

// ---------- 同じ対象を見ている資金ガードが 2 つ動かないようにする ----------
// 名前の変数に自分の印、名前_T に最後に動いた時刻を書く。30 秒止まっていたら、待っている方が代わる
string LockName(const bool all) { return PFX + g_acc + "_" + (all ? "ALL" : _Symbol); }
bool Alive(const string name) { return GlobalVariableCheck(name) && GlobalVariableGet(name) != 0 && MathAbs((double)TimeLocal() - GlobalVariableGet(name + "_T")) < 30; }
string Mine()
{
   if(MQLInfoInteger(MQL_TESTER)) return "";
   if(InpScope == SCOPE_SYMBOL && Alive(LockName(true)) && GlobalVariableGet(LockName(true)) != g_token) return "口座の全部を見る資金ガードが、別のチャートで動いています";
   string name = LockName(InpScope == SCOPE_ALL);
   if(!GlobalVariableCheck(name)) GlobalVariableTemp(name);
   double v = GlobalVariableGet(name);
   if(v != g_token)
   {
      if(Alive(name) || !GlobalVariableSetOnCondition(name, g_token, v)) return "別のチャートの資金ガードが動いています";
      g_lockAt = 0; g_startAt = NowMs(); ReadOff();   // 代わった時は、前の決済の続きも引き継ぐ
   }
   if(g_lockAt == 0 || NowMs() - g_lockAt >= 1000) { GlobalVariableSet(name + "_T", (double)TimeLocal()); g_lockAt = NowMs(); }
   return "";
}
// 別の資金ガードが担当していないか（端末に残した印は担当の物なので、待っている側は消さない）
bool Free(const string name) { return !GlobalVariableCheck(name) || GlobalVariableGet(name) == 0 || GlobalVariableGet(name) == g_token; }
bool Owner() { return Free(LockName(true)) && Free(LockName(InpScope == SCOPE_ALL)); }
void Release()
{
   string name = LockName(InpScope == SCOPE_ALL);
   if(GlobalVariableCheck(name) && GlobalVariableGet(name) == g_token) { GlobalVariableDel(name); GlobalVariableDel(name + "_T"); }
}

// ---------- 数える ----------
// つながってから間もなく、履歴を読み込んでいる途中かもしれないか
bool Loading(const long ms) { return NowMs() - g_startAt < ms || NowMs() - g_offlineAt < ms; }
string DayKey() { return PFX + "D_" + g_acc + "_" + (InpScope == SCOPE_ALL ? "ALL" : _Symbol); }
// 今日の確定損益（手数料・スワップ込み。入出金は入れない）
void ReadDay()
{
   datetime now = TimeCurrent();
   datetime from = now - (now - InpDayStartHour * 3600) % 86400;
   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   if(from != g_dayFrom) g_dayDone = GlobalVariableCheck(DayKey()) && GlobalVariableGet(DayKey()) == (double)from;   // 届いた日は、MT5 を開き直しても覚えている
   // 決済した直後は、含み損益・残高・履歴が同時には変わらない。変わってから 3 秒は毎回読み直し、その間は判断しない（HitAll）
   if(bal != g_dayBal) g_balAt = NowMs();
   if(g_n != g_dayCnt) g_cntAt = NowMs();
   if(bal != g_dayBal || g_n != g_dayCnt || !g_dayOk) g_dayChg = NowMs();
   else if(from == g_dayFrom && NowMs() - g_dayChg > 3000 && NowMs() - g_dayAt < 5000) return;
   g_dayOk = false;
   if(!HistorySelect(from, now + 86400)) { g_dayFrom = from; return; }
   double mine = 0, all = 0, every = 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
   {
      ulong t = HistoryDealGetTicket(i);
      long ty = HistoryDealGetInteger(t, DEAL_TYPE);
      if(ty != DEAL_TYPE_CREDIT) every += HistoryDealGetDouble(t, DEAL_PROFIT) + HistoryDealGetDouble(t, DEAL_SWAP) + HistoryDealGetDouble(t, DEAL_COMMISSION) + HistoryDealGetDouble(t, DEAL_FEE);
      if(ty != DEAL_TYPE_BUY && ty != DEAL_TYPE_SELL && ty != DEAL_TYPE_COMMISSION && ty != DEAL_TYPE_COMMISSION_DAILY && ty != DEAL_TYPE_COMMISSION_MONTHLY) continue;
      double v = HistoryDealGetDouble(t, DEAL_PROFIT) + HistoryDealGetDouble(t, DEAL_SWAP)
               + HistoryDealGetDouble(t, DEAL_COMMISSION) + HistoryDealGetDouble(t, DEAL_FEE);
      all += v;
      if(InScope(HistoryDealGetString(t, DEAL_SYMBOL))) mine += v;
   }
   // 今の残高から今日の動きを全部引くと、今日の始まりの残高になり、一日中変わらないはず。
   // 合わない間は履歴がまだ届いていないので判断しない（1 分たっても合わなければ、履歴に出さずに残高を変える業者とみて、その日は 3 秒待つだけにする）
   double open = bal - every;
   // 一度合った「始まりの残高」は端末に残し、MT5 を開き直した後もそれと比べる
   string ok = PFX + "O_" + g_acc, of = PFX + "OF_" + g_acc;
   bool saved = GlobalVariableCheck(ok) && GlobalVariableCheck(of) && GlobalVariableGet(of) == (double)from;
   if(from != g_dayFrom || g_dayAt == 0 || (!saved && Loading(30000))) { g_dayOpen = saved ? GlobalVariableGet(ok) : open; g_dayOdd = 0; g_dayTrust = true; }
   else if(g_dayTrust && MathAbs(open - g_dayOpen) > 0.005)
   {
      if(g_dayOdd == 0) g_dayOdd = NowMs();
      if(NowMs() - g_dayOdd < 60000) { g_dayChg = NowMs(); g_dayHit = 0; }
      else g_dayTrust = false;
   }
   else
   {
      g_dayOdd = 0;
      if(!saved && g_dayTrust) { GlobalVariableSet(ok, g_dayOpen); GlobalVariableSet(of, (double)from); }
   }
   g_daySaved = saved; g_dayMatch = g_dayTrust && g_dayOdd == 0;
   g_dayReal = mine; g_dayRealAll = all;
   g_dayFrom = from; g_dayBal = bal; g_dayCnt = g_n; g_dayAt = NowMs(); g_dayOk = true;
}

// 数え終わったら true。読めないポジションが 1 つでもあれば、足りない数字で判断せずに次の回でやり直す
bool Measure()
{
   int n = 0; double pl = 0, vol = 0; ulong ids[];
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PositionGetTicket(i) == 0) return false;
      if(!InScope(PositionGetString(POSITION_SYMBOL))) continue;
      ArrayResize(ids, n + 1, 32); ids[n++] = PositionGetTicket(i);
      pl += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      vol += PositionGetDouble(POSITION_VOLUME);
   }
   if(n != g_n || MathAbs(vol - g_vol) > 1e-8) g_slAt = 0;   // 持っている物が変わったら、備えの損切りもすぐ計算し直す
   g_n = n; g_pl = pl;
   double bal = AccountInfoDouble(ACCOUNT_BALANCE), credit = AccountInfoDouble(ACCOUNT_CREDIT);
   g_base = InpBase == BASE_EQUITY ? AccountInfoDouble(ACCOUNT_EQUITY) : bal + credit;
   if(g_base > 0) g_pct = g_pl / g_base * 100;
   else g_pct = (g_pl < 0 && (g_base < 0 || bal != 0)) ? -1e6 : 0;   // 資産がマイナスで含み損もある時は、必ずラインを超えた扱い（残高も 0 の時はログインの途中かもしれないので待つ）
   // 利益を守る。金額で覚えるので、入金やほかの銘柄の利確で勘違いしない
   int kept = 0;                              // 前の回からある物のうち、まだある数
   for(int i = ArraySize(g_ids) - 1; i >= 0; i--) for(int k = 0; k < n; k++) if(ids[k] == g_ids[i]) { kept++; break; }
   bool less = kept < ArraySize(g_ids) || vol < g_vol - 1e-8;
   if(kept == 0 || g_trStart <= 0) { g_armed = false; g_peak = 0; }   // 前の物が 1 つも残っていなければ、別の取引として始めから数える
   if(n > 0 && g_trStart > 0)
   {
      if(less) { g_peak = g_pl; if(g_pl <= 0) g_armed = false; }   // 一部を閉じたら、残りの含み益から数え直す
      if(!g_armed && g_trStart > 0 && g_pct >= g_trStart - 1e-9) { g_armed = true; g_peak = g_pl; }
      if(g_armed) g_peak = MathMax(g_peak, g_pl);
   }
   g_vol = vol; ArrayResize(g_ids, n); for(int i = 0; i < n; i++) g_ids[i] = ids[i];
   if(UseDay())
   {
      ReadDay();
      double b = bal + credit - g_dayRealAll;
      g_dayPct = (g_dayOk && b > 0) ? (g_dayReal + g_pl) / b * 100 : 0;
   }
   return true;
}
double TrailLine() { return g_peak * (1 - g_trBack / 100); }

// ---------- 決済する物を控えに足す ----------
bool Has(const ulong ticket, const bool order)
{ for(int i = ArraySize(g_t) - 1; i >= 0; i--) if(g_t[i].ticket == ticket && g_t[i].order == order) return true; return false; }

// 決済中の印を端末にも残す。MT5 を開き直しても続きをする。値は 1 か、最後に決済を送った時刻。
// マイナスの時刻は「取りやめたが、送った注文の結果待ち」（続きはしないが、もう一度閉じる時は待つ）
string MarkKey(const ulong t) { return PFX + "C_" + g_acc + "_" + (string)t; }
void Unmark(const ulong t) { GlobalVariableDel(MarkKey(t)); }
bool Marked(const ulong t) { return GlobalVariableCheck(MarkKey(t)) && GlobalVariableGet(MarkKey(t)) > 0; }
void Cancel(const ulong t)
{ if(!Marked(t)) return; double v = GlobalVariableGet(MarkKey(t)); if(v > 1) GlobalVariableSet(MarkKey(t), -v); else Unmark(t); }
void CancelAll()
{
   bool own = Owner();
   if(own) for(int i = ArraySize(g_t) - 1; i >= 0; i--) Cancel(g_t[i].ticket);
   ArrayResize(g_t, 0); g_why = "";
   if(!own) return;
   // 前に MT5 を閉じた時の印も消す
   for(int i = PositionsTotal() - 1; i >= 0; i--) { ulong t = PositionGetTicket(i); if(t > 0 && InScope(PositionGetString(POSITION_SYMBOL))) Cancel(t); }
   for(int i = OrdersTotal() - 1; i >= 0; i--)    { ulong t = OrderGetTicket(i);    if(t > 0 && InScope(OrderGetString(ORDER_SYMBOL))) Cancel(t); }
}
void Restore()
{
   if(NowMs() - g_startAt > 120000) return;   // 開いた直後だけ（ポジションは少し遅れて届く）
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t > 0 && !Has(t, true) && InScope(OrderGetString(ORDER_SYMBOL)) && Marked(t)) { Add(t, true, DBL_MAX); g_why = "前に始めた決済の続き"; }
   }
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0 || Has(t, false) || !Marked(t)) continue;
      if(!InScope(PositionGetString(POSITION_SYMBOL))) continue;
      Add(t, false, PositionGetDouble(POSITION_PROFIT));
      g_why = "前に始めた決済の続き";
      Notify("前に始めた決済の続きをします（" + PositionGetString(POSITION_SYMBOL) + "）");
   }
}

void Add(const ulong ticket, const bool order, const double pl)
{
   int n = ArraySize(g_t), k = n;
   ArrayResize(g_t, n + 1, 32);
   while(k > 0 && g_t[k - 1].pl > pl) { g_t[k] = g_t[k - 1]; k--; }   // 負けの大きい物から閉じる
   g_t[k].ticket = ticket; g_t[k].order = order; g_t[k].pl = pl;
   g_t[k].tries = 0; g_t[k].next = 0; g_t[k].since = NowMs(); g_t[k].err = "";
   g_t[k].vol = 0; g_t[k].sent = false; g_t[k].gone = 0; g_t[k].ord = 0; g_t[k].fill = 0; g_t[k].at = 0; g_t[k].id = !order && PositionSelectByTicket(ticket) ? PositionGetInteger(POSITION_IDENTIFIER) : 0;
   if(MQLInfoInteger(MQL_TESTER)) return;
   // 開き直す前や、代わる前の資金ガードが送ったばかりなら、結果が出るまで同じだけ待つ
   double at = GlobalVariableCheck(MarkKey(ticket)) ? MathAbs(GlobalVariableGet(MarkKey(ticket))) : 0;
   if(at > 1) { GlobalVariableSet(MarkKey(ticket), at); long left = (long)WaitMs(TRADE_RETCODE_DONE) - ((long)TimeLocal() - (long)at) * 1000; if(left > 0) g_t[k].next = NowMs() + MathMin(left, 30000); }
   else GlobalVariableSet(MarkKey(ticket), 1);
   GlobalVariablesFlush();
}

int CloseAll(const string why, const bool quiet = false, const long until = 0)
{
   int added = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0 || !InScope(PositionGetString(POSITION_SYMBOL)) || Has(t, false)) continue;
      if(until > 0 && PositionGetInteger(POSITION_TIME_MSC) > until) continue;
      Add(t, false, PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP));
      added++;
   }
   int orders = 0;
   if(InpDelPending)
      for(int i = OrdersTotal() - 1; i >= 0; i--)
      {
         ulong t = OrderGetTicket(i);
         if(t == 0 || !InScope(OrderGetString(ORDER_SYMBOL)) || Has(t, true)) continue;
         if(until > 0 && OrderGetInteger(ORDER_TIME_SETUP_MSC) > until) continue;
         long ty = OrderGetInteger(ORDER_TYPE);
         if(ty == ORDER_TYPE_BUY || ty == ORDER_TYPE_SELL || ty == ORDER_TYPE_CLOSE_BY) continue;
         Add(t, true, DBL_MAX);   // ポジションの後に消す
         // 消す前に約定した時は、注文と同じ番号のポジションになるので、それも閉じる（Work で見る）
         orders++;
      }
   if(added + orders > 0)
   {
      g_why = why; g_warned = false;
      string m = why + "。" + (added > 0 ? (string)added + " 件を決済します" : "") + (orders > 0 ? "予約注文 " + (string)orders + " 件を消します" : "");
      if(quiet) Print("資金ガード: ", m); else Notify(m);
   }
   return added + orders;
}

void CloseOne(const ulong t, const double pl, const string why)
{
   if(Has(t, false)) return;
   Add(t, false, pl);
   g_why = why; g_warned = false;
   Notify(why + "。このポジションを決済します");
}

// ---------- パソコンや MT5 が止まった時の備え ----------
// EA は MT5 が動いている間しか働かないので、業者のサーバーに損切り（SL）を置いておく。
// 置くのは「ほかの銘柄が今のままで、この銘柄だけが動いた時に、合計の含み損がラインの 1.1 倍になる値段」。
// ふだんは EA が先に決済するので、これが使われるのは EA が動けない時と、値段が大きく飛んだ時だけ。
// 人が置いた損切りには触らない。自分で置いた物は端末の変数に控えておき、人が動かしたら以後は触らない。
// 同じ銘柄に買いと売りの両方がある時は置かない（片方だけ切れて、残った方の損が膨らむため）
#define EG_BACKUP 1.1
string g_slErr = ""; bool g_slOff = false, g_slMore = false; int g_slLeft = 0;
struct Sent { ulong ticket; long until; string err; };
Sent g_sl[];           // 損切りを送ったばかりの物（通ったら 5 秒、断られたら 10 秒、市場が閉まっていたら 5 分は触らない）
long g_offFrom = 0, g_offTo = 0;   // 資金ガードを外していた間
string SlKey(const long id)  { return PFX + "SL_" + g_acc + "_" + (string)id; }   // 置いた値段。0 = 人が動かしたので、もう触らない
string SlWait(const long id) { return PFX + "SW_" + g_acc + "_" + (string)id; }   // 送ったが返事が分からない値段
void ReadOff()
{ if(GlobalVariableCheck(OffKey())) { g_offFrom = (long)GlobalVariableGet(OffKey()); g_offTo = (long)TimeCurrent(); GlobalVariableDel(OffKey()); } }
string OffKey() { return PFX + "OFF_" + g_acc + "_" + (InpScope == SCOPE_ALL ? "ALL" : _Symbol); }
string SlVol(const long id)  { return PFX + "SV_" + g_acc + "_" + (string)id; }   // 最後に見た時のロット（売りはマイナス）
string SlAgain(const long id) { return PFX + "SA_" + g_acc + "_" + (string)id; }  // 理由の分からないまま消えたので置き直した日
void SlForget(const long id) { GlobalVariableDel(SlKey(id)); GlobalVariableDel(SlWait(id)); GlobalVariableDel(SlVol(id)); }
bool OpenId(const long id)
{ for(int i = PositionsTotal() - 1; i >= 0; i--) if(PositionGetTicket(i) > 0 && PositionGetInteger(POSITION_IDENTIFIER) == id) return true; return false; }

// 備えの損切りが業者側で働いたら、その負けと残りの含み損益を足してラインと比べ、届いていれば残りも全部閉じる
// （MT5 を閉じていた間に働いた分は、開いた時に気付く）
long g_firedAt = 0, g_firedEnd = 0; double g_firedPl = 0; long g_firedTime = 0;
void CheckFired()
{
   if(g_firedEnd > 0 && NowMs() > g_firedEnd) { g_firedEnd = 0; g_firedPl = 0; g_firedTime = 0; }
   if(NowMs() - g_firedAt < 1000) return;
   g_firedAt = NowMs();
   string head = PFX + "SL_" + g_acc + "_", sym = "";
   for(int i = GlobalVariablesTotal() - 1; i >= 0; i--)
   {
      string key = GlobalVariableName(i);
      if(StringFind(key, head) != 0) continue;
      long id = StringToInteger(StringSubstr(key, StringLen(head)));
      if(OpenId(id) || !HistorySelectByPosition(id)) continue;
      ulong last = 0; double vol = 0, pl = 0;
      for(int k = 0; k < HistoryDealsTotal(); k++)
      {
         ulong d = HistoryDealGetTicket(k);
         long en = HistoryDealGetInteger(d, DEAL_ENTRY); double v = HistoryDealGetDouble(d, DEAL_VOLUME);
         if(en == DEAL_ENTRY_IN) { vol += v; continue; }
         vol = en == DEAL_ENTRY_INOUT ? v - vol : vol - v; last = d;
         if(HistoryDealGetInteger(d, DEAL_REASON) == DEAL_REASON_SL) pl += HistoryDealGetDouble(d, DEAL_PROFIT) + HistoryDealGetDouble(d, DEAL_SWAP);
      }
      if(last == 0 || vol > 1e-8) continue;   // 閉じた分がまだ履歴に揃っていない（次の回でもう一度見る）
      string s = HistoryDealGetString(last, DEAL_SYMBOL);
      if(!InScope(s)) continue;
      double put = GlobalVariableGet(key), wait = GlobalVariableCheck(SlWait(id)) ? GlobalVariableGet(SlWait(id)) : 0;
      double at = HistoryDealGetDouble(last, DEAL_SL), half = SymbolInfoDouble(s, SYMBOL_TRADE_TICK_SIZE) / 2;
      long when = HistoryDealGetInteger(last, DEAL_TIME_MSC);
      bool ours = put > 0 && HistoryDealGetInteger(last, DEAL_REASON) == DEAL_REASON_SL && (MathAbs(at - put) <= half || (wait > 0 && MathAbs(at - wait) <= half));
      if(when >= g_offFrom * 1000 && when < (g_offTo + 1) * 1000) ours = false;   // 本人が外していた間の事では、残りを閉じない
      SlForget(id); GlobalVariableDel(SlAgain(id));
      if(!ours) continue;
      sym = s; g_firedPl += pl; g_firedEnd = NowMs() + 10000;   // 同じ時に働いた分の履歴が遅れて届くことがあるので、10 秒は足して見る
      if(when > g_firedTime) g_firedTime = when;
   }
   if(sym != "") Notify("備えの損切りが業者側で働きました（" + sym + "）");
   if(g_firedEnd == 0 || !g_read || g_loss <= 0) return;
   double old = 0;   // その時からある物だけの含み損益
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) > 0 && InScope(PositionGetString(POSITION_SYMBOL)) && PositionGetInteger(POSITION_TIME_MSC) <= g_firedTime) old += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
   double before = InpBase == BASE_EQUITY ? g_base - (g_pl - old) : g_base - g_firedPl;   // 後から建てた物が無く、負けも確定していない時の資産（有効証拠金は、含み損が確定しても変わらない）
   if((before <= 0 || (g_firedPl + old) / before * 100 <= -g_loss + 1e-9)) CloseAll("備えの損切りと合わせて、負けがラインに届きました", false, g_firedTime);   // ポジションが残っていなくても、予約は消す
}

void BackupSL()
{
   bool use = InpBackupSL && g_loss > 0;
   if(use) g_slOff = false;
   if(g_slOff || NowMs() - g_slAt < 5000 || (use && g_n == 0)) return;
   // 送ると返事まで止まるので、1 回に変えるのは 1 件だけ。残りは次の回に続ける（その間もラインを見る）
   g_slAt = NowMs(); g_slLeft = 1; g_slMore = false;
   string err = "", done = "|";
   if(!use)
   {
      for(int i = PositionsTotal() - 1; i >= 0; i--)
      {
         ulong t = PositionGetTicket(i);
         if(t == 0) { g_slMore = true; continue; }
         if(!InScope(PositionGetString(POSITION_SYMBOL))) continue;
         string e = SetSl(t, 0, 0);
         if(e != "") err = e;
      }
      g_slOff = err == "" && !g_slMore && NowMs() - g_startAt > 120000;   // 全部外せるまで続ける（開いた直後はポジションが遅れて届く）
   }
   else
   {
      // ラインの 1.1 倍になる含み損の金額（有効証拠金で数える時は、損が増えると分母も減る）
      double x = g_loss * EG_BACKUP / 100, other = AccountInfoDouble(ACCOUNT_EQUITY) - g_pl;
      double line = InpBase == BASE_EQUITY ? -x * other / (1 + x) : -x * g_base;
      double room = line - g_pl;               // あといくら減ったら届くか（マイナス）
      if(room >= 0) return;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
      {
         if(PositionGetTicket(i) == 0) continue;
         string s = PositionGetString(POSITION_SYMBOL);
         if(!InScope(s) || StringFind(done, "|" + s + "|") >= 0) continue;
         done += s + "|";
         string e = BackupSymbol(s, room, -line * 0.05);
         if(e != "") err = s + ": " + e;
      }
   }
   if(err != "" && g_slErr == "") Notify(use ? "備えの損切りを置けませんでした（" + err + "）。MT5 が動いている間の自動決済は続けます"
                                             : "備えの損切りをまだ外せません（" + err + "）。外せるまで続けます");
   if(err != "" || !g_slMore) g_slErr = err;
   if(g_slMore) g_slAt = 0;
}

string BackupSymbol(const string s, const double room, const double slack)
{
   double bid = SymbolInfoDouble(s, SYMBOL_BID), ask = SymbolInfoDouble(s, SYMBOL_ASK), tick = SymbolInfoDouble(s, SYMBOL_TRADE_TICK_SIZE);
   if(bid <= 0 || ask <= 0 || tick <= 0) return "値段を読めません";
   // 1% 動いた時の損益から、値段 1 あたりの重さを出す
   bool buys = false, sells = false; double w = 0, d = bid * 0.01;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PositionGetTicket(i) == 0) return "ポジションを読めません";
      if(PositionGetString(POSITION_SYMBOL) != s) continue;
      bool buy = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY; double v = 0;
      if(buy) buys = true; else sells = true;
      if(!OrderCalcProfit(buy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, s, PositionGetDouble(POSITION_VOLUME), bid, buy ? bid - d : bid + d, v)) return "損益を計算できません";
      w += MathAbs(v) / d;
   }
   double sl = 0, near = 0;
   if(buys != sells)   // 両建てなら 0 のまま（置いた物は外す）
   {
      if(w <= 0) return "損益を計算できません";
      double move = MathAbs(room / w), gap = SymbolInfoInteger(s, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(s, SYMBOL_POINT);
      near = MathAbs(slack / w);
      if(move < gap + tick) move = gap + tick;   // 業者が近すぎて受け付けない時は、置ける一番近い所
      // 端数は遠い方へ丸める（ラインより先に当たらないように）
      sl = buys ? MathFloor((bid - move) / tick + 1e-6) * tick : MathCeil((ask + move) / tick - 1e-6) * tick;
      sl = sl > 0 ? NormalizeDouble(sl, (int)SymbolInfoInteger(s, SYMBOL_DIGITS)) : 0;   // 0 まで下がっても届かないなら要らない
   }
   string err = "";
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0 || PositionGetString(POSITION_SYMBOL) != s) continue;
      string e = SetSl(t, sl, near);   // 金額でラインの 5% より小さいずれは直さない
      if(e != "") err = e;
   }
   return err;
}

// 選んであるポジションの、自分で置いた損切りだけを直す（want = 0 は外す）
string SetSl(const ulong t, const double want, const double slack)
{
   if(Has(t, false)) return "";              // いま決済している
   for(int i = ArraySize(g_sl) - 1; i >= 0; i--)
   {
      if(NowMs() >= g_sl[i].until) { ArrayRemove(g_sl, i, 1); continue; }
      if(g_sl[i].ticket != t) continue;
      if(g_sl[i].err == "") g_slMore = true;
      return g_sl[i].err;
   }
   string s = PositionGetString(POSITION_SYMBOL); long id = PositionGetInteger(POSITION_IDENTIFIER);
   string key = SlKey(id), wkey = SlWait(id);
   double cur = PositionGetDouble(POSITION_SL), half = SymbolInfoDouble(s, SYMBOL_TRADE_TICK_SIZE) / 2;
   bool ours = GlobalVariableCheck(key);
   double put = ours ? GlobalVariableGet(key) : 0;
   double lot = PositionGetDouble(POSITION_VOLUME) * (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1);
   double lot0 = GlobalVariableCheck(SlVol(id)) ? GlobalVariableGet(SlVol(id)) : lot;
   if(ours && lot * lot0 < 0) { SlForget(id); ours = false; put = 0; }   // 売り買いが逆になった（ネッティング口座）＝新しい建玉
   if(ours && put == 0) return "";
   if(GlobalVariableCheck(wkey))   // 前に送った分の返事が分からなかった
   {
      double w = GlobalVariableGet(wkey);
      if(MathAbs(w - cur) <= half) { put = cur; ours = cur > 0; if(ours) GlobalVariableSet(key, cur); else GlobalVariableDel(key); GlobalVariableDel(wkey); }   // 通っていた
      else if(cur == 0 && MathAbs(w - put) <= half) { ours = false; SlForget(id); }   // 初めの 1 回が通っていなかった
   }
   // ネッティング口座では、損切りの付いていない注文で建て増した時や、取引所の銘柄で日をまたいだ時に、業者の決まりで損切りが消える。人が外したのではないので、置き直す。
   // 消えた訳は見分けられないので、理由の分からない時は 1 日に 1 回だけ置き直し、同じ日にもう一度消えたら人が外したとみる
   if(ours && put > 0 && cur == 0 && AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
   {
      double today = (double)(TimeCurrent() / 86400);
      bool more = MathAbs(lot) > MathAbs(lot0) + 1e-8;
      if(more || !GlobalVariableCheck(SlAgain(id)) || GlobalVariableGet(SlAgain(id)) != today)
      {
         if(!more) GlobalVariableSet(SlAgain(id), today);
         SlForget(id); ours = false;
      }
   }
   if(ours && cur > 0 && MathAbs(put - cur) <= half) GlobalVariableSet(SlVol(id), lot);
   if(!ours && (cur > 0 || want == 0)) return "";                                                                    // 人が置いた
   if(ours && MathAbs(put - cur) > half) { SlForget(id); GlobalVariableSet(key, 0); GlobalVariableSet(SlVol(id), lot); return ""; }   // 人が動かした・外した
   if(MathAbs(want - cur) <= half) return "";
   if(want > 0 && cur > 0 && MathAbs(want - cur) < slack) return "";
   if(g_slLeft <= 0) { g_slMore = true; return ""; }
   g_slLeft--;
   MqlTradeRequest q = {}; MqlTradeResult r = {};
   q.action = TRADE_ACTION_SLTP; q.symbol = s; q.position = t; q.sl = want; q.tp = PositionGetDouble(POSITION_TP);
   bool ok = OrderSend(q, r) && r.retcode == TRADE_RETCODE_DONE;
   string err = ok || r.retcode == TRADE_RETCODE_NO_CHANGES ? "" : ErrText(r.retcode);
   int n = ArraySize(g_sl); ArrayResize(g_sl, n + 1, 32);
   g_sl[n].ticket = t; g_sl[n].until = NowMs() + (ok ? 5000 : r.retcode == TRADE_RETCODE_MARKET_CLOSED ? 300000 : 10000); g_sl[n].err = err;
   if(ok) { SlForget(id); if(want > 0) { GlobalVariableSet(key, want); GlobalVariableSet(SlVol(id), lot); } }
   else if(r.retcode == TRADE_RETCODE_TIMEOUT || r.retcode == TRADE_RETCODE_CONNECTION) { GlobalVariableSet(wkey, want); if(!ours) GlobalVariableSet(key, want); }
   GlobalVariablesFlush();
   return err;
}

// ---------- 送る ----------
string ErrText(const uint rc)
{
   switch(rc)
   {
      case TRADE_RETCODE_MARKET_CLOSED:      return "市場が閉まっています";
      case TRADE_RETCODE_TRADE_DISABLED:     return "この銘柄は取引が止まっています";
      case TRADE_RETCODE_CLIENT_DISABLES_AT: return "「アルゴリズム取引」が切れています";
      case TRADE_RETCODE_SERVER_DISABLES_AT: return "業者が自動売買を止めています";
      case TRADE_RETCODE_CONNECTION:
      case TRADE_RETCODE_TIMEOUT:            return "業者とつながりません";
      case TRADE_RETCODE_REQUOTE:
      case TRADE_RETCODE_PRICE_CHANGED:
      case TRADE_RETCODE_PRICE_OFF:          return "値段が動いて通りませんでした";
      case TRADE_RETCODE_FROZEN:             return "注文が凍結されています";
   }
   return "エラー " + (string)rc;
}
// もう一度送るまでの待ち時間。通った後は、一覧から消えるのを待つ（同じ物を 2 回閉じないため）
int WaitMs(const uint rc)
{
   switch(rc)
   {
      case TRADE_RETCODE_DONE:
      case TRADE_RETCODE_PLACED:
      case TRADE_RETCODE_TIMEOUT:
      case TRADE_RETCODE_DONE_PARTIAL:
      // ネッティング口座で同じ決済が 2 回通ると逆向きに建つおそれがあるので、長く待つ。減った・断られたと分かればすぐ次へ（Work）
      case TRADE_RETCODE_CONNECTION:     return AccountInfoInteger(ACCOUNT_MARGIN_MODE) == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING ? 5000 : 30000;
      case TRADE_RETCODE_MARKET_CLOSED:
      case TRADE_RETCODE_TRADE_DISABLED: return 10000;
      case TRADE_RETCODE_REQUOTE:
      case TRADE_RETCODE_PRICE_CHANGED:
      case TRADE_RETCODE_PRICE_OFF:
      case TRADE_RETCODE_INVALID_FILL:   return 200;
   }
   return 2000;
}
ENUM_ORDER_TYPE_FILLING Filling(const string s, const int tries)
{
   long m = SymbolInfoInteger(s, SYMBOL_FILLING_MODE);
   ENUM_ORDER_TYPE_FILLING f[]; int n = 0;
   if((m & SYMBOL_FILLING_IOC) != 0) { ArrayResize(f, n + 1); f[n++] = ORDER_FILLING_IOC; }
   if((m & SYMBOL_FILLING_FOK) != 0) { ArrayResize(f, n + 1); f[n++] = ORDER_FILLING_FOK; }
   if(n == 0 || SymbolInfoInteger(s, SYMBOL_TRADE_EXEMODE) != SYMBOL_TRADE_EXECUTION_MARKET) { ArrayResize(f, n + 1); f[n++] = ORDER_FILLING_RETURN; }
   if(n == 1 && f[0] == ORDER_FILLING_RETURN) { ArrayResize(f, 3); f[1] = ORDER_FILLING_IOC; f[2] = ORDER_FILLING_FOK; n = 3; }   // 業者が何も書いていない時は順に試す
   return f[tries % n];
}

void Send(Target &x)
{
   MqlTradeRequest q = {}; MqlTradeResult r = {};
   if(x.order) { q.action = TRADE_ACTION_REMOVE; q.order = x.ticket; }
   else
   {
      q.symbol = PositionGetString(POSITION_SYMBOL);
      bool buy = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY;
      q.action = TRADE_ACTION_DEAL;
      q.position = x.ticket;
      q.volume = MathMin(PositionGetDouble(POSITION_VOLUME), SymbolInfoDouble(q.symbol, SYMBOL_VOLUME_MAX));
      q.type = buy ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
      q.price = SymbolInfoDouble(q.symbol, buy ? SYMBOL_BID : SYMBOL_ASK);
      q.deviation = 1000;
      q.type_filling = Filling(q.symbol, x.fill);
      q.comment = "EquityGuard";
   }
   if(!x.order) { x.vol = PositionGetDouble(POSITION_VOLUME); if(!MQLInfoInteger(MQL_TESTER)) { GlobalVariableSet(MarkKey(x.ticket), (double)TimeLocal()); GlobalVariablesFlush(); } }
   g_sentNow = true;
   bool ok = OrderSend(q, r);
   ok = ok && (r.retcode == TRADE_RETCODE_DONE || r.retcode == TRADE_RETCODE_PLACED || r.retcode == TRADE_RETCODE_DONE_PARTIAL);
   if(r.retcode == TRADE_RETCODE_INVALID_FILL) x.fill++;
   string err = ok ? "" : ErrText(r.retcode);
   if(err != "" && err != x.err) Print("資金ガード: 決済が通らない #", x.ticket, " ", err, "（", r.retcode, " ", r.comment, "）。やり直します");
   x.sent = ok; x.ord = r.order; x.tries++;
   x.err = err;
   x.at = NowMs(); x.next = x.at + (x.tries > 20 && !ok ? (int)MathMax(2000, WaitMs(r.retcode)) : WaitMs(r.retcode));   // 断られ続けたら間を空ける
   if(!ok && r.retcode != TRADE_RETCODE_TIMEOUT && r.retcode != TRADE_RETCODE_CONNECTION && !x.order && !MQLInfoInteger(MQL_TESTER)) GlobalVariableSet(MarkKey(x.ticket), 1);   // 断られたと分かっている
}

// この決済の注文が、まだ業者の側に残っているか（残っている間は同じ物を送らない）
bool Pending(const long id)
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(OrderGetTicket(i) > 0 && OrderGetInteger(ORDER_POSITION_ID) == id && OrderGetInteger(ORDER_TYPE) <= ORDER_TYPE_SELL) return true;
   return false;
}

// 送った決済が約定済みと履歴に出ているのに、一覧の量がまだ減っていないか（遅れているだけなので、送り直さずに待つ）
bool Filled(const Target &x)
{
   if(x.ord == 0 || !x.sent || NowMs() - x.at > 120000 || !HistoryOrderSelect(x.ord)) return false;
   return HistoryOrderGetInteger(x.ord, ORDER_STATE) == ORDER_STATE_FILLED;
}

void Work()
{
   if(ArraySize(g_t) == 0) return;
   string err = "";
   for(int i = 0; i < ArraySize(g_t); i++)
   {
      bool there = g_t[i].order ? OrderSelect(g_t[i].ticket) : PositionSelectByTicket(g_t[i].ticket);
      if(!there && g_t[i].order)
      {
         if(PositionSelectByTicket(g_t[i].ticket) && Has(g_t[i].ticket, false)) { ArrayRemove(g_t, i, 1); i--; continue; }   // もう控えにある
         if(PositionSelectByTicket(g_t[i].ticket)) { g_t[i].order = false; g_t[i].sent = false; g_t[i].id = PositionGetInteger(POSITION_IDENTIFIER); g_t[i].next = 0; there = true; }
         else if(!g_t[i].sent)   // 消していないのに無くなった＝約定した所かもしれない。ポジションに出るまで少し待つ
         {
            if(g_t[i].gone == 0) g_t[i].gone = NowMs();
            if(NowMs() - g_t[i].gone < 5000) continue;
         }
      }
      else if(!there)   // つなぎ直した直後に一瞬見えないだけかもしれないので、3 秒続いたら無くなったとみる
      {
         if(g_t[i].gone == 0) g_t[i].gone = NowMs();
         if(NowMs() - g_t[i].gone < 3000) continue;
      }
      if(!there) { Unmark(g_t[i].ticket); ArrayRemove(g_t, i, 1); i--; continue; }
      g_t[i].gone = 0;
      // 分けて閉じる時は、減ったのが見えたらすぐ次を送る
      if(!g_t[i].order && g_t[i].tries > 0 && PositionGetDouble(POSITION_VOLUME) < g_t[i].vol - 1e-8) { g_t[i].next = 0; g_t[i].ord = 0; }
      // 受け付けられた注文が後で取り消された・断られたと分かれば、待たずにやり直す
      if(!g_t[i].order && g_t[i].ord > 0 && NowMs() < g_t[i].next && HistoryOrderSelect(g_t[i].ord))
      {
         long st = HistoryOrderGetInteger(g_t[i].ord, ORDER_STATE);
         if(st == ORDER_STATE_CANCELED || st == ORDER_STATE_REJECTED || st == ORDER_STATE_EXPIRED) { g_t[i].ord = 0; g_t[i].next = 0; }
         PositionSelectByTicket(g_t[i].ticket);
      }
      bool filled = !g_t[i].order && Filled(g_t[i]);
      if(!g_t[i].order) PositionSelectByTicket(g_t[i].ticket);
      if(NowMs() >= g_t[i].next && !filled && (g_t[i].order || !Pending(g_t[i].id)) && Mine() == "") Send(g_t[i]);
      long wait = NowMs() - g_t[i].since;
      if(g_t[i].err != "" && wait > 10000) err = g_t[i].err;
      else if(wait > 30000 && err == "") err = "受け付けられたのに、まだ残っています";
   }
   if(ArraySize(g_t) == 0)
   {
      string why = g_why; g_why = "";
      if(g_dayDone) Print("資金ガード: 決済が終わりました");
      else Notify("決済が終わりました。残高 " + Money(AccountInfoDouble(ACCOUNT_BALANCE), false));
      g_note = TimeToString(TimeLocal(), TIME_MINUTES) + " 決済済み: " + why;
   }
   else if(err != "" && !g_warned) { g_warned = true; Notify("まだ決済できていません（" + err + "）。通るまで自動で続けます。急ぐ時は手でも閉じてください"); }
}

// ---------- ラインに届いたか ----------
bool g_dayHitLoss = false;
bool g_dayNow = false; string g_dayText = "";   // 今日の合計で届いたか
string DayHit()
{
   if(!UseDay() || Loading(g_daySaved ? 10000 : 30000)) return "";   // 履歴を読み終わるまで判断しない
   const double e = 1e-9;
   bool dl = g_dayOk && g_dayLoss > 0 && g_dayPct <= -g_dayLoss + e, dp = g_dayOk && g_dayProfit > 0 && g_dayPct >= g_dayProfit - e;
   if(!dl && !dp) { g_dayHit = 0; return ""; }
   if(g_dayHit == 0 || dl != g_dayHitLoss) { g_dayHit = NowMs(); g_dayHitLoss = dl; }
   // 決済の直後（3 秒）は数字がずれるので待つ。ほかの売買が続いて落ち着かなくても、10 秒続いたら動く
   // 何も持っていなくて、閉じた分が残高に入り履歴とも合っていれば、数字は確かなので 0.5 秒でよい（すぐ建て直しても見逃さないように）
   if(NowMs() - g_dayChg < (g_n == 0 && g_dayMatch && g_balAt > g_cntAt - 1000 ? 500 : 3000) && NowMs() - g_dayHit < 10000) return "";
   return (dl ? "今日の負けが " : "今日の勝ちが ") + P(g_dayPct) + " になりました。今日は新しく建ててもすぐ閉じます（やめるには、設定でこのラインを 0 に）";
}
string HitAll()
{
   g_dayText = DayHit();
   g_dayNow = g_dayText != "";
   if(g_n == 0) return "";
   if(g_dayDone && UseDay()) return "今日のラインに届いた後なので閉じます";
   const double e = 1e-9;
   if(g_loss > 0 && g_pct <= -g_loss + e)      return "含み損が資産の " + P(g_pct) + " になりました（ライン -" + DoubleToString(g_loss, 2) + "%）";
   if(g_profit > 0 && g_pct >= g_profit - e)   return "含み益が資産の " + P(g_pct) + " になりました（ライン +" + DoubleToString(g_profit, 2) + "%）";
   if(g_armed && g_pl <= TrailLine() + e) return "含み益が一番良かった " + Money(g_peak) + " から " + Money(g_pl) + " に減りました";
   return g_dayText;
}

void CheckOnes()
{
   if(g_oneLoss <= 0 && InpMaxMinutes <= 0) return;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0 || !InScope(PositionGetString(POSITION_SYMBOL)) || Has(t, false)) continue;
      double pl = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP), pct = g_base > 0 ? pl / g_base * 100 : (pl < 0 ? g_pct : 0);
      string s = PositionGetString(POSITION_SYMBOL);
      if(g_oneLoss > 0 && pct <= -g_oneLoss + 1e-9) CloseOne(t, pl, s + " の含み損が資産の " + P(pct) + " になりました");
      else if(InpMaxMinutes > 0 && TimeCurrent() - (datetime)PositionGetInteger(POSITION_TIME) >= InpMaxMinutes * 60)
         CloseOne(t, pl, s + " を " + (string)InpMaxMinutes + " 分持ちました");
   }
}

long g_offAt = 0; bool g_offWarned = false;   // 自動売買が切れたまま
string g_state = "";   // 動けない理由（空なら動いている）
void Run()
{
   long login = AccountInfoInteger(ACCOUNT_LOGIN);
   if(login != 0 && AccKey() != g_acc)
   {
      Release();
      if(g_login != 0) Notify("口座が " + (string)login + " に変わりました。" + (Blocked() == "" ? "これからはこの口座を見張ります" : "まだ見張っていません: " + Blocked()));
      ArrayResize(g_t, 0); g_why = ""; g_dayOk = false; g_dayDone = false; g_dayFrom = 0; g_dayAt = 0; g_armed = false; g_peak = 0; g_vol = 0; ArrayResize(g_ids, 0); ArrayResize(g_sl, 0); g_firedEnd = 0; g_firedPl = 0; g_firedTime = 0; g_offFrom = 0; g_offTo = 0; g_startAt = NowMs(); g_login = login; g_acc = AccKey();
   }
   if(!TerminalInfoInteger(TERMINAL_CONNECTED)) g_offlineAt = NowMs();
   g_read = Measure(); g_sentNow = false;
   g_state = Blocked();
   string other = g_state == "" ? Mine() : "";
   if(TurnedOff()) CancelAll();   // 本人が切ったら取りやめ。入れ直したら、その時の数字で判断し直す（切断など、ほかの理由では忘れずに待つ）
   if(other != "" || g_state != "" || !g_read) for(int i = ArraySize(g_t) - 1; i >= 0; i--) g_t[i].gone = 0;   // 切れていた間・読めない間は「無くなった」と数えない
   if(other != "") { g_state = other; ArrayResize(g_t, 0); }
   else if(g_state != "")
   {
      string hit = g_read ? HitAll() : "";
      if(hit == "" && ArraySize(g_t) == 0) g_blockedWarned = false;
      else if(!g_blockedWarned) { g_blockedWarned = true; Notify((hit != "" ? hit : "決済の途中です") + "。でも今は決済できません: " + g_state); }
   }
   else
   {
      g_blockedWarned = false;
      if(g_base == 0 && g_pct == 0) g_state = "資産が 0 なので計算できません";
      Restore();
      CheckFired();
      if(g_read)
      {
         string hit = HitAll();
         if(hit != "") CloseAll(hit, g_dayDone);
         if(g_dayNow && !g_dayDone)
         {
            g_dayDone = true; GlobalVariableSet(DayKey(), (double)g_dayFrom);
            if(hit != g_dayText && (g_n > 0 || CloseAll(g_dayText) == 0)) Notify(g_dayText);   // 何も持っていなくても、予約は消す
         }
         CheckOnes();
      }
      Work();      // 始めた決済は、割合が計算できない時でも最後まで続ける
      for(int i = ArraySize(g_t) - 1; i >= 0; i--) if(!g_t[i].order && g_t[i].sent && NowMs() < g_t[i].next) g_sentNow = true;
      if(g_read && !g_sentNow) BackupSL();   // 送った決済が数字に表れるまでは、備えを計算しない
   }
   // 切れたままの時は知らせる
   if(login == 0 || TerminalInfoInteger(TERMINAL_CONNECTED)) { g_lostAt = 0; g_lostWarned = false; }
   else if(g_lostAt == 0) g_lostAt = NowMs();
   else if(!g_lostWarned && g_n > 0 && NowMs() - g_lostAt > 60000) { g_lostWarned = true; Notify("業者と 1 分つながっていません。つながるまで自動決済は動きません"); }
   if(login == 0 || g_n == 0 || !TurnedOff()) { g_offAt = 0; g_offWarned = false; }
   else if(g_offAt == 0) g_offAt = NowMs();
   else if(!g_offWarned && NowMs() - g_offAt > 60000) { g_offWarned = true; Notify("ポジションがあるのに、見張っていません: " + g_state); }
   if(MQLInfoInteger(MQL_TESTER)) CheckButton();   // テスターではボタンの知らせが来ないので見に行く
   Flush();
   Draw();
}

// ---------- 表示 ----------
double g_k = 1.0;
int Px(const int v) { return (int)MathRound(v * g_k); }
string g_last[];   // 前に送った文字（変わった物だけ送る）
long g_drawAt = 0, g_armAt = 0; bool g_arm = false;

void Label(const int id, const int x, const int y, const string s, const color c, const int size = 9, const bool right = false)
{
   string name = PFX + "t" + (string)id, key = s + "|" + (string)c;
   if(ArraySize(g_last) <= id) ArrayResize(g_last, id + 1);
   if(g_last[id] == key) return;
   if(g_last[id] == NULL || g_last[id] == "")
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_ANCHOR, right ? ANCHOR_RIGHT_UPPER : ANCHOR_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, InpX + Px(x));
      ObjectSetInteger(0, name, OBJPROP_YDISTANCE, InpY + Px(y));
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, size);
      ObjectSetString(0, name, OBJPROP_FONT, EG_FONT);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   }
   g_last[id] = key;
   ObjectSetString(0, name, OBJPROP_TEXT, s == "" ? " " : s);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
}
#define EG_W 300
void MakePanel()
{
   g_k = MathMax(1.0, TerminalInfoInteger(TERMINAL_SCREEN_DPI) / 96.0);
   ArrayResize(g_last, 0);
   string b = PFX + "bg";
   ObjectCreate(0, b, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, b, OBJPROP_XDISTANCE, InpX); ObjectSetInteger(0, b, OBJPROP_YDISTANCE, InpY);
   ObjectSetInteger(0, b, OBJPROP_XSIZE, Px(EG_W)); ObjectSetInteger(0, b, OBJPROP_YSIZE, Px(222));
   ObjectSetInteger(0, b, OBJPROP_BGCOLOR, C'28,31,36'); ObjectSetInteger(0, b, OBJPROP_BORDER_TYPE, BORDER_FLAT);
   ObjectSetInteger(0, b, OBJPROP_COLOR, C'70,75,84');
   ObjectSetInteger(0, b, OBJPROP_SELECTABLE, false); ObjectSetInteger(0, b, OBJPROP_HIDDEN, true);
   string n = PFX + "btn";
   ObjectCreate(0, n, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, InpX + Px(12)); ObjectSetInteger(0, n, OBJPROP_YDISTANCE, InpY + Px(186));
   ObjectSetInteger(0, n, OBJPROP_XSIZE, Px(EG_W - 24)); ObjectSetInteger(0, n, OBJPROP_YSIZE, Px(26));
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, 9); ObjectSetString(0, n, OBJPROP_FONT, EG_FONT);
   ObjectSetInteger(0, n, OBJPROP_COLOR, clrWhite);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false); ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   Arm(false);
}
void Arm(const bool on)
{
   g_arm = on; g_armAt = NowMs();
   ObjectSetString(0, PFX + "btn", OBJPROP_TEXT, on ? "もう一度押すと決済します" : InpScope == SCOPE_ALL ? "今すぐ全部決済" : "今すぐ " + _Symbol + " を全部決済");
   ObjectSetInteger(0, PFX + "btn", OBJPROP_BGCOLOR, on ? C'190,50,50' : C'62,67,76');
   ObjectSetInteger(0, PFX + "btn", OBJPROP_BORDER_COLOR, on ? C'190,50,50' : C'90,96,107');
}
void CheckButton()
{
   if(!ObjectGetInteger(0, PFX + "btn", OBJPROP_STATE)) return;
   ObjectSetInteger(0, PFX + "btn", OBJPROP_STATE, false);
   if(!g_arm || NowMs() - g_armAt > 4000) { Arm(true); ChartRedraw(0); return; }
   Arm(false);
   if(Blocked() != "" || Mine() != "") Notify("決済できません: " + g_state);
   else if(CloseAll("ボタンが押されました") == 0) g_note = ArraySize(g_t) > 0 ? "いま決済している所です" : "決済する物がありません";
   else Work();
   Flush();
   g_drawAt = 0;
   Draw();
}
// 業者側に損切りが置いてあるポジションの数（人が置いた物も数える）
int SlCount()
{
   int k = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--) if(PositionGetTicket(i) > 0 && InScope(PositionGetString(POSITION_SYMBOL)) && PositionGetDouble(POSITION_SL) > 0) k++;
   return k;
}
// 設定を切った後、まだ外れていない備えの数
int SlLeft()
{
   int k = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) > 0 && InScope(PositionGetString(POSITION_SYMBOL)) && PositionGetDouble(POSITION_SL) > 0 && GlobalVariableCheck(SlKey(PositionGetInteger(POSITION_IDENTIFIER)))
         && GlobalVariableGet(SlKey(PositionGetInteger(POSITION_IDENTIFIER))) > 0) k++;
   return k;
}
string LineText(const double line, const bool up)
{ return line <= 0 ? "使わない" : (up ? "+" : "-") + DoubleToString(line, 2) + "%"; }

void Draw()
{
   if(g_arm && NowMs() - g_armAt > 4000) { Arm(false); g_drawAt = 0; }
   if(g_drawAt > 0 && NowMs() - g_drawAt < 300) return;
   g_drawAt = NowMs();
   const color dim = C'150,156,166', txt = C'225,228,232', good = C'90,210,130', bad = C'255,100,100', warn = C'255,190,70';
   const int R = EG_W - 12;
   bool busy = ArraySize(g_t) > 0;
   Label(0, 12, 8, "資金ガード" + (InpScope == SCOPE_ALL ? "" : "（" + (StringLen(_Symbol) > 9 ? StringSubstr(_Symbol, 0, 8) + "…" : _Symbol) + " だけ）"), txt, 10);
   bool idle = g_loss <= 0 && g_profit <= 0 && g_trStart <= 0 && !UseDay() && g_oneLoss <= 0 && InpMaxMinutes <= 0;
   Label(1, R, 9, g_state != "" ? "止まっています" : busy ? "決済しています" : idle ? "ラインが未設定です" : "見張っています", g_state != "" ? bad : busy || idle ? warn : good, 9, true);
   Label(2, 12, 34, "いまの含み損益（" + (string)g_n + " 件）", dim);
   Label(3, R, 34, g_n == 0 ? "なし" : Money(g_pl) + "  " + (g_base > 0 ? P(g_pct) : "-"), g_pl > 0 ? good : g_pl < 0 ? bad : txt, 9, true);
   Label(4, 12, 56, "含み損で全部決済", dim);
   int left = InpBackupSL && g_loss > 0 ? 0 : SlLeft();
   Label(5, R, 56, left > 0 ? "備えを外しています（あと " + (string)left + " 件）" : LineText(g_loss, false) + (g_loss > 0 && InpBackupSL && g_n > 0 ? "（備え " + (string)SlCount() + "/" + (string)g_n + " 件）" : ""), left > 0 ? warn : g_loss > 0 ? txt : dim, 9, true);
   Label(6, 12, 78, "含み益で全部利確", dim);
   Label(7, R, 78, LineText(g_profit, true), g_profit > 0 ? txt : dim, 9, true);
   Label(8, 12, 100, "利益を守る", dim);
   bool on = g_armed;
   Label(9, R, 100, g_trStart <= 0 ? "使わない" : on ? Money(TrailLine()) + " に減ったら決済" : P(g_trStart) + " を超えたら始める", g_trStart > 0 ? (on ? good : txt) : dim, 9, true);
   Label(10, 12, 122, "今日の合計", dim);
   Label(11, R, 122, !UseDay() ? "使わない" : !g_dayOk ? "履歴を読めません" : P(g_dayPct) + "（" + (g_dayLoss > 0 ? LineText(g_dayLoss, false) : "") + (g_dayLoss > 0 && g_dayProfit > 0 ? " / " : "") + (g_dayProfit > 0 ? LineText(g_dayProfit, true) : "") + "）", UseDay() ? txt : dim, 9, true);
   // 長い文は 2 行に分ける
   string m = g_state != "" ? g_state : g_dayDone ? "今日のラインに届きました。今日は新しく建ててもすぐ閉じます（やめるには設定を 0 に）" : g_note;
   int cut = 24;
   string m1 = StringSubstr(m, 0, cut), m2 = StringLen(m) > cut ? StringSubstr(m, cut, cut) : "";
   if(StringLen(m) > cut * 2) m2 = StringSubstr(m2, 0, cut - 1) + "…";
   color mc = g_state != "" || g_dayDone ? warn : dim;
   Label(12, 12, 146, m1, mc, 8);
   Label(13, 12, 164, m2, mc, 8);
   ChartRedraw(0);
}

// ---------- MT5 から呼ばれる所 ----------
int OnInit()
{
   g_loss = MathAbs(InpLossPct); g_profit = MathAbs(InpProfitPct); g_trStart = MathAbs(InpTrailStart); g_trBack = MathAbs(InpTrailBack);
   g_dayLoss = MathAbs(InpDayLossPct); g_dayProfit = MathAbs(InpDayProfitPct); g_oneLoss = MathAbs(InpOneLossPct);
   if(g_trStart > 0 && (g_trBack <= 0 || g_trBack > 100)) { Alert("資金ガード: 「一番良かった利益の何%」は 1〜100 で入れてください。資金ガードは外れました。もう一度チャートに付けてください"); return INIT_PARAMETERS_INCORRECT; }
   if(InpDayStartHour < 0 || InpDayStartHour > 23) { Alert("資金ガード: 「1日の始まり」は 0〜23 で入れてください。資金ガードは外れました。もう一度チャートに付けてください"); return INIT_PARAMETERS_INCORRECT; }
   if(InpMaxMinutes < 0) { Alert("資金ガード: 「何分持ったら」は 0 以上で入れてください。資金ガードは外れました。もう一度チャートに付けてください"); return INIT_PARAMETERS_INCORRECT; }
   if(g_reason != REASON_CHARTCHANGE && g_reason != REASON_PARAMETERS)   // 時間足や設定を変えただけなら、決済の続きと一番良かった所を忘れない
   {
      ArrayResize(g_t, 0); g_peak = 0; g_armed = false; g_vol = 0; g_note = ""; ArrayResize(g_ids, 0); ArrayResize(g_sl, 0); g_firedEnd = 0; g_firedPl = 0; g_firedTime = 0; g_offFrom = 0; g_offTo = 0; g_why = ""; g_blockedWarned = false; g_dayDone = false; g_startAt = NowMs(); g_offlineAt = g_startAt - 1000000;
      MathSrand((int)GetTickCount());
      g_token = (double)(GetMicrosecondCount() % 1000000 + 1) * 100000 + MathRand() + 1;
   }
   bool target = (InpScope == SCOPE_SYMBOL && g_sym != _Symbol) || g_prevScope != (long)InpScope;
   if(target)   // もう見張らない物の決済は取りやめる
   {
      for(int i = ArraySize(g_t) - 1; i >= 0; i--)
      {
         ulong t = g_t[i].ticket;
         if(g_t[i].order ? OrderSelect(t) && InScope(OrderGetString(ORDER_SYMBOL)) : PositionSelectByTicket(t) && InScope(PositionGetString(POSITION_SYMBOL))) continue;
         if(Owner()) Cancel(t);
         ArrayRemove(g_t, i, 1);
      }
      g_firedEnd = 0; g_firedPl = 0; g_firedTime = 0;
      // 対象から外れた物に置いた備えは業者側に残る。控えも残し、対象に戻したらまた直す
      int kept = 0;
      for(int i = PositionsTotal() - 1; i >= 0 && Owner() && g_sym != ""; i--)
      {
         if(PositionGetTicket(i) == 0 || InScope(PositionGetString(POSITION_SYMBOL))) continue;
         if(g_prevScope != (long)SCOPE_ALL && PositionGetString(POSITION_SYMBOL) != g_sym) continue;
         long id = PositionGetInteger(POSITION_IDENTIFIER);
         if(GlobalVariableCheck(SlKey(id)) && GlobalVariableGet(SlKey(id)) > 0 && PositionGetDouble(POSITION_SL) > 0) kept++;
      }
      // 前の対象から離れた時刻を残す。戻した時に、離れていた間に働いた備えでは残りを閉じない
      if(g_sym != "" && Owner()) GlobalVariableSet(PFX + "OFF_" + g_acc + "_" + (g_prevScope == (long)SCOPE_ALL ? "ALL" : g_sym), (double)TimeCurrent());
      if(kept > 0) Notify("見張る対象から外れたポジション " + (string)kept + " 件に、備えの損切りが残っています。対象に戻すまで直しません。いらなければ手で外してください");
   }
   if(target || g_prevStart != g_trStart || g_prevBack != g_trBack) { g_armed = false; g_peak = 0; g_vol = 0; ArrayResize(g_ids, 0); }   // 見る物が変わったら、一番良かった所も始めから
   g_prevScope = (long)InpScope; g_prevStart = g_trStart; g_prevBack = g_trBack;
   if(g_reason == REASON_PARAMETERS && (g_prevDay[0] != g_dayLoss || g_prevDay[1] != g_dayProfit || g_prevDay[2] != InpDayStartHour)) { if(Owner()) GlobalVariableDel(DayKey()); }   // 今日のラインを変えたら、今日の止めは解く（まだ超えていれば、また届く）
   g_dayDone = false; g_prevDay[0] = g_dayLoss; g_prevDay[1] = g_dayProfit; g_prevDay[2] = InpDayStartHour;   // 印が残っていれば ReadDay で戻る
   g_dayOk = false; g_dayFrom = 0; g_dayAt = 0; g_dayHit = 0; g_drawAt = 0; g_slAt = 0; g_slErr = ""; g_slOff = false; g_firedAt = 0;
   if(g_reason != REASON_ACCOUNT) { g_login = AccountInfoInteger(ACCOUNT_LOGIN); g_acc = AccKey(); }   // 口座が変わった時は Run で気付いて知らせる
   if(g_reason == REASON_CHARTCHANGE && InpScope == SCOPE_SYMBOL && g_sym != _Symbol) Notify("見張る銘柄が " + g_sym + " から " + _Symbol + " に変わりました。" + g_sym + " はもう見張っていません");
   ReadOff();
   // 対象や銘柄を変えたら、前の担当の印を手放す（自分の古い印を、別の資金ガードと間違えないように）
   string lock = LockName(InpScope == SCOPE_ALL);
   if(g_lock != "" && g_lock != lock && GlobalVariableCheck(g_lock) && GlobalVariableGet(g_lock) == g_token) { GlobalVariableDel(g_lock); GlobalVariableDel(g_lock + "_T"); }
   g_lock = lock;
   g_sym = _Symbol; g_lockAt = 0;
   MakePanel();
   // このチャートの銘柄が動かなくても見張る
   if(!EventSetMillisecondTimer(200) && !EventSetTimer(1)) Notify("時計を動かせませんでした。このチャートの値段が動いた時しか見張れません。MT5 を開き直してください");
   Run();
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason)
{
   g_reason = reason;
   EventKillTimer();
   if(reason == REASON_REMOVE) { CancelAll(); if(Owner()) { GlobalVariableDel(DayKey()); GlobalVariableSet(OffKey(), (double)TimeCurrent()); } }   // 本人が外したら、決済の続きも今日の止めもやめる
   if(reason != REASON_CHARTCHANGE && reason != REASON_PARAMETERS) Release();
   ObjectsDeleteAll(0, PFX);
   ChartRedraw(0);
}
void OnTick()  { Run(); }
void OnTimer() { Run(); }
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id == CHARTEVENT_OBJECT_CLICK && sparam == PFX + "btn") CheckButton();
}
