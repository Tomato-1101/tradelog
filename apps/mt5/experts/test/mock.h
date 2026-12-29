// EquityGuard.mq5 を Mac で動かすための、にせものの MT5（test_equity_guard.py が使う）。
// 値段・約定・注文の失敗を台本どおりに起こせる。本物の MT5 や口座には一切つながらない。
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cmath>
#include <cfloat>
#include <map>
#include <functional>
#include <string>
#include <type_traits>
#include <vector>
typedef long long ll; typedef unsigned long long ulong; typedef unsigned int uint; typedef ll datetime; typedef int color;
struct string : std::string {
  string() {} string(const char *s) : std::string(s) {} string(const std::string &s) : std::string(s) {}
  template <class T, class = typename std::enable_if<std::is_arithmetic<T>::value>::type> explicit string(T v) : std::string(std::to_string(v)) {}
};
inline string operator+(const string &a, const string &b) { return string((const std::string &)a + (const std::string &)b); }
inline string operator+(const string &a, const char *b) { return string((const std::string &)a + b); }
inline string operator+(const char *a, const string &b) { return string(a + (const std::string &)b); }
template <class T> struct Arr : std::vector<T> { T &operator[](size_t i) { return this->at(i); } };
template <class T> int ArraySize(const Arr<T> &a) { return (int)a.size(); }
template <class T> int ArrayResize(Arr<T> &a, int n, int = 0) { a.resize(n); return n; }
template <class T> void ArrayRemove(Arr<T> &a, int i, int n) { a.erase(a.begin() + i, a.begin() + i + n); }

// ---- 世界 ----
struct Pos { ulong t; string sym; int type; double vol, open, swap; datetime at; double sl = 0, tp = 0; ll ms = 0; };
struct Ord { ulong t; string sym; int type; double vol, price; ll at = 0; ulong pid = 0; };
struct Deal { ulong t; string sym; datetime at; int type; double profit, comm; ulong pid = 0; bool bySl = false; double sl = 0; double vol = 0; int entry = 1; ll ms = 0; };
struct World { ll quote = 0;   // 0 以外なら、最後の気配値の時刻で止まっている
  int balLagMs = 0;
  ll ms = 1767229200000LL; double bal = 10000, credit = 0; std::map<string, double> px; double spread = 0;
  std::vector<Pos> pos; std::vector<Ord> ord; std::vector<Deal> deals; ulong next = 100, nextDeal = 100000; bool netting = false, idCheck = false;
  bool algo = true, algoEa = true, conn = true, tester = false; double volmax = 100; int fill = 2, exe = 2; ll login = 1;
  std::map<ulong, bool> filled; bool unread = false; ulong idOff = 0; int slCost = 0; std::function<uint()> slFail; bool slLost = false; double partial = 0; int histLagMs = 0, stops = 0, slSends = 0; int lagMs = 0;                       // 決済が一覧に出るまでの遅れ
  std::vector<std::pair<ll, std::function<void()>>> later;
  std::function<uint(const string &, bool order)> fail;   // 0 以外を返すとその番号で失敗
  int sends = 0; std::vector<string> alerts; std::vector<ulong> closedOrder; std::map<string, ll> obji; std::map<string, string> objs;
  std::map<string, std::pair<double, datetime>> gv; std::vector<Deal> sel; size_t cur = 0, curo = 0;
  double bid(const string &s) { return px[s]; } double ask(const string &s) { return px[s] + spread; }
  double pl(const Pos &p) { return (p.type == 0 ? bid(p.sym) - p.open : p.open - ask(p.sym)) * p.vol * 100; }
  double fl() { double s = 0; for (auto &p : pos) s += pl(p) + p.swap; return s; }
  ulong open(const string &s, int type, double vol, ulong t = 0) {
    if (netting) for (size_t i = 0; i < pos.size(); i++) if (pos[i].sym == s) {
      Pos &p = pos[i];
      if (p.type == type) { double a = type == 0 ? ask(s) : bid(s); p.open = (p.open * p.vol + a * vol) / (p.vol + vol); p.vol += vol; p.sl = 0; deals.push_back({nextDeal++, s, ms / 1000, type, 0, 0, p.t, false, 0, vol, 0, ms}); return p.t; }
      double c = std::min(vol, p.vol), r = vol - c; ulong old = p.t; reduce(i, c); if (r < 1e-9) return 0; vol = r; t = old; break; }   // ドテンしても識別番号は同じ
   
    if (!t) t = next++;
    pos.push_back({t, s, type, vol, type == 0 ? ask(s) : bid(s), 0, ms / 1000, 0, 0, ms}); deals.push_back({nextDeal++, s, ms / 1000, type, 0, 0, t, false, 0, vol, 0, ms}); return t; }
  void reduce(size_t i, double v, bool bySl = false) { Pos &p = pos[i]; double full = pl(p), k = v / p.vol, g = (full + p.swap) * k; if (balLagMs) later.push_back({ms + balLagMs, [this, g] { bal += g; }}); else bal += g;
    Deal nd{nextDeal++, p.sym, ms / 1000, 1 - p.type, g, 0, p.t, bySl, p.sl, v, 1, ms};
    if (histLagMs) later.push_back({ms + histLagMs, [this, nd] { deals.push_back(nd); }}); else deals.push_back(nd);
    p.swap *= 1 - k; p.vol -= v; if (p.vol < 1e-9) { closedOrder.push_back(p.t); pos.erase(pos.begin() + i); } }
  // 業者のサーバーが損切りを約定させる（EA が止まっていても起きる）
  void server() { for (size_t i = 0; i < pos.size();) { Pos &p = pos[i]; if (p.sl > 0 && (p.type == 0 ? bid(p.sym) <= p.sl : ask(p.sym) >= p.sl)) reduce(i, p.vol, true); else i++; } }
  void step(ll d) { ms += d; for (size_t i = 0; i < later.size();) if (later[i].first <= ms) { auto f = later[i].second; later.erase(later.begin() + i); f(); } else i++; }
} W;

enum { ACCOUNT_LOGIN, ACCOUNT_SERVER, ACCOUNT_MARGIN_MODE, ACCOUNT_MARGIN_MODE_RETAIL_HEDGING = 2, ACCOUNT_CURRENCY_DIGITS = 50, ACCOUNT_CURRENCY, ACCOUNT_TRADE_ALLOWED, ACCOUNT_TRADE_EXPERT, ACCOUNT_BALANCE, ACCOUNT_CREDIT, ACCOUNT_EQUITY,
  MQL_TESTER, MQL_TRADE_ALLOWED, TERMINAL_TRADE_ALLOWED, TERMINAL_CONNECTED, TERMINAL_SCREEN_DPI, TIME_MINUTES };
enum { DEAL_TYPE, DEAL_PROFIT, DEAL_SWAP, DEAL_COMMISSION, DEAL_FEE, DEAL_SYMBOL, DEAL_ENTRY, DEAL_REASON, DEAL_SL, DEAL_TIME, DEAL_TIME_MSC, DEAL_VOLUME }; enum { DEAL_ENTRY_IN, DEAL_ENTRY_OUT, DEAL_ENTRY_INOUT }; enum { DEAL_REASON_CLIENT, DEAL_REASON_SL = 4 }; enum { ORDER_STATE, ORDER_STATE_CANCELED, ORDER_STATE_REJECTED, ORDER_STATE_EXPIRED, ORDER_STATE_FILLED }; enum { DEAL_TYPE_BUY, DEAL_TYPE_SELL, DEAL_TYPE_BALANCE, DEAL_TYPE_CREDIT, DEAL_TYPE_COMMISSION = 7, DEAL_TYPE_COMMISSION_DAILY, DEAL_TYPE_COMMISSION_MONTHLY };
enum { POSITION_SYMBOL, POSITION_PROFIT, POSITION_SWAP, POSITION_VOLUME, POSITION_TYPE, POSITION_TIME, POSITION_SL, POSITION_TP, POSITION_TIME_MSC, POSITION_IDENTIFIER }; enum { POSITION_TYPE_BUY, POSITION_TYPE_SELL };
enum { ORDER_SYMBOL, ORDER_TYPE, ORDER_POSITION_ID, ORDER_TIME_SETUP_MSC }; enum { ORDER_TYPE_BUY, ORDER_TYPE_SELL, ORDER_TYPE_BUY_LIMIT, ORDER_TYPE_SELL_LIMIT, ORDER_TYPE_CLOSE_BY = 8 };
enum ENUM_ORDER_TYPE_FILLING { ORDER_FILLING_FOK, ORDER_FILLING_IOC, ORDER_FILLING_RETURN };
enum { TRADE_ACTION_DEAL = 1, TRADE_ACTION_REMOVE = 8, TRADE_ACTION_SLTP = 6 };
enum { SYMBOL_FILLING_MODE, SYMBOL_TRADE_EXEMODE, SYMBOL_VOLUME_MAX, SYMBOL_BID, SYMBOL_ASK, SYMBOL_TRADE_TICK_SIZE, SYMBOL_TRADE_STOPS_LEVEL, SYMBOL_POINT, SYMBOL_DIGITS }; enum { SYMBOL_FILLING_FOK = 1, SYMBOL_FILLING_IOC = 2 };
enum { SYMBOL_TRADE_EXECUTION_REQUEST, SYMBOL_TRADE_EXECUTION_INSTANT, SYMBOL_TRADE_EXECUTION_MARKET };
enum { TRADE_RETCODE_REQUOTE = 10004, TRADE_RETCODE_PLACED = 10008, TRADE_RETCODE_DONE = 10009, TRADE_RETCODE_DONE_PARTIAL = 10010, TRADE_RETCODE_TIMEOUT = 10012,
  TRADE_RETCODE_TRADE_DISABLED = 10017, TRADE_RETCODE_MARKET_CLOSED = 10018, TRADE_RETCODE_PRICE_CHANGED = 10020, TRADE_RETCODE_PRICE_OFF = 10021,
  TRADE_RETCODE_SERVER_DISABLES_AT = 10026, TRADE_RETCODE_CLIENT_DISABLES_AT = 10027, TRADE_RETCODE_NO_CHANGES = 10025, TRADE_RETCODE_FROZEN = 10029, TRADE_RETCODE_INVALID_FILL = 10030, TRADE_RETCODE_CONNECTION = 10031 };
enum { REASON_REMOVE = 1, REASON_CHARTCHANGE = 3, REASON_PARAMETERS = 5, REASON_ACCOUNT = 6, REASON_CLOSE = 9, INIT_SUCCEEDED = 0, INIT_PARAMETERS_INCORRECT = 2, CHARTEVENT_OBJECT_CLICK = 1 };
enum { OBJ_LABEL, OBJ_RECTANGLE_LABEL, OBJ_BUTTON, ANCHOR_RIGHT_UPPER, ANCHOR_LEFT_UPPER, BORDER_FLAT, OBJPROP_ANCHOR, OBJPROP_XDISTANCE, OBJPROP_YDISTANCE, OBJPROP_FONTSIZE,
  OBJPROP_FONT, OBJPROP_SELECTABLE, OBJPROP_HIDDEN, OBJPROP_TEXT, OBJPROP_COLOR, OBJPROP_XSIZE, OBJPROP_YSIZE, OBJPROP_BGCOLOR, OBJPROP_BORDER_TYPE, OBJPROP_BORDER_COLOR, OBJPROP_STATE, clrWhite };
struct MqlTradeRequest { int action; ulong order, position; string symbol; double volume; int type; double price, sl, tp; ulong deviation; ENUM_ORDER_TYPE_FILLING type_filling; string comment; };
struct MqlTradeResult { uint retcode; string comment; ulong order; };

string _Symbol = "XAUUSD";
inline ll AccountInfoInteger(int k) { return k == ACCOUNT_LOGIN ? W.login : k == ACCOUNT_MARGIN_MODE ? (W.netting ? 0 : 2) : k == ACCOUNT_TRADE_ALLOWED || k == ACCOUNT_TRADE_EXPERT ? W.conn : k == ACCOUNT_CURRENCY_DIGITS ? 2 : 1; }
inline double AccountInfoDouble(int k) { return k == ACCOUNT_BALANCE ? W.bal : k == ACCOUNT_CREDIT ? W.credit : W.bal + W.credit + W.fl(); }
inline string AccountInfoString(int k) { return k == ACCOUNT_SERVER ? "" : "USD"; }
inline uint StringGetCharacter(const string &, int) { return 0; } inline ll StringToInteger(const string &s) { return atoll(s.c_str()); }
#define MathFloor floor
#define MathCeil ceil
inline ll MQLInfoInteger(int k) { return k == MQL_TESTER ? W.tester : W.algoEa; }
inline ll TerminalInfoInteger(int k) { return k == TERMINAL_TRADE_ALLOWED ? W.algo : k == TERMINAL_CONNECTED ? W.conn : 96; }
inline ll TimeCurrent() { return (W.quote ? W.quote : W.ms) / 1000; } inline ll TimeLocal() { return W.ms / 1000; } inline ll GetTickCount64() { return W.ms; } inline uint GetTickCount() { return 1; }
inline ulong GetMicrosecondCount() { return 12345 + W.next; } inline void MathSrand(int) {} inline int MathRand() { return 7; }
inline string TimeToString(datetime t, int) { char b[9]; snprintf(b, 9, "%02d:%02d", (int)(t / 3600 % 24), (int)(t / 60 % 60)); return b; }
inline string DoubleToString(double v, int d) { char b[64]; snprintf(b, 64, "%.*f", d, v); return b; }
inline string StringFormat(const char *f, ...) { char b[512]; va_list a; va_start(a, f); vsnprintf(b, 512, f, a); va_end(a); return b; }
inline int StringFind(const string &s, const string &x) { auto p = s.find(x); return p == std::string::npos ? -1 : (int)p; }
// 1 文字＝ UTF-8 の 1 文字で数える
inline Arr<string> Chars(const string &s) { Arr<string> r; for (size_t i = 0; i < s.size();) { unsigned char c = s.std::string::operator[](i); size_t n = c < 128 ? 1 : c < 224 ? 2 : c < 240 ? 3 : 4; r.push_back(string(s.substr(i, n))); i += n; } return r; }
inline int StringLen(const string &s) { return (int)Chars(s).size(); }
inline string StringSubstr(const string &s, int p, int n = -1) { auto c = Chars(s); string r; for (int i = p; i < (int)c.size() && (n < 0 || i < p + n); i++) r = r + c[i]; return r; }
#define MathAbs fabs
#define MathMax std::max<double>
#define MathMin std::min<double>
#define MathRound round
template <class... A> void Print(A...) {} inline void Alert(const string &a, const string &b) { W.alerts.push_back(b); } inline void Alert(const string &a) { W.alerts.push_back(a); }
inline bool SendNotification(const string &) { return true; } inline int GetLastError() { return 0; }
inline bool GlobalVariableCheck(const string &n) { return W.gv.count(n); } inline double GlobalVariableGet(const string &n) { return W.gv[n].first; }
inline void GlobalVariableSet(const string &n, double v) { W.gv[n] = {v, W.ms / 1000}; } inline datetime GlobalVariableTime(const string &n) { return W.gv[n].second; }
inline int GlobalVariablesTotal() { return (int)W.gv.size(); } inline string GlobalVariableName(int i) { auto it = W.gv.begin(); std::advance(it, i); return it->first; }
inline void GlobalVariablesFlush() {} inline void GlobalVariableTemp(const string &n) { if (!W.gv.count(n)) GlobalVariableSet(n, 0); } inline void GlobalVariableDel(const string &n) { W.gv.erase(n); }
inline bool GlobalVariableSetOnCondition(const string &n, double v, double c) { if (W.gv[n].first != c) return false; GlobalVariableSet(n, v); return true; }
inline bool HistorySelect(datetime a, datetime b) { W.sel.clear(); for (auto &d : W.deals) if (d.at >= a && d.at <= b) W.sel.push_back(d); return true; }
inline int HistoryDealsTotal() { return (int)W.sel.size(); } inline bool HistorySelectByPosition(ulong t) { W.sel.clear(); for (auto &d : W.deals) if (d.pid + W.idOff == t) W.sel.push_back(d); return true; }
inline ulong HistoryDealGetTicket(int i) { return W.sel[i].t; }
inline Deal &DealOf(ulong t) { for (auto &d : W.sel) if (d.t == t) return d; throw 1; }
inline ll HistoryDealGetInteger(ulong t, int k) { Deal &d = DealOf(t); return k == DEAL_ENTRY ? d.entry : k == DEAL_TIME_MSC ? d.ms : k == DEAL_REASON ? (d.bySl ? 4 : 0) : k == DEAL_TIME ? d.at : d.type; }
inline bool HistoryOrderSelect(ulong o) { return W.filled.count(o); } inline ll HistoryOrderGetInteger(ulong, int) { return ORDER_STATE_FILLED; } inline string HistoryDealGetString(ulong t, int) { return DealOf(t).sym; }
inline double HistoryDealGetDouble(ulong t, int k) { return k == DEAL_PROFIT ? DealOf(t).profit : k == DEAL_COMMISSION ? DealOf(t).comm : k == DEAL_SL ? DealOf(t).sl : k == DEAL_VOLUME ? DealOf(t).vol : 0; }
inline int PositionsTotal() { return (int)W.pos.size(); } inline ulong PositionGetTicket(int i) { W.cur = i; return W.unread && W.pos[i].sym == "BTCUSD" ? 0 : W.pos[i].t; }
inline bool PositionSelectByTicket(ulong t) { for (size_t i = 0; i < W.pos.size(); i++) if (W.pos[i].t == t && !(W.unread && W.pos[i].sym == "BTCUSD")) { W.cur = i; return true; } return false; }
inline string PositionGetString(int) { return W.pos.at(W.cur).sym; } inline ll PositionGetInteger(int k) { Pos &p = W.pos.at(W.cur); return k == POSITION_TYPE ? p.type : k == POSITION_IDENTIFIER ? (ll)(p.t + W.idOff) : k == POSITION_TIME_MSC ? p.ms : p.at; }
inline double PositionGetDouble(int k) { Pos &p = W.pos.at(W.cur); return k == POSITION_PROFIT ? W.pl(p) : k == POSITION_SWAP ? p.swap : k == POSITION_SL ? p.sl : k == POSITION_TP ? p.tp : p.vol; }
inline int OrdersTotal() { return (int)W.ord.size(); } inline ulong OrderGetTicket(int i) { W.curo = i; return W.ord[i].t; }
inline bool OrderSelect(ulong t) { for (size_t i = 0; i < W.ord.size(); i++) if (W.ord[i].t == t) { W.curo = i; return true; } return false; }
inline string OrderGetString(int) { return W.ord.at(W.curo).sym; } inline ll OrderGetInteger(int k) { Ord &o = W.ord.at(W.curo); return k == ORDER_POSITION_ID ? (ll)o.pid : k == ORDER_TIME_SETUP_MSC ? o.at : o.type; }
inline ll SymbolInfoInteger(const string &, int k) { return k == SYMBOL_FILLING_MODE ? W.fill : k == SYMBOL_TRADE_STOPS_LEVEL ? W.stops : k == SYMBOL_DIGITS ? 2 : W.exe; }
inline double NormalizeDouble(double v, int d) { double k = pow(10, d); return round(v * k) / k; }
inline bool OrderCalcProfit(int ty, const string &, double vol, double a, double b, double &out) { out = (ty == 0 ? b - a : a - b) * vol * 100; return true; }
inline double SymbolInfoDouble(const string &s, int k) { return k == SYMBOL_BID ? W.bid(s) : k == SYMBOL_ASK ? W.ask(s) : k == SYMBOL_VOLUME_MAX ? W.volmax : .01; }
inline bool OrderSend(MqlTradeRequest &q, MqlTradeResult &r) {
  if (q.action == TRADE_ACTION_SLTP) { W.slSends++; W.ms += W.slCost; uint sf = W.slFail ? W.slFail() : 0; if (sf && !W.slLost) { r.retcode = sf; return false; } for (auto &p : W.pos) if (p.t == q.position) { double px = p.type == 0 ? W.bid(p.sym) : W.ask(p.sym);
      if (q.sl > 0 && (p.type == 0 ? q.sl >= px : q.sl <= px)) { r.retcode = 10016; return false; } p.sl = q.sl; p.tp = q.tp; } r.retcode = sf ? sf : 10009; return !sf; }
  W.sends++; string sym = q.symbol; bool isOrd = q.action == TRADE_ACTION_REMOVE;
  if (isOrd) for (auto &o : W.ord) if (o.t == q.order) sym = o.sym;
  uint f = W.fail ? W.fail(sym, isOrd) : 0;
  if (!f && !isOrd && q.type_filling != ORDER_FILLING_RETURN && !(W.fill & (q.type_filling == ORDER_FILLING_IOC ? 2 : 1))) f = 10030;
  if (f && f != TRADE_RETCODE_TIMEOUT) { r.retcode = f; return false; }
  if (!isOrd && W.partial > 0) { double a = std::min(W.partial, q.volume); W.partial = 0; for (size_t i = 0; i < W.pos.size(); i++) if (W.pos[i].t == q.position) { double rest = q.volume - a; W.reduce(i, a); W.ord.push_back({W.next++, q.symbol, q.type, rest, 0, W.ms, q.position + W.idOff}); break; } r.retcode = 10010; return true; }
  auto act = [q, isOrd] {
    if (isOrd) { for (size_t i = 0; i < W.ord.size(); i++) if (W.ord[i].t == q.order) { W.ord.erase(W.ord.begin() + i); return; } return; }
    if (W.netting) { bool there = false; for (auto &p : W.pos) there |= p.t == q.position;
      if (W.idCheck && !there) return;   // 本物は「もう閉じている」（10036）で断る。idCheck = false は断らない業者を想定した厳しい方
      W.open(q.symbol, q.type, q.volume); return; }   // ネッティング口座: 2 回送ると逆向きに建ってしまう
    for (size_t i = 0; i < W.pos.size(); i++) if (W.pos[i].t == q.position) { W.reduce(i, std::min(q.volume, W.pos[i].vol)); return; } };
  if (W.lagMs) W.later.push_back({W.ms + W.lagMs, act}); else act();
  r.retcode = f ? f : TRADE_RETCODE_DONE; if (!f && !isOrd) { r.order = 900000 + W.sends; W.filled[r.order] = true; } return !f; }
inline void ObjectCreate(int, const string &, int, int, int, int) {} inline void ObjectSetInteger(int, const string &n, int k, ll v) { W.obji[n + "|" + string(k)] = v; }
inline ll ObjectGetInteger(int, const string &n, int k) { return W.obji[n + "|" + string(k)]; } inline void ObjectSetString(int, const string &n, int k, const string &v) { if (k == OBJPROP_TEXT) W.objs[n] = v; }
inline void ObjectsDeleteAll(int, const string &) {} inline void ChartRedraw(int) {} inline bool EventSetMillisecondTimer(int) { return true; } inline bool EventSetTimer(int) { return true; } inline void EventKillTimer() {}
