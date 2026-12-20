# Windows 版本

Windows 版本使用 Python + PyMuPDF + Pillow + NumPy 实现，界面使用系统自带的 Tkinter，可打包为独立 EXE，不需要用户安装 Python。

## 直接使用

在 [Releases](https://github.com/miettekitty-rgb/pdf-shrinker/releases) 下载 `pdf-shrinker-windows.zip`，解压后包含：

- `PDF压缩工具.exe`：双击打开图形界面
- `pdf-shrink.exe`：命令行工具

> 首次运行如果 Windows SmartScreen 提示“Windows 已保护你的电脑”，点击“更多信息” → “仍要运行”即可。

### 图形界面

1. 双击 `PDF压缩工具.exe`。
2. 选择 **压缩 PDF** 或 **PDF 转 Word**。
3. 把 PDF 拖进虚线框，或点击虚线框选择文件。
4. 完成后点击“打开所在文件夹”。

输出文件保存在原文件旁边：

- 压缩：`原名-compressed.pdf`（重名时自动加 `-2`、`-3`）
- 转 Word：`原名.docx`（重名时自动加 `-2`、`-3`）

### 命令行

```bat
pdf-shrink.exe 大文件.pdf

pdf-shrink.exe 大文件.pdf -t 20 -o 小文件.pdf

pdf-shrink.exe 报告.pdf --to-word

pdf-shrink.exe 报告.pdf -w -o 报告.docx

pdf-shrink.exe *.pdf --to-word -d .\word
```

参数与 macOS 版本一致：

```
-t, --target <MB>    压缩目标大小，单位 MB（默认 20，支持 20、20M、20MB）
-w, --to-word        转为 Word（.docx），保持原排版与文字位置
--dpi <N>            转 Word 时页面背景图的分辨率（默认 180，范围 72–300）
-o, --output <path>  输出文件（仅单个输入时可用）
-d, --out-dir <dir>  输出目录
-f, --force          允许覆盖已存在的输出文件
-q, --quiet          只输出最终结果
```

## 从源码运行（开发）

需要 Python 3.10+（64 位）。

```bat
cd windows
python -m pip install -r requirements.txt
python gui.py
```

命令行方式：

```bat
python pdf_tool.py 大文件.pdf -t 20
python pdf_tool.py 报告.pdf --to-word
```

## 自己构建 EXE

在 Windows 上双击运行：

```bat
windows\build_windows.bat
```

脚本会安装 PyInstaller，生成：

- `windows\dist\PDF压缩工具.exe`
- `windows\dist\pdf-shrink.exe`
- `windows\dist\pdf-shrinker-windows.zip`

GitHub Actions 也会在推送 `v*` 标签时自动在 Windows 环境构建并上传 Release，见 `.github/workflows/windows-build.yml`。

## 实现说明

- **PDF 压缩**：
  1. 先用 PyMuPDF `rewrite_images()` 重压缩图片、字体子集化、清理对象；满足目标时保留文字和矢量。
  2. 不够小时，用 PyMuPDF 逐页渲染为 JPEG，再写入手写轻量 PDF；对 16 个画质档位做二分查找，选择满足目标大小的最高画质。
  3. 自动处理旋转页、裁剪框和异常大的页面尺寸。

- **PDF 转 Word**：
  1. 用 PyMuPDF 提取每行文字的位置、字体、字号、粗体/斜体、颜色标记。
  2. 每行生成一个绝对定位的 Word 文本框（DrawingML），零边距、不换行，并用 `w:w` 横向缩放让行宽贴合原 PDF。
  3. 将原页面渲染为背景图，采样背景色并擦除原文字像素，保留图片、色块、线条和图标。
  4. 每页一个节，页面尺寸和方向与原 PDF 一致。
  5. `/Rotate` 旋转页和扫描页使用整页背景图，保证显示方向与版面完全一致。

## 注意事项

- 普通 PDF 的文字可编辑；扫描件/没有文字层的 PDF 会转成整页图片。
- 旋转页使用整页图片，文字不可编辑。
- Figma 等导出的 Type3 字体会用系统字体替代，并用横向缩放保持行宽，字形细节可能与原 PDF 略有差异。
- 复杂照片背景上的文字擦除可能有轻微痕迹。
- 目标大小按 `1 MB = 1024 × 1024 字节` 计算。
