#!/usr/bin/env python3
"""PDF 压缩与转换工具 — Windows 图形界面（tkinter）。"""

from __future__ import annotations

import ctypes
import os
import subprocess
import sys
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

from pdf_tool import (
    APP_NAME,
    APP_VERSION,
    ToolError,
    compress_pdf,
    format_bytes,
    pdf_to_word,
    unique_destination,
)

try:
    from tkinterdnd2 import DND_FILES, TkinterDnD

    HAS_DND = True
except Exception:  # noqa: BLE001
    DND_FILES = None
    TkinterDnD = None
    HAS_DND = False


IS_WINDOWS = sys.platform.startswith("win")
if IS_WINDOWS:
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except Exception:
        pass

UI_FONT = "Microsoft YaHei UI" if IS_WINDOWS else "Helvetica Neue"
BG = "#f5f6f8"
CARD = "#ffffff"
TEXT = "#1f2328"
MUTED = "#6b7280"
BORDER = "#b9c2cf"
ACCENT = "#2563eb"
ERROR = "#dc2626"


class PDFToolApp:
    def __init__(self):
        if HAS_DND:
            self.root = TkinterDnD.Tk()
        else:
            self.root = tk.Tk()
        self.root.title(f"{APP_NAME} {APP_VERSION}")
        self.root.configure(bg=BG)
        self.root.geometry("660x540")
        self.root.minsize(640, 520)

        self.root.option_add("*Font", (UI_FONT, 10))
        self.style = ttk.Style(self.root)
        available = self.style.theme_names()
        if IS_WINDOWS and "vista" in available:
            self.style.theme_use("vista")
        elif "clam" in available and not IS_WINDOWS:
            pass

        self.is_working = False
        self.selected_url: str | None = None
        self.result_url: str | None = None
        self.drop_texts = {
            0: "把 PDF 拖到这里\n或点击选择文件",
            1: "把 PDF 拖到这里\n或点击转换为 Word",
        }
        self.drop_canvases: dict[int, tk.Canvas] = {}

        self._build_ui()
        self._center_window()
        self._on_tab_changed()

    # ------------------------------------------------------------------ UI

    def _build_ui(self) -> None:
        header = tk.Frame(self.root, bg=BG)
        header.pack(fill="x", padx=24, pady=(18, 4))

        tk.Label(
            header,
            text="PDF 压缩与转换工具",
            font=(UI_FONT, 22, "bold"),
            bg=BG,
            fg=TEXT,
        ).pack(anchor="w")
        tk.Label(
            header,
            text="压到指定大小，或转成保持排版的 Word 文档",
            font=(UI_FONT, 10),
            bg=BG,
            fg=MUTED,
        ).pack(anchor="w", pady=(2, 0))

        self.notebook = ttk.Notebook(self.root)
        self.notebook.pack(fill="both", expand=True, padx=24, pady=(10, 0))
        self.notebook.bind("<<NotebookTabChanged>>", lambda _e: self._on_tab_changed())

        self.tab_compress = tk.Frame(self.notebook, bg=BG)
        self.tab_word = tk.Frame(self.notebook, bg=BG)
        self.notebook.add(self.tab_compress, text="  压缩 PDF  ")
        self.notebook.add(self.tab_word, text="  PDF 转 Word  ")

        self._build_compress_tab()
        self._build_word_tab()

        bottom = tk.Frame(self.root, bg=BG)
        bottom.pack(fill="x", padx=24, pady=(10, 16))

        controls = tk.Frame(bottom, bg=BG)
        controls.pack(fill="x")

        self.action_button = ttk.Button(
            controls,
            text="选择 PDF 并压缩",
            command=self._on_action_button,
        )
        self.action_button.pack(side="left", ipadx=10, ipady=4)

        self.progress = ttk.Progressbar(
            controls,
            orient="horizontal",
            mode="determinate",
            maximum=100,
            length=300,
        )
        self.progress.pack(side="left", fill="x", expand=True, padx=(14, 0))

        self.reveal_button = ttk.Button(
            controls,
            text="打开所在文件夹",
            command=self._reveal_output,
        )

        self.status_label = tk.Label(
            bottom,
            text="等待选择 PDF 文件",
            font=(UI_FONT, 10),
            bg=BG,
            fg=MUTED,
            anchor="w",
            justify="left",
            wraplength=600,
        )
        self.status_label.pack(fill="x", pady=(12, 0))

    def _build_compress_tab(self) -> None:
        tab = self.tab_compress
        self.drop_canvases[0] = self._make_drop_area(tab)
        self.drop_canvases[0].pack(fill="both", expand=True, padx=14, pady=(14, 8))

        row = tk.Frame(tab, bg=BG)
        row.pack(fill="x", padx=18, pady=(0, 12))

        tk.Label(row, text="目标大小", font=(UI_FONT, 10, "bold"), bg=BG, fg=TEXT).pack(
            side="left"
        )
        self.target_var = tk.StringVar(value="20")
        self.target_entry = ttk.Entry(
            row, textvariable=self.target_var, width=8, justify="right"
        )
        self.target_entry.pack(side="left", padx=(10, 6))
        tk.Label(row, text="MB", bg=BG, fg=TEXT).pack(side="left")
        tk.Label(
            row,
            text="例如 100 MB 压到 20 MB 以内，就填 20",
            font=(UI_FONT, 9),
            bg=BG,
            fg=MUTED,
        ).pack(side="left", padx=(14, 0))

    def _build_word_tab(self) -> None:
        tab = self.tab_word
        self.drop_canvases[1] = self._make_drop_area(tab)
        self.drop_canvases[1].pack(fill="both", expand=True, padx=14, pady=(14, 8))

        row = tk.Frame(tab, bg=BG)
        row.pack(fill="x", padx=18, pady=(0, 12))
        tk.Label(
            row,
            text="保持原排版：每行文字生成可编辑文本框，图片/色块由背景保留",
            font=(UI_FONT, 9),
            bg=BG,
            fg=MUTED,
        ).pack(side="left")

    def _make_drop_area(self, parent: tk.Widget) -> tk.Canvas:
        canvas = tk.Canvas(
            parent,
            bg=CARD,
            height=210,
            highlightthickness=0,
            cursor="hand2",
        )
        tab_index = 0 if parent is self.tab_compress else 1
        canvas.bind("<Button-1>", lambda _e: self._choose_file())
        canvas.bind("<Configure>", lambda _e, idx=tab_index: self._redraw_drop(idx))

        if HAS_DND:
            try:
                canvas.drop_target_register(DND_FILES)
                canvas.dnd_bind("<<Drop>>", self._on_drop)
            except Exception:
                pass
        return canvas

    def _redraw_drop(self, index: int) -> None:
        canvas = self.drop_canvases.get(index)
        if canvas is None:
            return
        width = max(200, canvas.winfo_width())
        height = max(120, canvas.winfo_height())
        canvas.delete("all")
        canvas.create_rectangle(
            5,
            5,
            width - 5,
            height - 5,
            outline=BORDER,
            width=2,
            dash=(7, 5),
            fill=CARD,
        )
        canvas.create_text(
            width / 2,
            height / 2,
            text=self.drop_texts[index],
            fill=TEXT,
            font=(UI_FONT, 12),
            justify="center",
            width=width - 40,
        )

    def _center_window(self) -> None:
        self.root.update_idletasks()
        width = 660
        height = 540
        x = max(0, (self.root.winfo_screenwidth() - width) // 2)
        y = max(0, (self.root.winfo_screenheight() - height) // 2)
        self.root.geometry(f"{width}x{height}+{x}+{y}")

    # ------------------------------------------------------------- state/UI

    @property
    def mode(self) -> int:
        return int(self.notebook.index(self.notebook.select()))

    def _on_tab_changed(self) -> None:
        if not hasattr(self, "action_button") or self.is_working:
            return
        self.selected_url = None
        self.result_url = None
        self.progress["value"] = 0
        self.reveal_button.pack_forget()

        if self.mode == 0:
            self.drop_texts[0] = "把 PDF 拖到这里\n或点击选择文件"
            self.action_button.configure(text="选择 PDF 并压缩")
            self._set_status("等待选择 PDF 文件（压缩）", MUTED)
        else:
            self.drop_texts[1] = "把 PDF 拖到这里\n或点击转换为 Word"
            self.action_button.configure(text="选择 PDF 并转 Word")
            self._set_status("等待选择 PDF 文件（PDF 转 Word）", MUTED)
        self._redraw_drop(self.mode)

    def _set_status(self, text: str, color: str = TEXT) -> None:
        self.status_label.configure(text=text, fg=color)

    def _set_busy(self, busy: bool) -> None:
        self.is_working = busy
        state = "disabled" if busy else "normal"
        self.action_button.configure(state=state)
        # 禁用/恢复目标输入框
        self.target_entry.configure(state=state)

    def _choose_file(self) -> None:
        if self.is_working:
            return
        title = "选择要压缩的 PDF" if self.mode == 0 else "选择要转成 Word 的 PDF"
        path = filedialog.askopenfilename(
            title=title,
            filetypes=[("PDF 文件", "*.pdf"), ("所有文件", "*.*")],
        )
        if path:
            self._select_file(path)

    def _on_drop(self, event):
        try:
            paths = self.root.tk.splitlist(event.data)
        except Exception:
            paths = [event.data]
        for raw in paths:
            path = raw.strip().strip("{}")
            if path.lower().endswith(".pdf") and os.path.isfile(path):
                self._select_file(path)
                break
        return getattr(event, "action", "copy")

    def _select_file(self, path: str) -> None:
        if self.is_working:
            return
        path = os.path.abspath(path)
        if not os.path.isfile(path):
            self._set_status(f"找不到文件：{path}", ERROR)
            return

        self.selected_url = path
        self.result_url = None
        self.progress["value"] = 0
        self.reveal_button.pack_forget()
        size = os.path.getsize(path)

        if self.mode == 0:
            try:
                target = self._parse_target_mb(self.target_var.get())
            except ValueError:
                target = None
            if target and size <= target:
                note = "文件已小于目标，将直接复制"
            else:
                note = "正在准备压缩…"
        else:
            note = "正在准备转换…"

        self.drop_texts[self.mode] = f"{os.path.basename(path)}\n{format_bytes(size)} · {note}"
        self._redraw_drop(self.mode)
        self._set_status(f"已选择：{os.path.basename(path)}", MUTED)
        self._start_action()

    def _on_action_button(self) -> None:
        if self.selected_url is None or self.result_url is not None:
            self._choose_file()
        else:
            self._start_action()

    @staticmethod
    def _parse_target_mb(raw: str) -> float:
        value = raw.strip().upper()
        for suffix in ("MB", "M", "兆"):
            if value.endswith(suffix):
                value = value[: -len(suffix)].strip()
                break
        number = float(value)
        if number <= 0 or number != number or number == float("inf"):
            raise ValueError
        return number

    # ------------------------------------------------------------- worker

    def _start_action(self) -> None:
        if self.is_working or not self.selected_url:
            return
        input_path = self.selected_url
        directory = os.path.dirname(input_path)

        if self.mode == 0:
            try:
                target_mb = self._parse_target_mb(self.target_var.get())
            except ValueError:
                self._set_status("请输入大于 0 的目标大小，例如 20", ERROR)
                self.root.bell()
                return
            target_bytes = int(round(target_mb * 1048576))
            output_path = unique_destination(
                input_path, directory, "compressed", "pdf", False
            )
            action_title = "正在压缩…"
            retry_title = "重试压缩"
        else:
            output_path = unique_destination(input_path, directory, "", "docx", False)
            target_bytes = 0
            action_title = "正在转换为 Word…"
            retry_title = "重试转换"

        self._set_busy(True)
        self.action_button.configure(text=action_title)
        self.progress["value"] = 0
        self._set_status("准备中…", MUTED)

        def report(fraction: float, message: str) -> None:
            self.root.after(0, self._on_progress, fraction, message)

        def worker() -> None:
            try:
                if self.mode == 0:
                    result = compress_pdf(
                        input_path, output_path, target_bytes, progress=report
                    )
                else:
                    result = pdf_to_word(
                        input_path, output_path, dpi=180, progress=report
                    )
                self.root.after(0, self._on_success, result)
            except ToolError as exc:
                self.root.after(0, self._on_error, str(exc), retry_title)
            except Exception as exc:  # noqa: BLE001
                self.root.after(0, self._on_error, f"发生错误：{exc}", retry_title)

        threading.Thread(target=worker, daemon=True).start()

    def _on_progress(self, fraction: float, message: str) -> None:
        if not self.is_working:
            return
        self.progress["value"] = max(0.0, min(100.0, fraction * 100.0))
        self._set_status(message, TEXT)

    def _on_success(self, result: dict) -> None:
        self._set_busy(False)
        self.result_url = result["output"]
        self.progress["value"] = 100
        self.action_button.configure(text="选择其他 PDF")
        self.reveal_button.pack(side="right", padx=(14, 0))

        if "text_line_count" in result:
            status = (
                f"完成：PDF → Word · {result['page_count']} 页 · "
                f"{result['text_line_count']} 行可编辑文字 · "
                f"{format_bytes(result['output_bytes'])}"
            )
            drop_note = f"已转换为 Word · {format_bytes(result['output_bytes'])}"
        else:
            original = result["original_bytes"]
            output = result["output_bytes"]
            percent = output / original * 100 if original else 100
            extra = ""
            if result.get("dpi"):
                extra += f" · {result['dpi']} DPI"
            if result.get("jpeg_quality"):
                extra += f" · JPEG {result['jpeg_quality']}%"
            status = (
                f"完成：{format_bytes(original)} → {format_bytes(output)}"
                f"（{percent:.1f}%）· {result['method']}{extra}"
            )
            drop_note = f"压缩完成 · {format_bytes(output)}"
        self._set_status(status, TEXT)
        if self.selected_url:
            self.drop_texts[self.mode] = (
                f"{os.path.basename(self.selected_url)}\n{drop_note}"
            )
            self._redraw_drop(self.mode)

    def _on_error(self, message: str, retry_title: str) -> None:
        self._set_busy(False)
        self.action_button.configure(text=retry_title)
        self._set_status(f"失败：{message}", ERROR)
        self.root.bell()
        messagebox.showerror("处理失败", message, parent=self.root)

    def _reveal_output(self) -> None:
        if not self.result_url:
            return
        path = self.result_url
        folder = os.path.dirname(path)
        try:
            if IS_WINDOWS:
                os.startfile(folder)  # type: ignore[attr-defined]
            elif sys.platform == "darwin":
                subprocess.Popen(["open", "-R", path])
            else:
                subprocess.Popen(["xdg-open", folder])
        except Exception:
            pass

    def run(self) -> None:
        self.root.mainloop()


def main() -> int:
    app = PDFToolApp()
    app.run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
