#!/usr/bin/env python3
"""PDF 压缩与 PDF 转 Word 核心（Windows / 跨平台）。

依赖：pymupdf、pillow、numpy
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as _dt
import io
import os
import re
import shutil
import sys
import tempfile
import time
import uuid
import zipfile
from typing import Callable, Optional

import numpy as np
import pymupdf
from PIL import Image

APP_NAME = "PDF 压缩工具"
APP_VERSION = "1.0.0"

ProgressCallback = Optional[Callable[[float, str], None]]

RASTER_CANDIDATES = [
    (300, 0.90),
    (250, 0.86),
    (210, 0.82),
    (180, 0.79),
    (160, 0.76),
    (144, 0.74),
    (128, 0.72),
    (114, 0.70),
    (100, 0.68),
    (88, 0.65),
    (76, 0.62),
    (64, 0.58),
    (54, 0.54),
    (44, 0.50),
    (36, 0.46),
    (28, 0.42),
]


class ToolError(Exception):
    """用户可见的错误。"""


def format_bytes(num: int) -> str:
    if num >= 1024 * 1024:
        return f"{num / 1024 / 1024:.2f} MB"
    if num >= 1024:
        return f"{num / 1024:.1f} KB"
    return f"{num} B"


def file_size(path: str) -> int:
    try:
        return os.path.getsize(path)
    except OSError:
        return 0


@contextlib.contextmanager
def suppress_stderr():
    """临时屏蔽 MuPDF 的日志（某些版本会写到 stdout，部分字体还会写到 stderr）。"""
    saved_fds = []
    devnull_fd = None
    old_stdout = sys.stdout
    old_stderr = sys.stderr
    py_devnull = None
    try:
        devnull_fd = os.open(os.devnull, os.O_WRONLY)
        for fd in (1, 2):
            saved = os.dup(fd)
            saved_fds.append((fd, saved))
            os.dup2(devnull_fd, fd)
    except OSError:
        for fd, saved in saved_fds:
            try:
                os.dup2(saved, fd)
                os.close(saved)
            except OSError:
                pass
        saved_fds = []
    try:
        py_devnull = open(os.devnull, "w", encoding="utf-8")
        sys.stdout = py_devnull
        sys.stderr = py_devnull
    except OSError:
        py_devnull = None
    try:
        yield
    finally:
        sys.stdout = old_stdout
        sys.stderr = old_stderr
        if py_devnull is not None:
            try:
                py_devnull.close()
            except OSError:
                pass
        for fd, saved in saved_fds:
            try:
                os.dup2(saved, fd)
            finally:
                os.close(saved)
        if devnull_fd is not None:
            try:
                os.close(devnull_fd)
            except OSError:
                pass


def open_pdf(path: str) -> pymupdf.Document:
    if not os.path.isfile(path):
        raise ToolError(f"找不到文件：{path}")
    try:
        doc = pymupdf.open(path)
    except Exception as exc:  # noqa: BLE001
        raise ToolError(f"无法读取 PDF：{os.path.basename(path)}") from exc
    if not doc.is_pdf or doc.page_count <= 0:
        doc.close()
        raise ToolError(f"无法读取 PDF：{os.path.basename(path)}")
    if doc.needs_pass:
        doc.close()
        raise ToolError(f"PDF 已加密，需要先解除密码：{os.path.basename(path)}")
    return doc


def ensure_parent(path: str) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)


def move_replace(src: str, dst: str) -> None:
    ensure_parent(dst)
    try:
        if os.path.exists(dst):
            os.remove(dst)
        shutil.move(src, dst)
    except OSError as exc:
        raise ToolError(f"写入失败：{exc}") from exc


def copy_replace(src: str, dst: str) -> None:
    ensure_parent(dst)
    try:
        if os.path.abspath(src) == os.path.abspath(dst):
            return
        if os.path.exists(dst):
            os.remove(dst)
        shutil.copy2(src, dst)
    except OSError as exc:
        raise ToolError(f"写入失败：{exc}") from exc


def _temp_pdf_near(output_path: str) -> str:
    directory = os.path.dirname(os.path.abspath(output_path)) or "."
    os.makedirs(directory, exist_ok=True)
    return os.path.join(directory, f".pdfshrink-{uuid.uuid4().hex}.pdf")


def _normalized_factor(width: float, height: float) -> float:
    longest = max(width, height)
    return 842.0 / longest if longest > 1200 else 1.0


# ---------------------------------------------------------------------------
# PDF 压缩
# ---------------------------------------------------------------------------


def compress_pdf(
    input_path: str,
    output_path: str,
    target_bytes: int,
    progress: ProgressCallback = None,
) -> dict:
    if target_bytes <= 0:
        raise ToolError("目标大小必须大于 0")
    original_bytes = file_size(input_path)
    if original_bytes <= 0:
        raise ToolError(f"无法读取 PDF：{os.path.basename(input_path)}")

    ensure_parent(output_path)
    doc = open_pdf(input_path)
    page_count = doc.page_count
    doc.close()

    if original_bytes <= target_bytes:
        copy_replace(input_path, output_path)
        if progress:
            progress(1.0, "文件已经小于目标大小，无需压缩")
        return {
            "output": output_path,
            "original_bytes": original_bytes,
            "output_bytes": original_bytes,
            "page_count": page_count,
            "method": "无需压缩",
            "dpi": None,
            "jpeg_quality": None,
        }

    # 第一阶段：保留文字与矢量，只重压缩图片 / 字体 / 对象。
    presets = [
        (220, 144, 78, "正在优化图片与字体（保留文字）…"),
        (140, 100, 65, "正在进一步压缩图片（保留文字）…"),
    ]
    for threshold, target_dpi, quality, message in presets:
        if progress:
            progress(0.03, message)
        temp = _temp_pdf_near(output_path)
        doc = open_pdf(input_path)
        try:
            with suppress_stderr():
                try:
                    doc.rewrite_images(
                        dpi_threshold=threshold,
                        dpi_target=target_dpi,
                        quality=quality,
                    )
                except Exception:
                    pass
                try:
                    doc.subset_fonts()
                except Exception:
                    pass
                doc.save(
                    temp,
                    garbage=4,
                    clean=True,
                    deflate=True,
                    deflate_images=True,
                    deflate_fonts=True,
                )
        except Exception:
            try:
                os.remove(temp)
            except OSError:
                pass
        finally:
            doc.close()

        size = file_size(temp)
        if 0 < size <= target_bytes:
            move_replace(temp, output_path)
            if progress:
                progress(1.0, "完成")
            return {
                "output": output_path,
                "original_bytes": original_bytes,
                "output_bytes": size,
                "page_count": page_count,
                "method": "保留文字优化",
                "dpi": None,
                "jpeg_quality": None,
            }
        try:
            os.remove(temp)
        except OSError:
            pass

    # 第二阶段：栅格化为 JPEG + 轻量 PDF，二分找到满足目标的最高画质。
    doc = open_pdf(input_path)
    low = 0
    high = len(RASTER_CANDIDATES) - 1
    best = None  # (candidate, temp_path, size)
    pass_no = 0
    smallest = None

    try:
        while low <= high:
            middle = (low + high) // 2
            dpi, quality = RASTER_CANDIDATES[middle]
            quality_percent = int(round(quality * 100))
            pass_no += 1
            start = 0.06 + min((pass_no - 1) / 5.0, 0.88) * 0.88
            end = 0.06 + min(pass_no / 5.0, 0.94) * 0.88
            if progress:
                progress(start, f"正在压缩：{dpi} DPI / JPEG {quality_percent}%")

            temp = _temp_pdf_near(output_path)

            def page_progress(fraction: float, _dpi=dpi, _start=start, _end=end):
                if not progress:
                    return
                value = _start + (_end - _start) * fraction
                current = max(1, int(round(fraction * page_count)))
                progress(
                    value,
                    f"正在压缩：第 {current} / {page_count} 页 · {_dpi} DPI",
                )

            try:
                rasterize_pdf_lowlevel(doc, temp, dpi, quality, page_progress)
            except Exception as exc:  # noqa: BLE001
                try:
                    os.remove(temp)
                except OSError:
                    pass
                if best:
                    try:
                        os.remove(best[1])
                    except OSError:
                        pass
                if isinstance(exc, ToolError):
                    raise
                raise ToolError(f"渲染失败：{exc}") from exc

            size = file_size(temp)
            if 0 < size <= target_bytes:
                if best:
                    try:
                        os.remove(best[1])
                    except OSError:
                        pass
                best = ((dpi, quality), temp, size)
                high = middle - 1
            else:
                if size > 0:
                    smallest = size if smallest is None else min(smallest, size)
                try:
                    os.remove(temp)
                except OSError:
                    pass
                low = middle + 1

        if best is None:
            raise ToolError(
                "已使用最低质量档位，仍无法压到目标大小"
                f"（原文件 {format_bytes(original_bytes)}，"
                f"最小 {format_bytes(smallest or original_bytes)}，"
                f"目标 {format_bytes(target_bytes)}）"
            )

        (dpi, quality), temp, size = best
        move_replace(temp, output_path)
        if progress:
            progress(1.0, "完成")
        return {
            "output": output_path,
            "original_bytes": original_bytes,
            "output_bytes": size,
            "page_count": page_count,
            "method": "画面压缩",
            "dpi": dpi,
            "jpeg_quality": int(round(quality * 100)),
        }
    finally:
        doc.close()


def rasterize_pdf_lowlevel(
    doc: pymupdf.Document,
    output_path: str,
    dpi: int,
    quality: float,
    progress: Optional[Callable[[float], None]] = None,
) -> None:
    pages = []
    page_count = doc.page_count
    for index in range(page_count):
        page = doc[index]
        rect = page.rect
        factor = _normalized_factor(rect.width, rect.height)
        word_w = rect.width * factor
        word_h = rect.height * factor
        zoom = (dpi / 72.0) * factor

        with suppress_stderr():
            pix = page.get_pixmap(
                matrix=pymupdf.Matrix(zoom, zoom),
                colorspace=pymupdf.csRGB,
                alpha=False,
            )
            jpeg = pix.tobytes("jpg", jpg_quality=int(round(quality * 100)))

        pages.append((jpeg, pix.width, pix.height, word_w, word_h))
        if progress:
            progress((index + 1) / page_count)

    data = build_lightweight_pdf(pages)
    try:
        with open(output_path, "wb") as handle:
            handle.write(data)
    except OSError as exc:
        raise ToolError(f"写入失败：{exc}") from exc

    # 校验生成的文件可被 MuPDF 打开。
    with suppress_stderr():
        check = pymupdf.open(output_path)
        ok = check.page_count == page_count
        check.close()
    if not ok:
        raise ToolError("生成的 PDF 校验失败")


def build_lightweight_pdf(pages) -> bytes:
    """每页一张 JPEG，直接写入 /DCTDecode 图像流，几乎零额外开销。"""
    page_count = len(pages)
    total_objects = 2 + page_count * 3
    offsets = [0] * (total_objects + 1)
    out = bytearray()
    out.extend(b"%PDF-1.4\n")
    out.extend(b"%\xe2\xe3\xcf\xd3\n")

    def add_object(obj_id: int, body: bytes) -> None:
        offsets[obj_id] = len(out)
        out.extend(f"{obj_id} 0 obj\n".encode("ascii"))
        out.extend(body)
        out.extend(b"\nendobj\n")

    add_object(1, b"<< /Type /Catalog /Pages 2 0 R >>")
    kids = " ".join(f"{5 + i * 3} 0 R" for i in range(page_count))
    add_object(
        2,
        f"<< /Type /Pages /Kids [{kids}] /Count {page_count} >>".encode("ascii"),
    )

    for index, (jpeg, pixel_w, pixel_h, word_w, word_h) in enumerate(pages):
        image_id = 3 + index * 3
        content_id = image_id + 1
        page_id = image_id + 2

        image_head = (
            "<< /Type /XObject /Subtype /Image "
            f"/Width {pixel_w} /Height {pixel_h} "
            "/ColorSpace /DeviceRGB /BitsPerComponent 8 "
            f"/Filter /DCTDecode /Length {len(jpeg)} >>\nstream\n"
        ).encode("ascii")
        image_body = image_head + jpeg + b"\nendstream"
        add_object(image_id, image_body)

        w = f"{word_w:.3f}"
        h = f"{word_h:.3f}"
        content = f"q {w} 0 0 {h} 0 0 cm /Im0 Do Q".encode("ascii")
        content_body = (
            f"<< /Length {len(content)} >>\nstream\n".encode("ascii")
            + content
            + b"\nendstream"
        )
        add_object(content_id, content_body)

        page_dict = (
            "<< /Type /Page /Parent 2 0 R "
            f"/MediaBox [0 0 {w} {h}] "
            "/Resources << /XObject << /Im0 "
            f"{image_id} 0 R >> >> /Contents {content_id} 0 R >>"
        ).encode("ascii")
        add_object(page_id, page_dict)

    xref_offset = len(out)
    out.extend(f"xref\n0 {total_objects + 1}\n".encode("ascii"))
    out.extend(b"0000000000 65535 f \n")
    for obj_id in range(1, total_objects + 1):
        out.extend(f"{offsets[obj_id]:010d} 00000 n \n".encode("ascii"))
    out.extend(
        (
            f"trailer\n<< /Size {total_objects + 1} /Root 1 0 R >>\n"
            f"startxref\n{xref_offset}\n%%EOF\n"
        ).encode("ascii")
    )
    return bytes(out)


# ---------------------------------------------------------------------------
# PDF 转 Word
# ---------------------------------------------------------------------------


def pdf_to_word(
    input_path: str,
    output_path: str,
    dpi: int = 180,
    progress: ProgressCallback = None,
) -> dict:
    doc = open_pdf(input_path)
    try:
        page_count = doc.page_count
        if page_count <= 0:
            raise ToolError("PDF 没有任何页面")
        use_dpi = max(72, min(int(dpi), 300))

        body_parts = []
        media = []  # (filename, data, rid)
        media_rels = []  # (rid, filename)
        next_rid = 2  # rId1 留给 styles.xml
        next_docpr = 1
        text_line_count = 0
        image_page_count = 0
        section_props = []

        for page_index in range(page_count):
            progress_base = 0.02 + 0.94 * (page_index / page_count)
            if progress:
                progress(progress_base, f"正在转换：第 {page_index + 1} / {page_count} 页")

            page = doc[page_index]
            rect = page.rect
            factor = _normalized_factor(rect.width, rect.height)
            word_w = rect.width * factor
            word_h = rect.height * factor

            rotated = (page.rotation % 360) != 0
            if rotated:
                lines = []
            else:
                lines = extract_word_lines(page, factor)

            render = render_background(
                page=page,
                factor=factor,
                word_w=word_w,
                word_h=word_h,
                dpi=use_dpi,
                masks=[line["rect"] for line in lines],
            )
            colors = render["colors"]
            for i, line in enumerate(lines):
                if i < len(colors):
                    line["ink"] = colors[i]

            if render["data"] is not None:
                ext = render["ext"]
                media_name = f"page{page_index + 1}.{ext}"
                rid = f"rId{next_rid}"
                next_rid += 1
                media.append((media_name, render["data"], rid))
                media_rels.append((rid, media_name))
                body_parts.append(
                    background_paragraph(
                        rid=rid,
                        media_name=media_name,
                        page_w=word_w,
                        page_h=word_h,
                        docpr_id=next_docpr,
                    )
                )
                next_docpr += 1
                image_page_count += 1

            if lines:
                for line in lines:
                    body_parts.append(text_box_paragraph(line, next_docpr))
                    next_docpr += 1
                text_line_count += len(lines)
            else:
                body_parts.append(tiny_paragraph())

            include_type = page_index < page_count - 1
            section = section_properties_xml(word_w, word_h, include_type)
            section_props.append(section)
            if include_type:
                body_parts.append(f"<w:p><w:pPr>{section}</w:pPr></w:p>")

            if progress:
                progress(
                    0.02 + 0.94 * ((page_index + 1) / page_count),
                    f"正在转换：第 {page_index + 1} / {page_count} 页完成",
                )

        if progress:
            progress(0.97, "正在写入 Word 文档…")

        document_xml = build_document_xml("".join(body_parts), section_props[-1])
        rels_xml = build_document_rels(media_rels)

        entries = [
            ("[Content_Types].xml", build_content_types()),
            ("_rels/.rels", build_root_rels()),
            ("docProps/core.xml", build_core_properties()),
            ("docProps/app.xml", build_app_properties()),
            ("word/document.xml", document_xml),
            ("word/_rels/document.xml.rels", rels_xml),
            ("word/styles.xml", build_styles()),
        ]
        for media_name, data, _rid in media:
            entries.append((f"word/media/{media_name}", data))

        write_docx(entries, output_path)
        if progress:
            progress(1.0, "完成")
        return {
            "output": output_path,
            "page_count": page_count,
            "text_line_count": text_line_count,
            "image_page_count": image_page_count,
            "output_bytes": file_size(output_path),
        }
    finally:
        doc.close()


def _contains_cjk(text: str) -> bool:
    for ch in text:
        code = ord(ch)
        if (
            0x4E00 <= code <= 0x9FFF
            or 0x3400 <= code <= 0x4DBF
            or 0x3040 <= code <= 0x30FF
            or 0xAC00 <= code <= 0xD7AF
        ):
            return True
    return False


def _clean_text(text: str) -> str:
    text = re.sub(r"[ \t\r\n]+", " ", text)
    return text


def _map_font_name(raw: str) -> tuple[str, bool, bool]:
    raw = raw or "Arial"
    if raw.startswith("Type3"):
        return "Arial", False, False

    # 去掉 PDF 子集前缀 ABCDEF+
    if "+" in raw:
        raw = raw.split("+", 1)[1]

    lower = raw.lower()
    bold = any(key in lower for key in ("bold", "semibold", "demibold", "heavy", "black"))
    italic = any(key in lower for key in ("italic", "oblique"))

    if "helvetica" in lower or "arial" in lower:
        family = "Arial"
    elif "times" in lower:
        family = "Times New Roman"
    elif "courier" in lower:
        family = "Courier New"
    elif "pingfang" in lower:
        family = "PingFang SC"
    elif "yahei" in lower:
        family = "Microsoft YaHei"
    elif "simsun" in lower or "song" in lower:
        family = "SimSun"
    elif "simhei" in lower or "heiti" in lower:
        family = "SimHei"
    elif "noto" in lower and ("cjk" in lower or "sans" in lower or "serif" in lower):
        family = "Noto Sans CJK SC"
    else:
        # 去掉常见的样式后缀
        family = re.sub(
            r"(?i)([- ,]?(bold|semibold|demibold|medium|black|heavy|italic|oblique|regular|roman|mt|psmt|ps))+$",
            "",
            raw,
        ).strip(" -,")
        if not family:
            family = "Arial"
    return family, bold, italic


def _east_asia_font(family: str, text: str) -> str:
    if not _contains_cjk(text):
        return family
    lower = family.lower()
    if any(
        key in lower
        for key in (
            "pingfang",
            "song",
            "hei",
            "kai",
            "noto",
            "source han",
            "yahei",
            "simsun",
            "ming",
        )
    ):
        return family
    return "Microsoft YaHei"


def extract_word_lines(page: pymupdf.Page, factor: float) -> list[dict]:
    try:
        with suppress_stderr():
            data = page.get_text("dict")
    except Exception:
        return []

    lines = []
    for block in data.get("blocks", []):
        if block.get("type") != 0:
            continue
        for raw_line in block.get("lines", []):
            direction = raw_line.get("dir", (1.0, 0.0))
            # 页面内旋转/竖排文字保留在背景图里，不生成横向文本框。
            if abs(direction[0] - 1.0) > 0.02 or abs(direction[1]) > 0.02:
                continue
            spans = raw_line.get("spans", [])
            if not spans:
                continue

            runs = []
            for span in spans:
                text = _clean_text(span.get("text", ""))
                if not text:
                    continue
                size = max(1.0, float(span.get("size", 10.0)) * factor)
                flags = int(span.get("flags", 0))
                family, bold, italic = _map_font_name(span.get("font", "Arial"))
                if flags & 16:
                    bold = True
                if flags & 2:
                    italic = True
                runs.append(
                    {
                        "text": text,
                        "family": family,
                        "size": size,
                        "bold": bold,
                        "italic": italic,
                        "underline": False,
                    }
                )

            if not runs:
                continue

            # 清理整行首尾空格，避免文本框内出现额外缩进。
            runs[0]["text"] = runs[0]["text"].lstrip()
            runs[-1]["text"] = runs[-1]["text"].rstrip()
            runs = [r for r in runs if r["text"]]
            if not runs:
                continue
            line_text = "".join(r["text"] for r in runs)
            if not line_text.strip():
                continue

            x0, y0, x1, y1 = raw_line.get("bbox", (0, 0, 0, 0))
            rect = (x0 * factor, y0 * factor, x1 * factor, y1 * factor)
            if rect[2] - rect[0] <= 0.2 or rect[3] - rect[1] <= 0.2:
                continue

            runs = _combine_runs(runs)
            font_size = max(r["size"] for r in runs)
            lines.append(
                {
                    "runs": runs,
                    "rect": rect,
                    "font_size": font_size,
                    "ink": (0, 0, 0),
                }
            )

    lines.sort(key=lambda ln: (round(ln["rect"][1], 1), ln["rect"][0]))
    return _merge_line_fragments(lines)


def _combine_runs(runs: list[dict]) -> list[dict]:
    merged = []
    for run in runs:
        if not run["text"]:
            continue
        if merged:
            last = merged[-1]
            if (
                last["family"] == run["family"]
                and abs(last["size"] - run["size"]) < 0.01
                and last["bold"] == run["bold"]
                and last["italic"] == run["italic"]
                and last["underline"] == run["underline"]
            ):
                last["text"] += run["text"]
                continue
        merged.append(dict(run))
    return merged


def _merge_line_fragments(lines: list[dict]) -> list[dict]:
    merged = []
    for line in lines:
        if merged:
            last = merged[-1]
            max_size = max(last["font_size"], line["font_size"])
            same_row = abs(last["rect"][1] - line["rect"][1]) <= max(1.5, max_size * 0.35)
            gap = line["rect"][0] - last["rect"][2]
            allowed = max(8.0, max_size * 2.2)
            if same_row and -allowed <= gap <= allowed:
                last["rect"] = (
                    min(last["rect"][0], line["rect"][0]),
                    min(last["rect"][1], line["rect"][1]),
                    max(last["rect"][2], line["rect"][2]),
                    max(last["rect"][3], line["rect"][3]),
                )
                last["runs"] = _combine_runs(last["runs"] + line["runs"])
                last["font_size"] = max(last["font_size"], line["font_size"])
                continue
        merged.append(line)
    merged.sort(key=lambda ln: (round(ln["rect"][1], 1), ln["rect"][0]))
    return merged


def _encode_png(image: Image.Image) -> bytes:
    buf = io.BytesIO()
    image.save(buf, format="PNG", optimize=True)
    return buf.getvalue()


def _encode_jpeg(image: Image.Image, quality: int = 86) -> bytes:
    buf = io.BytesIO()
    image.save(buf, format="JPEG", quality=quality, optimize=False)
    return buf.getvalue()


def render_background(
    page: pymupdf.Page,
    factor: float,
    word_w: float,
    word_h: float,
    dpi: int,
    masks: list[tuple[float, float, float, float]],
) -> dict:
    zoom = (dpi / 72.0) * factor
    with suppress_stderr():
        pix = page.get_pixmap(
            matrix=pymupdf.Matrix(zoom, zoom),
            colorspace=pymupdf.csRGB,
            alpha=False,
        )
    arr = np.frombuffer(pix.samples, dtype=np.uint8).reshape(pix.height, pix.width, 3).copy()
    height, width = arr.shape[:2]
    point_scale = dpi / 72.0
    colors = []

    for x0, y0, x1, y1 in masks:
        px0 = max(0, min(width - 1, int(np.floor(x0 * point_scale)) - 1))
        py0 = max(0, min(height - 1, int(np.floor(y0 * point_scale)) - 1))
        px1 = max(px0 + 1, min(width, int(np.ceil(x1 * point_scale)) + 1))
        py1 = max(py0 + 1, min(height, int(np.ceil(y1 * point_scale)) + 1))

        ox0 = max(0, px0 - 3)
        oy0 = max(0, py0 - 3)
        ox1 = min(width, px1 + 3)
        oy1 = min(height, py1 + 3)
        if ox1 <= ox0 or oy1 <= oy0:
            colors.append((0, 0, 0))
            continue

        samples = np.concatenate(
            [
                arr[oy0, ox0:ox1],
                arr[max(oy0, oy1 - 1), ox0:ox1],
                arr[oy0:oy1, ox0],
                arr[oy0:oy1, max(ox0, ox1 - 1)],
            ],
            axis=0,
        ).astype(np.int32)
        bg = np.median(samples, axis=0).astype(np.int32)
        near_bg = np.sum((samples - bg) ** 2, axis=1) <= 32 * 32
        flat = float(np.mean(near_bg)) >= 0.6

        region = arr[py0:py1, px0:px1].astype(np.int32)
        dist_bg = np.sum((region - bg) ** 2, axis=2)
        max_dist = int(dist_bg.max()) if dist_bg.size else 0

        if max_dist < 24 * 24:
            ink = np.array([0, 0, 0], dtype=np.int32)
        else:
            threshold = max_dist * 0.45
            selected = region[dist_bg >= threshold]
            if selected.size == 0:
                ink = np.array([0, 0, 0], dtype=np.int32)
            else:
                ink = np.mean(selected, axis=0).astype(np.int32)
                ink = np.clip(ink, 0, 255)
        colors.append((int(ink[0]), int(ink[1]), int(ink[2])))

        if flat:
            mask = dist_bg > 100
        else:
            dist_ink = np.sum((region - ink) ** 2, axis=2)
            mask = (dist_ink < dist_bg) & (dist_bg > 100)
        if np.any(mask):
            region_view = arr[py0:py1, px0:px1]
            region_view[mask] = bg.astype(np.uint8)

    non_white_ratio = float(np.mean(np.any(arr < 245, axis=2)))
    if non_white_ratio < 0.003:
        return {"data": None, "ext": "png", "colors": colors}

    image = Image.fromarray(arr, "RGB")
    if masks and non_white_ratio < 0.35:
        return {"data": _encode_png(image), "ext": "png", "colors": colors}
    return {"data": _encode_jpeg(image, 86), "ext": "jpeg", "colors": colors}


# ---- 字体测量（用于 Word 横向缩放） ----

_FONT_CACHE: dict[str, pymupdf.Font] = {}


def _measure_font(family: str, text: str) -> pymupdf.Font:
    if _contains_cjk(text):
        key = "china-s"
    else:
        lower = family.lower()
        if "times" in lower:
            key = "tiro"
        elif "courier" in lower:
            key = "cour"
        else:
            key = "helv"
    font = _FONT_CACHE.get(key)
    if font is None:
        try:
            font = pymupdf.Font(fontname=key)
        except Exception:
            font = pymupdf.Font(fontname="helv")
        _FONT_CACHE[key] = font
    return font


def horizontal_scale_percent(line: dict) -> int:
    x0, _y0, x1, _y1 = line["rect"]
    target = x1 - x0
    if target <= 0.5:
        return 100
    natural = 0.0
    for run in line["runs"]:
        font = _measure_font(run["family"], run["text"])
        width = font.text_length(run["text"], fontsize=run["size"])
        if run["bold"]:
            width *= 1.03
        natural += width
    if natural <= 0.5:
        return 100
    ratio = min(1.08, max(0.55, target / natural))
    return max(55, min(108, int(round(ratio * 100))))


# ---- DOCX XML ----

DOC_NAMESPACES = (
    'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" '
    'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" '
    'xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" '
    'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
    'xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture" '
    'xmlns:wps="http://schemas.microsoft.com/office/word/2010/wordprocessingShape" '
    'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" '
    'mc:Ignorable="wps"'
)


def xml_escape(text: str) -> str:
    return (
        text.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
        .replace("'", "&apos;")
    )


def emu(points: float) -> int:
    return int(round(points * 12700.0))


def build_document_xml(body: str, final_section: str) -> str:
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        f"<w:document {DOC_NAMESPACES}><w:body>{body}{final_section}</w:body></w:document>"
    )


def tiny_paragraph() -> str:
    return (
        '<w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="20" '
        'w:lineRule="exact"/><w:rPr><w:sz w:val="2"/></w:rPr></w:pPr></w:p>'
    )


def background_paragraph(
    rid: str,
    media_name: str,
    page_w: float,
    page_h: float,
    docpr_id: int,
) -> str:
    cx = emu(page_w)
    cy = emu(page_h)
    return (
        '<w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="20" '
        'w:lineRule="exact"/><w:rPr><w:sz w:val="2"/></w:rPr></w:pPr>'
        '<w:r><w:drawing>'
        '<wp:anchor distT="0" distB="0" distL="0" distR="0" simplePos="0" '
        f'relativeHeight="1" behindDoc="1" locked="0" layoutInCell="1" allowOverlap="1">'
        '<wp:simplePos x="0" y="0"/>'
        '<wp:positionH relativeFrom="page"><wp:posOffset>0</wp:posOffset></wp:positionH>'
        '<wp:positionV relativeFrom="page"><wp:posOffset>0</wp:posOffset></wp:positionV>'
        f'<wp:extent cx="{cx}" cy="{cy}"/>'
        '<wp:effectExtent l="0" t="0" r="0" b="0"/><wp:wrapNone/>'
        f'<wp:docPr id="{docpr_id}" name="Page Background {docpr_id}"/>'
        '<wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect="1"/></wp:cNvGraphicFramePr>'
        '<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">'
        '<pic:pic><pic:nvPicPr>'
        f'<pic:cNvPr id="{docpr_id}" name="{xml_escape(media_name)}"/><pic:cNvPicPr/>'
        '</pic:nvPicPr><pic:blipFill>'
        f'<a:blip r:embed="{rid}"/><a:stretch><a:fillRect/></a:stretch>'
        '</pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/>'
        f'<a:ext cx="{cx}" cy="{cy}"/></a:xfrm>'
        '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>'
        '</pic:pic></a:graphicData></a:graphic></wp:anchor></w:drawing></w:r></w:p>'
    )


def text_box_paragraph(line: dict, docpr_id: int) -> str:
    x0, y0, x1, y1 = line["rect"]
    main_size = max(1.0, line["font_size"])
    x = max(0.0, x0 - 0.5)
    y = max(0.0, y0 - main_size * 0.06)
    width = (x1 - x0) + max(12.0, main_size * 1.2)
    height = max(y1 - y0, main_size * 1.35) + main_size * 0.35
    cx = emu(width)
    cy = emu(height)
    px = emu(x)
    py = emu(y)

    ink = line.get("ink", (0, 0, 0))
    text_color = f"{int(ink[0]):02X}{int(ink[1]):02X}{int(ink[2]):02X}"
    width_percent = horizontal_scale_percent(line)

    runs_xml = []
    for run in line["runs"]:
        text = xml_escape(run["text"])
        half_points = max(1, int(round(run["size"] * 2)))
        ascii_family = xml_escape(run["family"])
        east_asia = xml_escape(_east_asia_font(run["family"], run["text"]))
        props = (
            f'<w:rFonts w:ascii="{ascii_family}" w:hAnsi="{ascii_family}" '
            f'w:eastAsia="{east_asia}" w:cs="{ascii_family}"/>'
        )
        if run["bold"]:
            props += "<w:b/><w:bCs/>"
        if run["italic"]:
            props += "<w:i/><w:iCs/>"
        props += f'<w:color w:val="{text_color}"/><w:w w:val="{width_percent}"/>'
        props += f'<w:sz w:val="{half_points}"/><w:szCs w:val="{half_points}"/>'
        if run["underline"]:
            props += '<w:u w:val="single"/>'
        runs_xml.append(
            f'<w:r><w:rPr>{props}</w:rPr><w:t xml:space="preserve">{text}</w:t></w:r>'
        )

    first = line["runs"][0]
    main_half_points = max(1, int(round(main_size * 2)))
    main_family = xml_escape(first["family"])
    main_east_asia = xml_escape(_east_asia_font(first["family"], first["text"]))
    paragraph_props = (
        '<w:spacing w:before="0" w:after="0" w:line="240" w:lineRule="auto"/>'
        '<w:ind w:left="0" w:right="0" w:firstLine="0"/>'
        '<w:jc w:val="left"/>'
        f'<w:rPr><w:rFonts w:ascii="{main_family}" w:hAnsi="{main_family}" '
        f'w:eastAsia="{main_east_asia}"/><w:sz w:val="{main_half_points}"/></w:rPr>'
    )

    return (
        '<w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="20" '
        'w:lineRule="exact"/><w:rPr><w:sz w:val="2"/></w:rPr></w:pPr>'
        '<w:r><w:drawing>'
        '<wp:anchor distT="0" distB="0" distL="0" distR="0" simplePos="0" '
        f'relativeHeight="{docpr_id + 10}" behindDoc="0" locked="0" layoutInCell="1" allowOverlap="1">'
        '<wp:simplePos x="0" y="0"/>'
        f'<wp:positionH relativeFrom="page"><wp:posOffset>{px}</wp:posOffset></wp:positionH>'
        f'<wp:positionV relativeFrom="page"><wp:posOffset>{py}</wp:posOffset></wp:positionV>'
        f'<wp:extent cx="{cx}" cy="{cy}"/>'
        '<wp:effectExtent l="0" t="0" r="0" b="0"/><wp:wrapNone/>'
        f'<wp:docPr id="{docpr_id}" name="TextBox {docpr_id}"/>'
        '<wp:cNvGraphicFramePr/><a:graphic>'
        '<a:graphicData uri="http://schemas.microsoft.com/office/word/2010/wordprocessingShape">'
        '<wps:wsp><wps:cNvSpPr txBox="1"/><wps:spPr>'
        f'<a:xfrm><a:off x="0" y="0"/><a:ext cx="{cx}" cy="{cy}"/></a:xfrm>'
        '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom>'
        '<a:noFill/><a:ln><a:noFill/></a:ln></wps:spPr>'
        f'<wps:txbx><w:txbxContent><w:p><w:pPr>{paragraph_props}</w:pPr>'
        f'{"".join(runs_xml)}</w:p></w:txbxContent></wps:txbx>'
        '<wps:bodyPr rot="0" vert="horz" wrap="none" lIns="0" tIns="0" '
        'rIns="0" bIns="0" anchor="t" anchorCtr="0"><a:noAutofit/></wps:bodyPr>'
        '</wps:wsp></a:graphicData></a:graphic></wp:anchor></w:drawing></w:r></w:p>'
    )


def section_properties_xml(width: float, height: float, include_type: bool) -> str:
    w = max(20, int(round(width * 20)))
    h = max(20, int(round(height * 20)))
    orient = ' w:orient="landscape"' if width > height else ""
    section_type = '<w:type w:val="nextPage"/>' if include_type else ""
    return (
        f"<w:sectPr>{section_type}"
        f'<w:pgSz w:w="{w}" w:h="{h}"{orient}/>'
        '<w:pgMar w:top="0" w:right="0" w:bottom="0" w:left="0" '
        'w:header="0" w:footer="0" w:gutter="0"/>'
        '<w:cols w:space="720"/><w:docGrid w:linePitch="360"/></w:sectPr>'
    )


def build_document_rels(media_rels: list[tuple[str, str]]) -> str:
    rels = [
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" '
        'Target="styles.xml"/>'
    ]
    for rid, media_name in media_rels:
        rels.append(
            f'<Relationship Id="{rid}" '
            'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" '
            f'Target="media/{media_name}"/>'
        )
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        + "".join(rels)
        + "</Relationships>"
    )


def build_content_types() -> str:
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Default Extension="png" ContentType="image/png"/>'
        '<Default Extension="jpeg" ContentType="image/jpeg"/>'
        '<Default Extension="jpg" ContentType="image/jpeg"/>'
        '<Override PartName="/word/document.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
        '<Override PartName="/word/styles.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>'
        '<Override PartName="/docProps/core.xml" '
        'ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>'
        '<Override PartName="/docProps/app.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>'
        "</Types>"
    )


def build_root_rels() -> str:
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
        'Target="word/document.xml"/>'
        '<Relationship Id="rId2" '
        'Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" '
        'Target="docProps/core.xml"/>'
        '<Relationship Id="rId3" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" '
        'Target="docProps/app.xml"/>'
        "</Relationships>"
    )


def build_styles() -> str:
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        "<w:docDefaults><w:rPrDefault><w:rPr>"
        '<w:rFonts w:ascii="Arial" w:hAnsi="Arial" w:eastAsia="Microsoft YaHei"/>'
        '<w:sz w:val="20"/><w:szCs w:val="20"/>'
        "</w:rPr></w:rPrDefault><w:pPrDefault><w:pPr>"
        '<w:spacing w:before="0" w:after="0" w:line="240" w:lineRule="auto"/>'
        "</w:pPr></w:pPrDefault></w:docDefaults>"
        '<w:style w:type="paragraph" w:default="1" w:styleId="Normal">'
        '<w:name w:val="Normal"/><w:qFormat/></w:style></w:styles>'
    )


def build_core_properties() -> str:
    now = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<cp:coreProperties '
        'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/" '
        'xmlns:dcterms="http://purl.org/dc/terms/" '
        'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">'
        "<dc:title>PDF 转 Word</dc:title>"
        f"<dc:creator>{APP_NAME}</dc:creator>"
        f"<cp:lastModifiedBy>{APP_NAME}</cp:lastModifiedBy>"
        f'<dcterms:created xsi:type="dcterms:W3CDTF">{now}</dcterms:created>'
        f'<dcterms:modified xsi:type="dcterms:W3CDTF">{now}</dcterms:modified>'
        "</cp:coreProperties>"
    )


def build_app_properties() -> str:
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" '
        'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">'
        f"<Application>{APP_NAME}</Application></Properties>"
    )


def write_docx(entries: list[tuple[str, object]], output_path: str) -> None:
    ensure_parent(output_path)
    directory = os.path.dirname(os.path.abspath(output_path)) or "."
    temp = os.path.join(directory, f".pdfshrink-{uuid.uuid4().hex}.docx")
    try:
        with zipfile.ZipFile(temp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
            for name, data in entries:
                if isinstance(data, str):
                    data = data.encode("utf-8")
                zf.writestr(name, data)
        move_replace(temp, output_path)
    except Exception as exc:  # noqa: BLE001
        try:
            os.remove(temp)
        except OSError:
            pass
        if isinstance(exc, ToolError):
            raise
        raise ToolError(f"写入失败：{exc}") from exc


# ---------------------------------------------------------------------------
# 命令行界面
# ---------------------------------------------------------------------------


def unique_destination(input_path: str, out_dir: str, suffix: str, ext: str, force: bool) -> str:
    stem = os.path.splitext(os.path.basename(input_path))[0]
    base_name = f"{stem}.{ext}" if not suffix else f"{stem}-{suffix}.{ext}"
    candidate = os.path.join(out_dir, base_name)
    if force or not os.path.exists(candidate):
        return candidate
    counter = 2
    while True:
        name = f"{stem}-{counter}.{ext}" if not suffix else f"{stem}-{suffix}-{counter}.{ext}"
        candidate = os.path.join(out_dir, name)
        if not os.path.exists(candidate):
            return candidate
        counter += 1


def parse_target_mb(raw: str) -> Optional[float]:
    value = raw.strip().upper()
    for suffix in ("MB", "M", "兆"):
        if value.endswith(suffix):
            value = value[: -len(suffix)].strip()
            break
    try:
        number = float(value)
    except ValueError:
        return None
    if number <= 0 or number != number or number == float("inf"):
        return None
    return number


class ConsoleProgress:
    def __init__(self, quiet: bool):
        self.quiet = quiet
        self.is_tty = sys.stdout.isatty()
        self.last = ""

    def __call__(self, fraction: float, message: str) -> None:
        if self.quiet:
            return
        if self.is_tty:
            line = message[:78]
            if line != self.last:
                sys.stdout.write("\r" + line.ljust(78))
                sys.stdout.flush()
                self.last = line
        else:
            if message != self.last and (
                message.startswith("正在压缩：")
                or message.startswith("正在转换：")
                or "完成" in message
            ):
                print(message, flush=True)
                self.last = message

    def clear(self) -> None:
        if not self.quiet and self.is_tty and self.last:
            sys.stdout.write("\r" + " " * 78 + "\r")
            sys.stdout.flush()


USAGE = """PDF 压缩工具 — 压缩 PDF，或把 PDF 转成保持排版的 Word

用法：
  pdf-shrink [选项] <input.pdf> [more.pdf ...]

选项：
  -t, --target <MB>    压缩目标大小，单位 MB（默认 20，支持 20、20M、20MB）
  -w, --to-word        转为 Word（.docx），保持原排版与文字位置
  --dpi <N>            转 Word 时页面背景图的分辨率（默认 180）
  -o, --output <path>  输出文件（仅单个输入时可用）
  -d, --out-dir <dir>  输出目录（默认与输入文件同目录）
  -f, --force          允许覆盖已存在的输出文件
  -q, --quiet          只输出最终结果
  -h, --help           显示帮助

示例：
  pdf-shrink 大文件.pdf
  pdf-shrink 大文件.pdf --target 20 -o 小文件.pdf
  pdf-shrink 报告.pdf --to-word
  pdf-shrink 报告.pdf -w -o 报告.docx
  pdf-shrink *.pdf -t 5 -d ./compressed
"""


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        prog="pdf-shrink",
        description="PDF 压缩与 PDF 转 Word 工具",
        add_help=False,
    )
    parser.add_argument("-h", "--help", action="store_true")
    parser.add_argument("-t", "--target", default="20")
    parser.add_argument("-w", "--to-word", action="store_true")
    parser.add_argument("--dpi", type=float, default=180)
    parser.add_argument("-o", "--output")
    parser.add_argument("-d", "--out-dir")
    parser.add_argument("-f", "--force", action="store_true")
    parser.add_argument("-q", "--quiet", action="store_true")
    parser.add_argument("inputs", nargs="*")
    args = parser.parse_args(argv)

    if args.help:
        print(USAGE)
        return 0
    if not args.inputs:
        print("错误：请至少提供一个 PDF 文件\n", file=sys.stderr)
        print(USAGE, file=sys.stderr)
        return 2
    if args.output and len(args.inputs) > 1:
        print("错误：-o / --output 只能用于单个输入文件", file=sys.stderr)
        return 2
    if not (72 <= args.dpi <= 300):
        print("错误：--dpi 可用范围 72–300", file=sys.stderr)
        return 2
    target_mb = parse_target_mb(args.target)
    if target_mb is None:
        print(f"错误：无效的目标大小：{args.target}", file=sys.stderr)
        return 2
    target_bytes = int(round(target_mb * 1048576))

    had_failure = False
    success_count = 0
    for raw_input in args.inputs:
        input_path = os.path.abspath(os.path.expanduser(raw_input))
        if not os.path.isfile(input_path):
            print(f"错误：找不到文件 {raw_input}", file=sys.stderr)
            had_failure = True
            continue

        if args.output:
            output_path = os.path.abspath(os.path.expanduser(args.output))
        else:
            if args.out_dir:
                out_dir = os.path.abspath(os.path.expanduser(args.out_dir))
            else:
                out_dir = os.path.dirname(input_path)
            if args.to_word:
                output_path = unique_destination(input_path, out_dir, "", "docx", args.force)
            else:
                output_path = unique_destination(
                    input_path, out_dir, "compressed", "pdf", args.force
                )

        if not args.quiet:
            print(f"输入：{input_path}")
            if args.to_word:
                print("模式：PDF → Word（保持排版）")
            else:
                print(f"目标：≤ {format_bytes(target_bytes)}")

        console = ConsoleProgress(args.quiet)
        try:
            if args.to_word:
                result = pdf_to_word(
                    input_path, output_path, dpi=int(args.dpi), progress=console
                )
                console.clear()
                if not args.quiet:
                    print()
                print(f"完成：{result['output']}")
                print(
                    f"  PDF → Word · {result['page_count']} 页 · "
                    f"{result['text_line_count']} 行可编辑文字 · "
                    f"背景图 {result['image_page_count']} 页 · "
                    f"输出 {format_bytes(result['output_bytes'])}"
                )
            else:
                result = compress_pdf(
                    input_path, output_path, target_bytes, progress=console
                )
                console.clear()
                if not args.quiet:
                    print()
                original = result["original_bytes"]
                output = result["output_bytes"]
                percent = output / original * 100 if original else 100
                saved = max(0, original - output)
                print(f"完成：{result['output']}")
                print(
                    f"  {format_bytes(original)} → {format_bytes(output)}"
                    f"（{percent:.1f}%，减少 {format_bytes(saved)}）"
                )
                extra = ""
                if result["dpi"]:
                    extra += f" · {result['dpi']} DPI"
                if result["jpeg_quality"]:
                    extra += f" · JPEG {result['jpeg_quality']}%"
                print(f"  方式：{result['method']}{extra} · {result['page_count']} 页")
            success_count += 1
        except ToolError as exc:
            console.clear()
            if not args.quiet:
                print()
            print(f"失败：{os.path.basename(input_path)}：{exc}", file=sys.stderr)
            had_failure = True
        if not args.quiet:
            print()

    if len(args.inputs) > 1:
        print(f"共处理 {success_count} / {len(args.inputs)} 个文件")
    return 1 if had_failure else 0


if __name__ == "__main__":
    raise SystemExit(main())
