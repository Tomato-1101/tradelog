#!/bin/bash
# Windows の MT5（Exness）から復習用のデータを書き出して Mac の data/mt5/<取引日>/ へ取ってくる。
#   scripts/mt5.sh install            書き出しの台本（apps/mt5/export_mt5.py）を Windows に置き、タスクを登録する
#   scripts/mt5.sh export [日付...]   書き出して取ってくる（日付は取引日 YYYY-MM-DD。省略時は今の取引日）
#   scripts/mt5.sh ind                apps/mt5/indicators/*.mq5 を Windows の MQL5\Indicators\tradelog に置いてコンパイルする
#   scripts/mt5.sh scan [日数]        前 N 日（既定 90）の取引日ごとの建てた回数だけを出す（何も書き出さない）
#   scripts/mt5.sh dash               損益のダッシュボード（apps/mt5/dashboard）を Windows に置いて常駐させる（直した後もこれで入れ替え）
#   scripts/mt5.sh cloud              どこからでも見られる所（apps/mt5/cloud、Cloudflare）へ配備し、Windows から送るようにする（直した後もこれ）
# 取引日は日本時間 07:00 から翌 07:00（金の毎日の休場が 07:00 前後なので、夜中の取引は前の日に入る）。
# 書き出しは注文・決済を一切しない。Windows に要るのは Python と MetaQuotes 公式の MetaTrader5 部品（pip --user で入れた）。
# SSH の中からは動いている MT5 に届かないので、利用者の画面の中で動くタスク（LogonType Interactive）を起こして動かす。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
. "$HERE/win-lib.sh"

TASK="tradelog-mt5-export"
DASH_TASK="tradelog-mt5-dashboard"
REMOTE_DIR="tradelog/mt5"            # %USERPROFILE% からの相対
REMOTE_OUT="tradelog/data/mt5"
PYW='C:\Users\Tomato\AppData\Local\Programs\Python\Python312\pythonw.exe'
WAIT_SEC="${MT5_WAIT_SEC:-240}"      # 書き出しを待つ上限

log() { echo "[mt5] $*"; }

mt5_data_dir() {
  if [ -n "${TRADELOG_DATA:-}" ]; then echo "$TRADELOG_DATA/mt5"; return; fi
  local common
  common="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common="$ROOT/.git"
  echo "$(dirname "$common")/data/mt5"
}

# 今の取引日（日本時間 07:00 より前なら前の日）
current_day() { TZ=Asia/Tokyo date -v-7H +%Y-%m-%d; }

win_check_conf || exit 1
win_shell || { log "Windows（$WIN_HOST）につながらない"; exit 1; }

case "${1:-}" in
  install)
    win_put "$ROOT/apps/mt5/export_mt5.py" "$REMOTE_DIR/export_mt5.py" || { log "台本を送れなかった"; exit 1; }
    win_ps "
      # SSH のセッションでは USERDOMAIN が WORKGROUP になるので、実際のアカウント名（PC名\\ユーザー）を使う
      \$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
      \$py = Join-Path \$env:USERPROFILE '$REMOTE_DIR\\export_mt5.py'.Replace('/', '\\')
      \$a = New-ScheduledTaskAction -Execute '$PYW' -Argument ('\"' + \$py + '\"') -WorkingDirectory (Split-Path \$py)
      \$p = New-ScheduledTaskPrincipal -UserId \$user -LogonType Interactive -RunLevel Limited
      \$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
      Register-ScheduledTask -TaskName '$TASK' -Description 'tradelog: MT5 の約定・足・ティックを復習用に書き出す（注文はしない）' -Action \$a -Principal \$p -Settings \$s -Force | Out-Null
      Get-ScheduledTask -TaskName '$TASK' | Select-Object TaskName, State | Format-List | Out-String"
    ;;
  dash)
    # 履歴を読み続けて http://127.0.0.1:8770 に出す（読み取りだけ）。ログオン時に始まり、落ちていれば 1 分以内に起こし直す。
    # 新しい版は別のフォルダに揃えてから入れ替え、動き出さなければ前の版とタスクに戻す
    win_ps "New-Item -ItemType Directory -Force (Join-Path \$env:USERPROFILE '$REMOTE_DIR\\dashboard-new'.Replace('/', '\\')) | Out-Null" >/dev/null
    for f in dashboard.py dashboard.html cloud.py; do
      win_put "$ROOT/apps/mt5/dashboard/$f" "$REMOTE_DIR/dashboard-new/$f" || { log "送れなかった: $f（動いている版はそのまま）"; exit 1; }
    done
    sums="$(cd "$ROOT/apps/mt5/dashboard" && shasum -a 256 dashboard.py dashboard.html cloud.py | awk '{printf "%s%s", (NR > 1 ? "," : ""), toupper($1)}')"
    out="$(win_ps "
      \$ErrorActionPreference = 'Stop'
      \$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
      \$base = Join-Path \$env:USERPROFILE '$REMOTE_DIR'.Replace('/', '\\')
      \$dir = Join-Path \$base 'dashboard'; \$new = Join-Path \$base 'dashboard-new'; \$old = Join-Path \$base 'dashboard-old'
      \$py = Join-Path \$dir 'dashboard.py'
      \$files = 'dashboard.py', 'dashboard.html', 'cloud.py'
      \$up = { try { (Invoke-WebRequest -UseBasicParsing -TimeoutSec 3 http://127.0.0.1:8770/healthz).Content -eq 'mt5-dashboard' } catch { \$false } }
      \$halt = {
        if (Get-ScheduledTask -TaskName '$DASH_TASK' -ErrorAction SilentlyContinue) {
          Disable-ScheduledTask -TaskName '$DASH_TASK' | Out-Null; Stop-ScheduledTask -TaskName '$DASH_TASK'
          for (\$i = 0; \$i -lt 10 -and (& \$up); \$i++) { Start-Sleep 1 }
        }
        if (& \$up) { throw 'ダッシュボードが止まらない' }
      }
      \$start = {
        Start-ScheduledTask -TaskName '$DASH_TASK'
        for (\$i = 0; \$i -lt 15 -and -not (& \$up); \$i++) { Start-Sleep 1 }
        Start-Sleep 8
        if (-not (& \$up)) { throw 'ダッシュボードが起動しない' }
      }
      \$got = (\$files | ForEach-Object { (Get-FileHash -Algorithm SHA256 (Join-Path \$new \$_)).Hash }) -join ','
      if (\$got -ne '$sums') { throw '送ったファイルの中身が違う（動いている版はそのまま）' }
      \$xml = if (Get-ScheduledTask -TaskName '$DASH_TASK' -ErrorAction SilentlyContinue) { Export-ScheduledTask -TaskName '$DASH_TASK' } else { \$null }
      New-Item -ItemType Directory -Force \$dir, \$old | Out-Null
      # 控えを取るのは今の版が動いている時だけ（前の入れ替えに失敗した版で、最後に動いていた版の控えを潰さない）
      if ((& \$up) -or -not (Test-Path (Join-Path \$old 'dashboard.py'))) {
        \$files | ForEach-Object { if (Test-Path (Join-Path \$dir \$_)) { Copy-Item -Force (Join-Path \$dir \$_) \$old } }
      }
      try {
        & \$halt
        \$files | ForEach-Object { Copy-Item -Force (Join-Path \$new \$_) \$dir }
        \$a = New-ScheduledTaskAction -Execute '$PYW' -Argument ('\"' + \$py + '\"') -WorkingDirectory \$dir
        \$p = New-ScheduledTaskPrincipal -UserId \$user -LogonType Interactive -RunLevel Limited
        \$t = @((New-ScheduledTaskTrigger -AtLogOn -User \$user), (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)))
        \$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName '$DASH_TASK' -Description 'tradelog: MT5 の損益のダッシュボード（読み取りだけ・注文はしない）' -Action \$a -Principal \$p -Trigger \$t -Settings \$s -Force | Out-Null
        & \$start
        try { Set-Content -Encoding ASCII -Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'MT5 Dashboard.url') -Value \"[InternetShortcut]\`r\`nURL=http://127.0.0.1:8770/\" } catch { 'デスクトップのショートカットは作れなかった: ' + \$_ }
        Get-Content (Join-Path \$dir 'dashboard.log') -Tail 5 -Encoding UTF8
        'DASH_OK'
      } catch {
        'FAILED: ' + \$_
        Get-Content (Join-Path \$dir 'dashboard.log') -Tail 15 -Encoding UTF8 -ErrorAction SilentlyContinue
        if (\$xml) {
          try {
            & \$halt
            \$files | ForEach-Object { if (Test-Path (Join-Path \$old \$_)) { Copy-Item -Force (Join-Path \$old \$_) \$dir } }
            Register-ScheduledTask -TaskName '$DASH_TASK' -Xml \$xml -Force | Out-Null
            Enable-ScheduledTask -TaskName '$DASH_TASK' | Out-Null
            & \$start
            'ROLLED_BACK'
          } catch {
            'ROLLBACK_FAILED: ' + \$_
            Enable-ScheduledTask -TaskName '$DASH_TASK' -ErrorAction SilentlyContinue | Out-Null  # 次のログオンで起き上がれるように
            Get-ScheduledTask -TaskName '$DASH_TASK' -ErrorAction SilentlyContinue | Select-Object TaskName, State | Format-List | Out-String
          }
        }
      }")"
    printf '%s\n' "$out"
    printf '%s\n' "$out" | grep -qx DASH_OK || {
      printf '%s\n' "$out" | grep -qx ROLLED_BACK && log "新しい版が動かなかったので、前の版に戻した" || log "ダッシュボードを入れ替えられなかった"
      exit 1
    }
    ;;
  cloud)
    # 書き込みの合言葉は Windows の中で作って cloud.json に置き、外へ出すのはハッシュだけ（Mac にも Cloudflare にも合言葉は無い）。
    # 住所はリポジトリが公開なので書かず、最初の配備の時に推測できない名前を作って手元に残す
    name_file="$HOME/.config/tradelog/mt5-cloud-name"
    mkdir -p "$(dirname "$name_file")"
    if [ ! -s "$name_file" ]; then (umask 077; echo "mt5-$(openssl rand -hex 8)" >"$name_file") || exit 1; fi
    name="$(cat "$name_file")"
    [[ "$name" =~ ^[a-z0-9-]+$ ]] || { log "名前の形が違う: $name_file"; exit 1; }
    conf="\$f = Join-Path \$env:USERPROFILE '$REMOTE_DIR\\cloud.json'.Replace('/', '\\')
      \$ErrorActionPreference = 'Stop'
      \$c = if (Test-Path \$f) { Get-Content \$f -Raw -Encoding UTF8 | ConvertFrom-Json } else { \$null }
      New-Item -ItemType Directory -Force (Split-Path \$f) | Out-Null
      \$save = { [IO.File]::WriteAllText(\"\$f.part\", (\$c | ConvertTo-Json)); Move-Item -Force \"\$f.part\" \$f }"
    hash="$(win_ps "$conf
      if (-not \$c) {
        \$b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes(\$b)
        \$c = [pscustomobject]@{ url = ''; token = -join (\$b | ForEach-Object { \$_.ToString('x2') }) }; & \$save
      }
      -join ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes(\$c.token)) | ForEach-Object { \$_.ToString('x2') })" | tail -1)"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { log "Windows で合言葉を用意できなかった"; exit 1; }
    out="$(cd "$ROOT/apps/mt5/cloud" && wrangler deploy --name "$name" --var "PUSH_HASH:$hash" 2>&1)" || { printf '%s\n' "$out"; log "配備できなかった"; exit 1; }
    url="$(printf '%s\n' "$out" | grep -oE "https://$name\.[a-z0-9-]+\.workers\.dev" | head -1)"
    [ -n "$url" ] || { printf '%s\n' "$out"; log "配備した住所が分からない"; exit 1; }
    [ "$(win_ps "$conf
      if (\$c.url -ne '$url') { \$c.url = '$url'; & \$save }; 'SAVED'" | tail -1)" = SAVED ] || { log "住所を Windows に書けなかった"; exit 1; }
    log "配備した: $url"
    # 画面は中継と Windows の両方に入っているので、毎回どちらも入れ替える（前に途中で失敗していても、回し直せば直る）
    "$0" dash || exit 1
    sent="$(win_ps "\$f = Join-Path \$env:USERPROFILE '$REMOTE_DIR\\dashboard\\dashboard.log'.Replace('/', '\\')
      for (\$i = 0; \$i -lt 20; \$i++) {
        \$last = Get-Content \$f -Encoding UTF8 | Select-String -Pattern ' 起動 http', ' 外の画面への送信' | Select-Object -Last 1
        if (\$last -match '送信を始めた') { 'SENDING'; break }
        Start-Sleep 1
      }
      [string]\$last" | tail -2)"
    printf '%s\n' "$sent" | grep -qx SENDING || { log "配備はできたが、Windows から送れていない: $sent"; exit 1; }
    log "Windows から送っている: $url"
    ;;
  ind)
    IND_REMOTE="AppData/Roaming/MetaQuotes/Terminal/53785E099C927DB68A545C249CDBCE06/MQL5/Indicators/tradelog"
    win_ps "New-Item -ItemType Directory -Force (Join-Path \$env:USERPROFILE '$IND_REMOTE'.Replace('/', '\\')) | Out-Null" >/dev/null
    rc=0
    # 部品が読む DiagMark.mqh（止まりの診断。正本は Windows の mt5-scalp-windows の include。12-16）が無い時だけ置く。
    # ある時は向こうの版を使う（上書きしない）
    inc="AppData/Roaming/MetaQuotes/Terminal/53785E099C927DB68A545C249CDBCE06/MQL5/Include/DiagMark.mqh"
    if [ "$(win_ps "Test-Path (Join-Path \$env:USERPROFILE '$inc'.Replace('/', '\\'))" | tr -d '\r' | tail -1)" != True ]; then
      win_put "$ROOT/apps/mt5/include/DiagMark.mqh" "$inc" && log "DiagMark.mqh を置いた"
    fi
    # 名前を付けたらその部品だけ送る（例: ind TodayStats）。省くと全部
    shift; files=()
    if [ "$#" -gt 0 ]; then for n in "$@"; do files+=("$ROOT/apps/mt5/indicators/$n.mq5"); done
    else files=("$ROOT"/apps/mt5/indicators/*.mq5); fi
    for f in "${files[@]}"; do
      b="$(basename "$f" .mq5)"
      [ -f "$f" ] || { log "無い: $f"; rc=1; continue; }
      # Windows 側だけで直された版（別の作業が Windows で直接直した物）を上書きしない。
      # Windows の中身（改行の違いは無視）が、手元の版とも最後のコミットの版とも違えば止める。FORCE=1 で送る
      remote="$(win_ps "\$p = Join-Path \$env:USERPROFILE '$IND_REMOTE/$b.mq5'.Replace('/', '\\')
        if (Test-Path \$p) { \$b = [IO.File]::ReadAllBytes(\$p) | ? { \$_ -ne 13 }; -join ([Security.Cryptography.SHA256]::Create().ComputeHash([byte[]]\$b) | % { \$_.ToString('x2') }) } else { 'none' }" | tr -d '\r' | tail -1)"
      here="$(tr -d '\r' <"$f" | shasum -a 256 | cut -c1-64)"
      committed="$(git -C "$ROOT" show "HEAD:apps/mt5/indicators/$b.mq5" 2>/dev/null | tr -d '\r' | shasum -a 256 | cut -c1-64)"
      if [ "$remote" != none ] && [ "$remote" != "$here" ] && [ "$remote" != "$committed" ] && [ "${FORCE:-0}" != 1 ]; then
        log "送らない: $b（Windows 側が手元とも最後のコミットとも違う。別の作業が直した版を取り込んでから FORCE=1 で送る）"; rc=1; continue
      fi
      win_put "$f" "$IND_REMOTE/$b.mq5" || { log "送れなかった: $b"; rc=1; continue; }
      out="$(win_ps "
        \$d = Join-Path \$env:USERPROFILE '$IND_REMOTE'.Replace('/', '\\')
        \$src = Join-Path \$d '$b.mq5'; \$lg = Join-Path \$d '$b.log'
        Remove-Item \$lg -ErrorAction SilentlyContinue
        Start-Process -Wait -FilePath 'C:\\Program Files\\MetaTrader 5 EXNESS\\MetaEditor64.exe' -ArgumentList ('/compile:\"' + \$src + '\"'), ('/log:\"' + \$lg + '\"')
        if (Test-Path \$lg) { Get-Content \$lg -Encoding Unicode | Select-String -Pattern 'error|warning|Result' | % { \$_.Line } }
        if (Test-Path (Join-Path \$d '$b.ex5')) { 'EX5 ' + (Get-Item (Join-Path \$d '$b.ex5')).LastWriteTime.ToString('s') }")"
      log "$b: $(printf '%s' "$out" | tr '\r' ' ' | tail -5)"
      printf '%s' "$out" | grep -q 'Result: 0 errors' || rc=1
    done
    exit $rc
    ;;
  export|scan)
    mode="$1"; shift
    scan_n=0; days=()
    if [ "$mode" = scan ]; then scan_n="${1:-90}"; [[ "$scan_n" =~ ^[0-9]+$ ]] || { log "日数の形が違う: $scan_n"; exit 1; }
    else days=("$@"); [ "${#days[@]}" -gt 0 ] || days=("$(current_day)"); fi
    for d in "${days[@]+"${days[@]}"}"; do
      [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { log "日付の形が違う: $d"; exit 1; }
    done
    rid="$(date +%s)-$$"
    req="$(mktemp -t mt5req)"
    trap 'rm -f "$req"' EXIT
    printf '{"id":"%s","scan_days":%s,"days":[%s]}\n' "$rid" "$scan_n" "$( [ "${#days[@]}" -gt 0 ] && printf '"%s",' "${days[@]}" | sed 's/,$//')" >"$req"
    win_put "$req" "$REMOTE_DIR/request.json" || { log "依頼を送れなかった"; exit 1; }
    win_ps "Remove-Item (Join-Path \$env:USERPROFILE '$REMOTE_DIR\\status.json'.Replace('/', '\\')) -ErrorAction SilentlyContinue; Start-ScheduledTask -TaskName '$TASK'" >/dev/null || { log "タスクを起こせなかった（install 済みか確かめる）"; exit 1; }
    log "書き出し中: ${days[*]:-} ${scan_n/#0/}（最大 ${WAIT_SEC} 秒待つ）"
    status="" t0=$SECONDS
    while [ $((SECONDS - t0)) -lt "$WAIT_SEC" ]; do
      sleep 3
      status="$(win_ps "\$f = Join-Path \$env:USERPROFILE '$REMOTE_DIR\\status.json'.Replace('/', '\\'); if (Test-Path \$f) { Get-Content \$f -Raw -Encoding UTF8 }")"
      if [ -n "$status" ] && printf '%s' "$status" | grep -q "\"request_id\": \"$rid\"\|\"error\""; then break; fi
      status=""
    done
    [ -n "$status" ] || { log "${WAIT_SEC} 秒待っても終わらなかった"; exit 1; }
    if ! printf '%s' "$status" | python3 -c 'import json,sys; s=json.load(sys.stdin); sys.exit(0 if s.get("ok") else 1)'; then
      log "Windows で失敗した:"; printf '%s\n' "$status"; exit 1
    fi
    if [ "$mode" = scan ]; then
      printf '%s' "$status" | python3 -c 'import json,sys; s=json.load(sys.stdin); c=s.get("scan",{}); [print(d, n) for d,n in c.items()]; print("合計", len(c), "日", sum(c.values()), "回")'
      exit 0
    fi
    DEST="$(mt5_data_dir)"
    for d in "${days[@]}"; do
      listing="$(win_ps "\$d = Join-Path \$env:USERPROFILE '$REMOTE_OUT/$d'.Replace('/', '\\'); if (Test-Path \$d) { Get-ChildItem -LiteralPath \$d -File | Where-Object { \$_.Extension -ne '.part' } | ForEach-Object { \$_.Name + \"\`t\" + \$_.Length } }")"
      mkdir -p "$DEST/$d"
      n=0
      while IFS=$'\t' read -r name size; do
        [ -n "$name" ] || continue
        case "$name" in *..*|*/*) continue ;; esac
        win_get "$REMOTE_OUT/$d/$name" "$DEST/$d/$name.part" || { rm -f "$DEST/$d/$name.part"; log "取れなかった: $d/$name"; continue; }
        if [ "$(stat -f%z "$DEST/$d/$name.part")" = "$size" ]; then mv -f "$DEST/$d/$name.part" "$DEST/$d/$name"; n=$((n + 1)); else rm -f "$DEST/$d/$name.part"; log "大きさが合わない: $d/$name"; fi
      done <<<"$listing"
      # 理由のファイルは押した日にしか無い。Windows 側で無くなった時に古い物を残さない
      grep -q '^entry_reasons.csv'$'\t' <<<"$listing" || rm -f "$DEST/$d/entry_reasons.csv"
      log "$d: $n ファイル → $DEST/$d（$(du -sh "$DEST/$d" | cut -f1)）"
    done
    ;;
  *)
    sed -n 2,8p "$0"; exit 1 ;;
esac
