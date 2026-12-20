@echo off
setlocal
chcp 65001 >nul
cd /d "%~dp0"

echo [1/4] 安装依赖...
python -m pip install --upgrade pip
python -m pip install -r requirements.txt pyinstaller
if errorlevel 1 goto :error

echo [2/4] 构建图形界面 PDF压缩工具.exe ...
pyinstaller --noconfirm --clean --onefile --windowed ^
  --name "PDF压缩工具" ^
  --icon icon.ico ^
  --collect-all tkinterdnd2 ^
  --hidden-import pdf_tool ^
  --exclude-module onnxruntime ^
  --exclude-module pymupdf4llm ^
  --exclude-module pymupdf_layout ^
  --exclude-module pymupdf.layout ^
  --exclude-module networkx ^
  --exclude-module psutil ^
  --exclude-module yaml ^
  --exclude-module tabulate ^
  --exclude-module scipy ^
  --exclude-module matplotlib ^
  --exclude-module pandas ^
  gui.py
if errorlevel 1 goto :error

echo [3/4] 构建命令行 pdf-shrink.exe ...
pyinstaller --noconfirm --clean --onefile --console ^
  --name pdf-shrink ^
  --hidden-import pdf_tool ^
  --exclude-module onnxruntime ^
  --exclude-module pymupdf4llm ^
  --exclude-module pymupdf_layout ^
  --exclude-module pymupdf.layout ^
  --exclude-module networkx ^
  --exclude-module psutil ^
  --exclude-module yaml ^
  --exclude-module tabulate ^
  --exclude-module scipy ^
  --exclude-module matplotlib ^
  --exclude-module pandas ^
  pdf_tool.py
if errorlevel 1 goto :error

echo [4/4] 打包 zip...
powershell -NoProfile -Command "Compress-Archive -Path 'dist\PDF压缩工具.exe','dist\pdf-shrink.exe' -DestinationPath 'dist\pdf-shrinker-windows.zip' -Force"
if errorlevel 1 goto :error

echo.
echo 构建完成：
echo   %~dp0dist\PDF压缩工具.exe
echo   %~dp0dist\pdf-shrink.exe
echo   %~dp0dist\pdf-shrinker-windows.zip
exit /b 0

:error
echo.
echo 构建失败，请检查上面的错误信息。
exit /b 1
