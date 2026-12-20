# PDF 压缩工具

[![macOS](https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white)](#下载安装)
[![Windows](https://img.shields.io/badge/Windows-10%2F11-0078D6?logo=windows&logoColor=white)](#下载安装)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Latest Release](https://img.shields.io/github/v/release/miettekitty-rgb/pdf-shrinker)](https://github.com/miettekitty-rgb/pdf-shrinker/releases)
[![Build Windows](https://github.com/miettekitty-rgb/pdf-shrinker/actions/workflows/windows-build.yml/badge.svg)](https://github.com/miettekitty-rgb/pdf-shrinker/actions/workflows/windows-build.yml)

一个本地运行的 PDF 小工具，支持 macOS 和 Windows：

- **压缩 PDF**：把 PDF 压到指定大小以内，例如 100 MB 压到 20 MB 以内。优先保留文字与矢量，不够小再栅格化，并自动选择满足目标大小的最高画质。
- **PDF 转 Word**：把 PDF 转成 `.docx`，用绝对定位文本框保持原来的行位置、字号和排版，文字可编辑。

所有处理都在本机完成，不上传文件，不需要联网。

## 功能亮点

| 功能 | 说明 |
| --- | --- |
| 指定大小压缩 | 输入目标 MB 数，自动找到不超过目标的最高画质档位 |
| 保留文字优先 | 图片/字体优化能达标时，不栅格化，文字仍可选中、搜索 |
| 固定排版转 Word | 每行文字绝对定位，保留原页面尺寸、方向、零页边距 |
| 背景保留 | 图片、色块、图标、分隔线留在背景图中，原文字区域被擦除并替换为可编辑文本 |
| 批量处理 | 命令行支持多个 PDF、通配符和输出目录 |
| 双平台 | macOS 原生 Swift/AppKit；Windows 独立 EXE，无需安装 Python |

## 下载安装

| 平台 | 直接下载 | 解压后 |
| --- | --- | --- |
| macOS 13+ | [pdf-shrinker-v1.0.0-macOS.zip](https://github.com/miettekitty-rgb/pdf-shrinker/releases/download/v1.0.0/pdf-shrinker-v1.0.0-macOS.zip) | `PDF压缩工具.app`、`pdf-shrink` |
| Windows 10/11 | [pdf-shrinker-windows.zip](https://github.com/miettekitty-rgb/pdf-shrinker/releases/download/v1.1.0/pdf-shrinker-windows.zip)（约 98 MB） | `PDF压缩工具.exe`、`pdf-shrink.exe` |

更多版本和更新说明见 [Releases](https://github.com/miettekitty-rgb/pdf-shrinker/releases)。

> **macOS 提示**：App 使用本地签名。如果系统提示“无法验证开发者”，在 `PDF压缩工具.app` 上右键选择“打开”。
>
> **Windows 提示**：如果 SmartScreen 提示“Windows 已保护你的电脑”，点击“更多信息” → “仍要运行”。

## 图形界面使用

1. 打开 `PDF压缩工具`。
2. 选择 **压缩 PDF** 或 **PDF 转 Word**。
3. 把 PDF 拖进虚线框，或点击虚线框选择文件。
4. 完成后点击“在访达中显示”（macOS）或“打开所在文件夹”（Windows）。

输出文件默认保存在原文件旁边：

- 压缩：`原名-compressed.pdf`，重名时自动加 `-2`、`-3`
- 转 Word：`原名.docx`，重名时自动加 `-2`、`-3`

macOS 也可以把 PDF 直接拖到 App 图标上，默认执行压缩。

## 命令行使用

### 示例

macOS：

```bash
# 压缩：默认压到 20 MB 以内
./pdf-shrink 大文件.pdf

# 指定目标大小和输出文件
./pdf-shrink 大文件.pdf -t 20 -o 小文件.pdf

# 批量压缩到 out 目录
./pdf-shrink *.pdf -t 5 -d ./out

# PDF 转 Word（保持排版）
./pdf-shrink 报告.pdf --to-word

# 指定 Word 输出文件
./pdf-shrink 报告.pdf -w -o 报告.docx

# 批量转 Word
./pdf-shrink *.pdf --to-word -d ./word

# 调整转 Word 时背景图分辨率（默认 180，范围 72–300）
./pdf-shrink 报告.pdf --to-word --dpi 220
```

Windows（在解压目录打开终端）：

```bat
pdf-shrink.exe 大文件.pdf -t 20
pdf-shrink.exe 报告.pdf --to-word
pdf-shrink.exe *.pdf -t 5 -d .\out
```

### 参数说明

| 参数 | 说明 | 默认值 |
| --- | --- | --- |
| `-t, --target <MB>` | 压缩目标大小，支持 `20`、`20M`、`20MB` | `20` |
| `-w, --to-word` | 转为 Word（`.docx`），保持原排版 | 关闭 |
| `--dpi <N>` | 转 Word 时页面背景图分辨率，范围 72–300 | `180` |
| `-o, --output <path>` | 输出文件，仅单个输入时可用 | 自动命名 |
| `-d, --out-dir <dir>` | 输出目录 | 输入文件所在目录 |
| `-f, --force` | 允许覆盖自动命名时已存在的输出文件 | 关闭 |
| `-q, --quiet` | 只输出最终结果 | 关闭 |
| `-h, --help` | 显示帮助 | - |

## 实测效果

实际体积和耗时取决于 PDF 内容（图片多少、页面数、分辨率、字体类型等）：

| 测试文件 | 结果 |
| --- | --- |
| 126.07 MB、100 页 PDF → 目标 20 MB | 18.95 MB，76 DPI / JPEG 62%，约 52 秒（macOS） |
| 4.09 MB PDF → 目标 0.85 MB | macOS：848.6 KB，114 DPI / JPEG 70%；Windows 核心：763.5 KB，144 DPI / JPEG 74% |
| 4.09 MB、2 页简历 → Word | 124 行可编辑文字，输出约 0.4–0.5 MB，保留头像、色块和分隔线 |
| 18.59 MB、100 页图片型 PDF → 目标 5 MB | 3.79 MB，约 22 秒（Windows 核心，保留文字优化阶段） |

## 工作原理

### PDF 压缩

1. **保留文字优化**：重压缩内嵌图片、子集化字体、清理 PDF 对象。如果已经满足目标大小，直接结束，文字和矢量仍可选中。
2. **画面压缩**：如果还不够小，把每页渲染成 JPEG，再写入轻量 PDF（JPEG 以 `/DCTDecode` 原样嵌入，几乎零额外结构开销）。
3. **二分查找画质**：在 16 个档位（300 DPI / JPEG 90% → 28 DPI / JPEG 42%）中二分查找，找到满足目标大小的最高画质档位，通常 4 轮完成。
4. **页面适配**：自动处理页面旋转、裁剪框，以及“把像素值直接当页面尺寸”的异常大页面（按比例归一到 A4 长边 842 pt）。

### PDF 转 Word

目标是把每行文字放回原来的绝对位置，而不是重新排版成普通段落：

1. 提取每行文字的位置、字号、字体、粗体/斜体、颜色，并清理提取时产生的多余空格。
2. 每行生成一个**绝对定位的 Word 文本框**（DrawingML `wps:wsp` + `wp:anchor`），坐标相对页面左上角，零边距、不换行。
3. 用 Word 的字符横向缩放 `w:w` 微调每行宽度，让替代字体的行宽尽量贴合原 PDF 行宽，避免和相邻文字重叠。
4. 把原 PDF 页面渲染成背景图，按文字框位置采样背景色并擦除原文字像素；图片、色块、图标、分隔线保留在背景图中。
5. 用“背景图 + 文本框”写入 `.docx`，每页一个节，页面尺寸、方向和零页边距与原 PDF 一致。
6. `/Rotate` 旋转页和扫描页（无文字层）直接使用整页背景图，保证显示方向与版面完全一致。

### 平台实现

| 平台 | 核心 | 界面 |
| --- | --- | --- |
| macOS | Swift + PDFKit / CoreGraphics / ImageIO | AppKit |
| Windows | Python + PyMuPDF + Pillow + NumPy | Tkinter（`tkinterdnd2` 拖拽） |

## 注意事项

| 场景 | 行为 |
| --- | --- |
| 扫描件 / 图片型 PDF | 压缩效果最好；转 Word 时为整页图片，文字不可编辑 |
| 纯文字 PDF 压到很低 | 会进入画面压缩，文字变成图片、不可选中；目标宽松一些可保留文字 |
| `/Rotate 90/180/270` 页面 | 转 Word 时使用整页图片，保持方向，文字不可编辑 |
| Figma 等 Type3 字体 PDF | 无法恢复原字体名称，用系统字体替代并横向缩放；位置和行宽保持，字形细节可能略有差异 |
| 照片上叠加的文字 | 取色擦除可能有轻微痕迹 |
| 加密 PDF | 需要先解除密码 |
| 目标大小单位 | 按 `1 MB = 1024 × 1024 字节` 计算，压缩结果保证不超过目标值 |

PDF 转 Word 生成的是“绝对定位文本框 + 背景图”的固定版面文档，适合保持版面和逐行修改；如果需要普通段落流式重排，可以在 Word 中另存或继续调整。

## 从源码构建

### macOS

需要 macOS 13+ 和 Xcode Command Line Tools：

```bash
xcode-select --install   # 如果还没安装
cd pdf-shrinker
./build.sh
```

构建产物：

- `pdf-shrink`：命令行工具
- `PDF压缩工具.app`：双击运行的 App

### Windows

需要 Python 3.10+（64 位）。在 Windows 上运行：

```bat
windows\build_windows.bat
```

脚本会安装依赖和 PyInstaller，生成：

- `windows\dist\PDF压缩工具.exe`
- `windows\dist\pdf-shrink.exe`
- `windows\dist\pdf-shrinker-windows.zip`

也可以直接运行源码：

```bat
cd windows
python -m pip install -r requirements.txt
python gui.py
```

详细说明见 [windows/README_WINDOWS.md](windows/README_WINDOWS.md)。GitHub Actions 会在推送 `v*` 标签时自动构建 Windows EXE 并上传到 Release。

## 常见问题

**压缩后文字为什么不能选中了？**

目标大小太小时，工具会进入“画面压缩”，把每页渲染成 JPEG。想保留文字，把目标大小设置得宽松一些，让第一阶段就能满足。

**PDF 转 Word 后能像普通文档一样自动重排吗？**

不能自动流式重排。每行文字都是独立定位的文本框，目的是保持原 PDF 的绝对版面；可以在 Word 中逐行修改或调整文本框。

**扫描件可以转成可编辑文字吗？**

当前版本不会做 OCR。扫描件会保留为整页图片，需要可编辑文字时请先 OCR。

**PDF 有密码怎么办？**

需要先用其他工具解除密码，再使用本工具压缩或转换。

## 项目结构

```text
pdf-shrinker/
├── Sources/                    # macOS 原生实现
│   ├── PDFShrinkCore.swift     # 压缩核心：两阶段压缩、二分画质、PDF 写入
│   ├── PDFToWord.swift         # PDF 转 Word：文字定位、背景擦除、DOCX 生成
│   ├── main.swift              # 命令行入口
│   └── App.swift               # AppKit 图形界面
├── Resources/
│   └── Info.plist
├── windows/                    # Windows 实现
│   ├── pdf_tool.py             # 跨平台核心：压缩、PDF 转 Word、DOCX 生成
│   ├── gui.py                  # Tkinter 图形界面
│   ├── requirements.txt
│   ├── build_windows.bat
│   ├── icon.ico
│   └── README_WINDOWS.md
├── .github/workflows/
│   └── windows-build.yml       # 自动构建 Windows EXE
├── build.sh                    # macOS 构建脚本
├── LICENSE                     # MIT
└── README.md
```

## 参与贡献

欢迎提交 Issue 或 Pull Request：

- 报告问题时请附上 macOS / Windows 版本、PDF 类型（文字型 / 扫描型 / 特殊字体）和复现步骤
- 如果涉及 PDF 文件，请先移除敏感信息
- 功能建议可以直接在 Issues 中讨论

## License

[MIT](LICENSE) © 2026 Miette
