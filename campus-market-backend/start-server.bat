@echo off
chcp 936 >nul
cd /d "%~dp0"
echo ============================================================
echo  校园集市 - 本机运行
echo  业务库 / 数仓：本机 MySQL 127.0.0.1:3306
echo  启动后浏览器访问 http://127.0.0.1:3000/
echo ============================================================
set PORT=3000

rem 解释器：优先 anaconda，找不到就用 PATH 里的 python
set PY=python
if exist "%USERPROFILE%\anaconda3\python.exe" set PY=%USERPROFILE%\anaconda3\python.exe

rem 数据库口令：环境变量 > 同目录 .env > 交互输入。不再写死 123456
if not defined MYSQL_PASSWORD if exist ".env" (
  for /f "usebackq tokens=1,* delims==" %%a in (`findstr /b /i "MYSQL_PASSWORD=" ".env"`) do set "MYSQL_PASSWORD=%%b"
)
rem 注意：口令含 & ^ % = 等 cmd 特殊字符时，上面这行 for/f 解析不可靠，
rem       请先在本窗口 set MYSQL_PASSWORD=口令 再启动，或把口令改到 server.py 的环境变量里。
if not defined MYSQL_PASSWORD (
  echo [错误] 未找到数据库口令。请复制 .env.example 为 .env 并填写 MYSQL_PASSWORD，
  echo        或先执行 set MYSQL_PASSWORD=你的口令 再运行本脚本。
  if not "%~1"=="-nopause" pause
  exit /b 1
)

echo 使用解释器：%PY%
start "" /min "%PY%" server.py
ping -n 5 127.0.0.1 >nul
start "" "http://127.0.0.1:3000/"
echo.
echo 服务已在后台最小化运行，关闭本窗口不会停止。
if not "%~1"=="-nopause" pause
