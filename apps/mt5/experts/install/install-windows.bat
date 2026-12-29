@echo off
chcp 932 >nul
rem 資金ガード（EquityGuard）を、このパソコンの MT5 全部の Experts フォルダに入れる。
rem 入れただけでは動かない（チャートに載せた時に動く）ので、MT5 が複数あっても入れる先を選ばせない。
setlocal DisableDelayedExpansion
title 資金ガードを入れる
set "SRC=%~dp0EquityGuard.ex5"
set /a N=0, NG=0
echo.
if not exist "%SRC%" goto nofile
for /d %%D in ("%APPDATA%\MetaQuotes\Terminal\*") do if exist "%%~D\MQL5\Experts\" call :one "%%~D"
echo.
if %NG% gtr 0 goto failed
if %N% equ 0 goto nomt5
echo 入りました。続きは MT5 でします。
echo.
echo  1. MT5 を一度閉じて、開き直す
echo  2. 左の「ナビゲータ」の「エキスパートアドバイザ」から、EquityGuard をチャートへドラッグする
echo.
echo 【注意】載せた瞬間から働きます。いまの含み損が 5%% を超えていると、すぐに全部決済します。
echo 載せる前に「資金ガードの使い方.pdf」の最初のページを読んでください。
goto done

:one
set "FROM="
if exist "%~1\origin.txt" for /f "usebackq delims=" %%L in (`type "%~1\origin.txt"`) do set "FROM=%%L"
rem もう消した MT5 の残りには入れない
if defined FROM if not exist "%FROM%\terminal64.exe" exit /b 0
copy /y "%SRC%" "%~1\MQL5\Experts\EquityGuard.ex5" >nul 2>&1
fc /b "%SRC%" "%~1\MQL5\Experts\EquityGuard.ex5" >nul 2>&1
if errorlevel 1 goto one_ng
set /a N+=1
echo 入れた MT5: "%FROM%"
exit /b 0
:one_ng
set /a NG+=1
echo 入れられなかった MT5: "%FROM%"
exit /b 0

:nofile
echo EquityGuard.ex5 が見つかりません。
echo zip を右クリックして「すべて展開」を選び、出てきたフォルダの中でもう一度ダブルクリックしてください。
goto done
:nomt5
echo MT5 が見つかりませんでした。MT5 を一度開いてから、もう一度ダブルクリックしてください。
echo それでも出る時は、PDF の「手で入れる時」のとおりに入れてください。
goto done
:failed
echo 入れられない MT5 がありました。MT5 を閉じてから、もう一度ダブルクリックしてください。
echo それでも出る時は、PDF の「手で入れる時」のとおりに入れてください。
:done
echo.
pause
