"""EquityGuard.mq5 を C++ に直して、にせものの MT5（mock.h）の上で動かす。Mac だけで動き、口座にはつながらない。
使い方: python3 apps/mt5/experts/test/test_equity_guard.py（clang++ が要る）"""
import pathlib
import re
import subprocess
import sys
import tempfile

here = pathlib.Path(__file__).resolve().parent
src = (here.parent / "EquityGuard.mq5").read_text(encoding="utf-8-sig")
src = re.sub(r"^#property.*$|^input group.*$", "", src, flags=re.M)
src = re.sub(r"^input\s+", "", src, flags=re.M)
src = re.sub(r"C'(\d+),(\d+),(\d+)'", r"(\1+\2*256+\3*65536)", src)
src = re.sub(r"\b(Target|Sent|string|ulong|ENUM_ORDER_TYPE_FILLING) +(\w+)\[\]", r"Arr<\1> \2", src)
src = re.sub(r"\blong\b", "ll", src)
src = src.replace('#define PFX "EG_"', '#define PFX string("EG_")')
src = src.replace("g_last[id] == NULL || ", "")
proto = "bool Loading(const long long ms); void ReadOff(); string OffKey(); int WaitMs(const uint rc); void CheckButton(); void Draw(); void Arm(const bool on); string BackupSymbol(const string s, const double room, const double slack); string ErrText(const uint rc); void Add(const unsigned long long ticket, const bool order, const double pl); string SetSl(const unsigned long long t, const double want, const double slack); bool Has(const unsigned long long ticket, const bool order);\n"
with tempfile.TemporaryDirectory() as d:
    cpp = pathlib.Path(d) / "t.cpp"
    cpp.write_text(f'#include "{here}/mock.h"\n{proto}{src}\n#include "{here}/cases.cpp"\n', encoding="utf-8")
    subprocess.run(["clang++", "-std=c++17", "-O1", "-g", "-fsanitize=address,undefined", "-Wno-format-security", "-o", f"{d}/t", str(cpp)], check=True)
    sys.exit(subprocess.run([f"{d}/t"]).returncode)
