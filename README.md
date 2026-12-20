# PDF 压缩工具

macOS / Windows 小工具，支持两个功能：

1. **压缩 PDF**：把 PDF 压到指定大小以内，例如 100 MB 压到 20 MB 以内。
2. **PDF 转 Word**：把 PDF 转成 `.docx`，用绝对定位文本框保持原来的行位置、字号和排版。

macOS 版只使用系统自带的 PDFKit / CoreGraphics / ImageIO / AppKit；Windows 版使用 Python + PyMuPDF，并打包为独立 EXE，使用时不需要安装 Python。

- GitHub 仓库：https://github.com/miettekitty-rgb/pdf-shrinker
- 已打包版本：在 [Releases](https://github.com/miettekitty-rgb/pdf-shrinker/releases) 下载 macOS / Windows 压缩包

## 直接使用

### Windows

在 Releases 下载 `pdf-shrinker-windows.zip`，解压后直接运行（无需安装 Python）：

- `PDF压缩工具.exe`：图形界面
- `pdf-shrink.exe`：命令行工具

Windows 源码在 `windows/`，详细说明见 [windows/README_WINDOWS.md](windows/README_WINDOWS.md)。

### macOS 图形界面（推荐）

从 Releases 下载并解压，或在源码目录运行 `./build.sh`，然后双击打开：

```
PDF压缩工具.app
```

> 如果 macOS 提示“无法验证开发者”，在 App 上右键选择“打开”即可。

窗口右上角可以切换 **压缩 PDF** / **PDF 转 Word**。

**压缩 PDF：**

1. 在“目标大小”里填 `20`（单位 MB）。
2. 把 PDF 拖进虚线框，或点击“选择 PDF 并压缩”。
3. 完成后点击“在访达中显示”。

**PDF 转 Word：**

1. 切换到“PDF 转 Word”。
2. 把 PDF 拖进虚线框，或点击“选择 PDF 并转 Word”。
3. 完成后点击“在访达中显示”，输出为原文件旁边的 `原名.docx`。

也可以把 PDF 直接拖到 App 图标上（默认执行压缩）。

### macOS 命令行

```bash
# 压缩：默认压到 20 MB 以内
./pdf-shrink 大文件.pdf

# 指定压缩目标大小和输出文件
./pdf-shrink 大文件.pdf -t 20 -o 小文件.pdf

# 批量压缩到 out 目录
./pdf-shrink *.pdf -t 5 -d ./out

# PDF 转 Word（保持排版）
./pdf-shrink 报告.pdf --to-word

# 指定 Word 输出文件
./pdf-shrink 报告.pdf -w -o 报告.docx

# 批量转 Word
./pdf-shrink *.pdf --to-word -d ./word

# 调整转 Word 时页面背景图分辨率（默认 180，范围 72–300）
./pdf-shrink 报告.pdf --to-word --dpi 220
```

常用参数：

```
-t, --target <MB>    压缩目标大小，单位 MB（默认 20，支持 20、20M、20MB）
-w, --to-word        转为 Word（.docx），保持原排版与文字位置
--dpi <N>            转 Word 时页面背景图的分辨率（默认 180）
-o, --output <path>  输出文件（仅单个输入时可用）
-d, --out-dir <dir>  输出目录
-f, --force          允许覆盖已存在的输出文件
-q, --quiet          只输出最终结果
```

## 压缩实现思路

分两个阶段：

1. **保留文字优化**：用 PDFKit 把内嵌图片转成 JPEG、按屏幕优化图片并压缩对象。若已满足目标大小就结束，文字仍可选中、搜索。
2. **画面压缩**：如果还不够小，用 CoreGraphics 把每页渲染成 JPEG，再写入一个手写的轻量 PDF。
   - 图片以 `/DCTDecode` 原样嵌入，几乎没有额外结构开销。
   - 使用二分查找在 16 个画质档位（300 DPI / JPEG 90% → 28 DPI / JPEG 42%）中找到满足目标大小的最高画质档位，通常 4 轮即可。
   - 自动处理页面旋转、裁剪框，以及“把像素值直接当页面尺寸”的异常大页面（归一到 A4 长边）。

## PDF 转 Word 实现思路

目标是把每一行文字放回原来的绝对位置，而不是重新排版成普通段落：

1. 用 PDFKit 提取每行文字的文本、字号、粗体/斜体、位置和尺寸；修复 PDF 提取时在英文单词或汉字之间插入的多余空格。
2. 每一行生成一个 **绝对定位的 Word 文本框**（DrawingML `wps:wsp` + `wp:anchor`），坐标相对页面左上角，文本框零边距、不换行。
3. 用 Word 的字符横向缩放 `w:w` 微调每行宽度，让替代字体的行宽尽量贴合原 PDF 行宽，避免和相邻文字重叠。
4. 把原 PDF 页面渲染成背景图，按文字框位置采样背景色并擦除原文字像素；图片、色块、图标、分隔线等非文字内容保留在背景图中。
5. 用背景图 + 文本框写入 `.docx`，每页一个节，页面尺寸、方向和零页边距与原 PDF 一致。
6. `/Rotate` 旋转页和扫描页（无文字层）直接使用整页背景图，保证显示方向与版面完全一致。

## 注意事项

**压缩：**

- 扫描件/图片型 PDF 压缩效果最好；纯文字 PDF 本身已经很小，压到很低时会走画面压缩，文字变成图片。
- 画面压缩后的 PDF 文字不可选中；如果希望保留文字，把目标大小设置得宽松一些，让第一阶段就能满足。
- 加密 PDF 需要先解除密码。
- 目标大小按 `1 MB = 1024 × 1024 字节` 计算，成品保证不超过目标值。

**PDF 转 Word：**

- 普通 PDF 的文字会变成可编辑文本框；页面中的图片、色块、线条由背景图保留。
- 旋转页（`/Rotate 90/180/270`）为了兼容所有 DOCX 查看器，使用整页图片，文字不可编辑。
- 扫描件/没有文字层的 PDF 会转成整页图片，文字不可编辑；需要可编辑文字时先做 OCR。
- 部分 PDF（例如 Figma 导出的 Type3 字体）无法恢复原始字体名称，会用系统字体替代并按原行宽做横向缩放；文字位置与行宽保持，但字形细节可能与原 PDF 略有差异。
- 复杂背景上的文字擦除采用背景取色，照片上叠加的文字可能有轻微痕迹。
- 转出的文件由“绝对定位文本框 + 背景图”组成，适合保持版面和逐行修改；如果需要正常的段落流式重排，可在 Word 中再另存或调整。

## 从源码构建

### macOS

需要 macOS 13+ 和 Xcode Command Line Tools：

```bash
xcode-select --install   # 如果还没装
cd pdf-shrinker
./build.sh
```

构建产物：

- `pdf-shrink`：命令行工具
- `PDF压缩工具.app`：双击运行的 App

### Windows

在 Windows 上运行：

```bat
windows\build_windows.bat
```

或安装 Python 3.10+ 后直接运行 `python windows/gui.py`。GitHub Actions 会在推送 `v*` 标签时自动构建 Windows EXE 并上传到 Release。

## 目录结构

```
pdf-shrinker/
├── Sources/
│   ├── PDFShrinkCore.swift   # 压缩核心：两阶段压缩、二分画质、PDF 写入
│   ├── PDFToWord.swift       # PDF 转 Word：文字定位、背景擦除、DOCX 生成
│   ├── main.swift            # 命令行入口
│   └── App.swift             # AppKit 图形界面
├── Resources/
│   └── Info.plist
├── windows/
│   ├── pdf_tool.py           # 跨平台核心：压缩、PDF 转 Word、DOCX 生成
│   ├── gui.py                # Windows 图形界面（Tkinter）
│   ├── requirements.txt
│   ├── build_windows.bat
│   ├── icon.ico
│   └── README_WINDOWS.md
├── .github/workflows/
│   └── windows-build.yml     # 自动构建 Windows EXE
├── build.sh
└── LICENSE
```
