import Foundation
import Darwin
import PDFKit
import AppKit
import CoreGraphics
import ImageIO

public struct PDFWordResult {
    public let outputURL: URL
    public let pageCount: Int
    public let textLineCount: Int
    public let imagePageCount: Int
    public let outputBytes: Int64
}

public enum PDFToWord {
    private struct RGBColor {
        var r: UInt8
        var g: UInt8
        var b: UInt8

        static let black = RGBColor(r: 0, g: 0, b: 0)

        var hex: String {
            String(format: "%02X%02X%02X", r, g, b)
        }
    }

    private struct TextRun {
        let text: String
        let family: String
        let size: CGFloat
        let bold: Bool
        let italic: Bool
        let underline: Bool
    }

    private struct TextLine {
        var runs: [TextRun]
        var rect: CGRect
        var fontSize: CGFloat
        var ink: RGBColor
    }

    private struct MediaFile {
        let name: String
        let data: Data
        let relationshipID: String
    }

    private struct ZipEntry {
        let name: String
        let data: Data
    }

    private static let cjkClass = "\\p{Han}\\p{Hiragana}\\p{Katakana}\\p{Hangul}，。；：！？、（）【】《》“”‘’「」『』"

    /// 把 PDF 转成保持绝对排版的 .docx。
    /// 每行文字是独立定位的文本框；页面中的图片、色块等由背景图保留，原文字区域会被清理。
    public static func convert(
        input: URL,
        output: URL,
        dpi: CGFloat = 180,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> PDFWordResult {
        let originalBytes = fileSize(input)
        guard originalBytes > 0 else {
            throw ShrinkError.unreadable(input.lastPathComponent)
        }
        guard let document = PDFDocument(url: input) else {
            throw ShrinkError.unreadable(input.lastPathComponent)
        }
        if document.isLocked {
            throw ShrinkError.locked(input.lastPathComponent)
        }
        let pageCount = document.pageCount
        guard pageCount > 0 else { throw ShrinkError.emptyPDF }
        guard let cgDocument = CGPDFDocument(input as CFURL) else {
            throw ShrinkError.unreadable(input.lastPathComponent)
        }

        try ensureParentDirectory(for: output)
        let useDPI = max(72, min(dpi, 300))

        var bodyParts: [String] = []
        var mediaFiles: [MediaFile] = []
        var mediaByRID: [(rid: String, media: String)] = []
        var nextDocPrID = 1
        var nextRelationship = 2 // rId1 留给 styles.xml
        var textLineCount = 0
        var imagePageCount = 0
        var sectionProperties: [String] = []

        for pageIndex in 0..<pageCount {
            let pageFraction = Double(pageIndex) / Double(pageCount)
            progress?(0.02 + 0.94 * pageFraction, "正在转换：第 \(pageIndex + 1) / \(pageCount) 页")

            guard let pdfPage = document.page(at: pageIndex),
                  let cgPage = cgDocument.page(at: pageIndex + 1) else {
                throw ShrinkError.unreadable("第 \(pageIndex + 1) 页")
            }

            let box = effectiveBox(for: cgPage)
            let rotation = normalizedRotation(cgPage.rotationAngle)
            let normalized = normalizedPageSize(width: box.width, height: box.height)
            let quarterTurn = (rotation == 90 || rotation == 270)
            let wordWidth = quarterTurn ? normalized.height : normalized.width
            let wordHeight = quarterTurn ? normalized.width : normalized.height
            let normalizeFactor = normalized.width / max(1, box.width)

            // /Rotate 页面用整页背景图保持原始方向：大多数 DOCX 查看器不支持旋转文本框。
            var lines: [TextLine] = []
            if rotation == 0 {
                lines = extractLines(
                    pdfPage: pdfPage,
                    box: box,
                    rotation: rotation,
                    wordWidth: wordWidth,
                    wordHeight: wordHeight,
                    normalizeFactor: normalizeFactor
                )
            }

            let render = renderBackground(
                page: cgPage,
                pageBox: box,
                rotation: rotation,
                wordWidth: wordWidth,
                wordHeight: wordHeight,
                dpi: useDPI,
                masks: lines.map { $0.rect }
            )

            let sampledColors = render.colors
            for index in lines.indices {
                if index < sampledColors.count {
                    lines[index].ink = sampledColors[index]
                }
            }

            // 背景图（页面中非文字的图片/形状）放在最底层。
            if let imageData = render.data {
                let ext = render.ext
                let mediaName = "page\(pageIndex + 1).\(ext)"
                let rid = "rId\(nextRelationship)"
                nextRelationship += 1
                mediaFiles.append(MediaFile(name: mediaName, data: imageData, relationshipID: rid))
                mediaByRID.append((rid, mediaName))
                bodyParts.append(backgroundParagraph(
                    relationshipID: rid,
                    mediaName: mediaName,
                    pageWidth: wordWidth,
                    pageHeight: wordHeight,
                    docPrID: &nextDocPrID
                ))
                imagePageCount += 1
            }

            if lines.isEmpty {
                // 保留空页/纯图片页的页面结构。
                bodyParts.append(tinyParagraph())
            } else {
                for line in lines {
                    bodyParts.append(textBoxParagraph(line: line, rotation: rotation, docPrID: &nextDocPrID))
                }
                textLineCount += lines.count
            }

            let section = sectionPropertiesXML(width: wordWidth, height: wordHeight, includeType: pageIndex < pageCount - 1)
            sectionProperties.append(section)

            if pageIndex < pageCount - 1 {
                bodyParts.append("<w:p><w:pPr>\(section)</w:pPr></w:p>")
            }

            progress?(
                0.02 + 0.94 * Double(pageIndex + 1) / Double(pageCount),
                "正在转换：第 \(pageIndex + 1) / \(pageCount) 页完成"
            )
        }

        progress?(0.97, "正在写入 Word 文档…")

        let documentXML = buildDocumentXML(body: bodyParts.joined(), finalSection: sectionProperties.last ?? "")
        let relsXML = buildDocumentRels(media: mediaByRID)
        let contentTypes = buildContentTypes()
        let rootRels = buildRootRels()
        let styles = buildStyles()
        let coreXML = buildCoreProperties()
        let appXML = buildAppProperties()

        var entries: [ZipEntry] = [
            ZipEntry(name: "[Content_Types].xml", data: Data(contentTypes.utf8)),
            ZipEntry(name: "_rels/.rels", data: Data(rootRels.utf8)),
            ZipEntry(name: "docProps/core.xml", data: Data(coreXML.utf8)),
            ZipEntry(name: "docProps/app.xml", data: Data(appXML.utf8)),
            ZipEntry(name: "word/document.xml", data: Data(documentXML.utf8)),
            ZipEntry(name: "word/_rels/document.xml.rels", data: Data(relsXML.utf8)),
            ZipEntry(name: "word/styles.xml", data: Data(styles.utf8))
        ]
        for media in mediaFiles {
            entries.append(ZipEntry(name: "word/media/\(media.name)", data: media.data))
        }

        try writeStoredZip(entries: entries, to: output)
        progress?(1.0, "完成")

        let outputBytes = fileSize(output)
        return PDFWordResult(
            outputURL: output,
            pageCount: pageCount,
            textLineCount: textLineCount,
            imagePageCount: imagePageCount,
            outputBytes: outputBytes
        )
    }

    // MARK: - 文本提取

    private static func extractLines(
        pdfPage: PDFPage,
        box: CGRect,
        rotation: Int,
        wordWidth: CGFloat,
        wordHeight: CGFloat,
        normalizeFactor: CGFloat
    ) -> [TextLine] {
        guard let pageString = pdfPage.string, !pageString.isEmpty else { return [] }
        let fullRange = NSRange(location: 0, length: (pageString as NSString).length)
        guard let selection = pdfPage.selection(for: fullRange) else { return [] }
        let rawLines = selection.selectionsByLine()

        var result: [TextLine] = []
        for rawLine in rawLines {
            // PDFKit 在 macOS 某些版本会把 attributedStringScaled 调试信息打到 stderr。
            let lineAttributes = withSuppressedStderr { rawLine.attributedString }
            guard let cleaned = cleanedLine(lineAttributes) else { continue }
            let text = cleaned.string
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let bounds = rawLine.bounds(for: pdfPage)
            guard bounds.width > 0.2, bounds.height > 0.2 else { continue }

            let rect = mapToWordRect(
                bounds: bounds,
                boxOrigin: box.origin,
                pageWidth: box.width,
                pageHeight: box.height,
                rotation: rotation,
                wordWidth: wordWidth,
                wordHeight: wordHeight,
                normalizeFactor: normalizeFactor
            )
            guard rect.width > 0.2, rect.height > 0.2 else { continue }

            let fallbackSize = max(1, rect.height * 0.82)
            let runs = makeRuns(from: cleaned, scale: normalizeFactor, fallbackSize: fallbackSize)
            guard !runs.isEmpty else { continue }
            let mainSize = runs.map(\.size).max() ?? fallbackSize

            result.append(TextLine(runs: runs, rect: rect, fontSize: mainSize, ink: .black))
        }

        return mergeLineFragments(result)
    }

    /// PDFKit 有时会把同一视觉行切成多个片段（例如在单词中间断开）。
    /// 把同一高度、水平相邻的片段合并成一个文本框，避免回退字体宽度不同造成重叠。
    private static func mergeLineFragments(_ input: [TextLine]) -> [TextLine] {
        let sorted = input.sorted { a, b in
            if abs(a.rect.minY - b.rect.minY) > 1.5 {
                return a.rect.minY < b.rect.minY
            }
            return a.rect.minX < b.rect.minX
        }

        var merged: [TextLine] = []
        for line in sorted {
            if var last = merged.last {
                let maxSize = max(last.fontSize, line.fontSize)
                let sameRow = abs(last.rect.minY - line.rect.minY) <= max(1.5, maxSize * 0.35)
                let gap = line.rect.minX - last.rect.maxX
                let allowedGap = max(8, maxSize * 2.2)
                if sameRow, gap <= allowedGap, gap >= -allowedGap {
                    last.rect = last.rect.union(line.rect)
                    last.runs = combineRuns(last.runs + line.runs)
                    last.fontSize = max(last.fontSize, line.fontSize)
                    merged[merged.count - 1] = last
                    continue
                }
            }
            merged.append(line)
        }
        return merged
    }

    private static func combineRuns(_ runs: [TextRun]) -> [TextRun] {
        var merged: [TextRun] = []
        for run in runs where !run.text.isEmpty {
            if let last = merged.last,
               last.family == run.family,
               abs(last.size - run.size) < 0.01,
               last.bold == run.bold,
               last.italic == run.italic,
               last.underline == run.underline {
                merged[merged.count - 1] = TextRun(
                    text: last.text + run.text,
                    family: last.family,
                    size: last.size,
                    bold: last.bold,
                    italic: last.italic,
                    underline: last.underline
                )
            } else {
                merged.append(run)
            }
        }
        return merged
    }

    private static func cleanedLine(_ input: NSAttributedString?) -> NSMutableAttributedString? {
        guard let input else { return nil }
        let mutable = NSMutableAttributedString(attributedString: input)

        replaceMatches(pattern: "\\s+", with: " ", in: mutable)
        deleteMatches(pattern: "^\\s+|\\s+$", in: mutable)
        guard mutable.length > 0 else { return nil }

        // 去掉汉字/日文/韩文之间以及中文标点旁被 PDFKit 插入的空格。
        deleteMatches(pattern: "(?<=[\(cjkClass)])\\s+(?=[\(cjkClass)])", in: mutable)
        deleteMatches(pattern: "\\s+(?=[，。；：！？、）】》”’」』])", in: mutable)
        deleteMatches(pattern: "(?<=[（【《“‘「『])\\s+", in: mutable)
        deleteMatches(pattern: "(?<=[，。；：！？、）】》])\\s+", in: mutable)
        deleteMatches(pattern: "\\s+(?=[.,;:!?])", in: mutable)
        deleteMatches(pattern: "(?<=[（(\\[])\\s+", in: mutable)
        replaceMatches(pattern: "(?<=[A-Za-z])-\\s+(?=\\d)", with: "-", in: mutable)

        let tokens = mutable.string
            .split(separator: " ", omittingEmptySubsequences: true)
            .map(String.init)
        var alnumTokenCount = 0
        var singleAlnumCount = 0
        for token in tokens {
            let alnum = token.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            if !alnum.isEmpty {
                alnumTokenCount += 1
                if alnum.count == 1 { singleAlnumCount += 1 }
            }
        }

        // 很多 PDF 会把每个字都拆成单独的 token（例如 “R e s u m e”）。
        // 当绝大多数英文 token 都是单字符时，删掉整行空格。
        if alnumTokenCount >= 2,
           Double(singleAlnumCount) / Double(alnumTokenCount) >= 0.6 {
            deleteMatches(pattern: " ", in: mutable)
        } else {
            joinBrokenLatinTokens(in: mutable)
        }

        deleteMatches(pattern: "^\\s+|\\s+$", in: mutable)
        return mutable.length > 0 ? mutable : nil
    }

    /// 修复部分 PDF 在英文单词内部错误插入空格的情况，例如 “D eepAgents”“Repor tLab”。
    /// 只在含中文的行上做保守合并，避免破坏正常英文句子。
    private static func joinBrokenLatinTokens(in attr: NSMutableAttributedString) {
        guard containsCJK(attr.string) else { return }
        let keepWords: Set<String> = [
            "the", "and", "for", "with", "from", "this", "that", "are", "was", "were",
            "has", "have", "not", "but", "you", "your", "our", "can", "will", "all",
            "any", "use", "using", "into", "over", "per", "via", "big", "new", "old",
            "low", "high", "top", "end", "key", "web", "app", "data", "my", "is",
            "in", "on", "at", "to", "of", "or", "an", "as", "by", "we", "it", "us",
            "uk", "eu", "un", "pr", "hr"
        ]

        func isASCIIAlnum(_ unit: unichar) -> Bool {
            (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122)
        }
        func isWordUnit(_ unit: unichar) -> Bool {
            isASCIIAlnum(unit) || unit == 45 || unit == 43 || unit == 35
        }

        // 同一个词可能被拆成多段（如 “La ngfus e”），多跑几轮直到没有可合并的空格。
        for _ in 0..<4 {
            let ns = attr.string as NSString
            guard ns.length > 2 else { break }
            var spacesToDelete: [Int] = []

            for i in 1..<(ns.length - 1) {
                guard ns.character(at: i) == 32,
                      isASCIIAlnum(ns.character(at: i - 1)),
                      isASCIIAlnum(ns.character(at: i + 1)) else { continue }

                var leftStart = i - 1
                while leftStart > 0, isWordUnit(ns.character(at: leftStart - 1)) {
                    leftStart -= 1
                }
                var rightEnd = i + 1
                while rightEnd + 1 < ns.length, isWordUnit(ns.character(at: rightEnd + 1)) {
                    rightEnd += 1
                }

                let left = ns.substring(with: NSRange(location: leftStart, length: i - leftStart))
                let right = ns.substring(with: NSRange(location: i + 1, length: rightEnd - i))
                guard let leftFirst = left.first, leftFirst.isUppercase else { continue }
                guard !keepWords.contains(left.lowercased()) else { continue }
                guard let rightFirst = right.first else { continue }

                let leftAllCaps = left.unicodeScalars.allSatisfy { scalar in
                    (scalar.value >= 65 && scalar.value <= 90)
                        || (scalar.value >= 48 && scalar.value <= 57)
                        || scalar == "-" || scalar == "+" || scalar == "#"
                }
                let rightStartsLower = rightFirst.isLowercase
                let rightStartsUpper = rightFirst.isUppercase
                let rightHasUpperInside = right.dropFirst().contains { $0.isUppercase }
                let rightIsLower = right.allSatisfy { !$0.isUppercase }
                let leftHasUpper = left.contains { $0.isUppercase }

                var shouldJoin = false
                if rightStartsLower, left.count == 1 {
                    shouldJoin = true
                } else if rightStartsLower, left.count <= 3, !leftAllCaps, rightIsLower {
                    shouldJoin = true
                } else if rightStartsLower, left.count <= 5, rightHasUpperInside {
                    shouldJoin = true
                } else if rightStartsLower, right.count == 1, left.count >= 2 {
                    shouldJoin = true
                } else if rightStartsLower, right.count <= 2, leftHasUpper, left.count >= 3 {
                    shouldJoin = true
                } else if rightStartsUpper, left.count == 2, !leftAllCaps {
                    shouldJoin = true
                } else if rightStartsUpper, right.count == 1, left.count >= 2 {
                    shouldJoin = true
                }

                if shouldJoin {
                    spacesToDelete.append(i)
                }
            }

            if spacesToDelete.isEmpty { break }
            for position in spacesToDelete.reversed() {
                attr.deleteCharacters(in: NSRange(location: position, length: 1))
            }
        }
    }

    private static func makeRuns(
        from attributed: NSAttributedString,
        scale: CGFloat,
        fallbackSize: CGFloat
    ) -> [TextRun] {
        var runs: [TextRun] = []
        let full = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: full) { attrs, range, _ in
            let text = (attributed.string as NSString).substring(with: range)
            guard !text.isEmpty else { return }

            let font = attrs[.font] as? NSFont
            var family = font?.familyName ?? font?.fontName ?? "Arial"
            if let plus = family.firstIndex(of: "+") {
                family = String(family[family.index(after: plus)...])
            }
            if family.isEmpty { family = "Arial" }

            let traits = font?.fontDescriptor.symbolicTraits ?? []
            let lower = ((font?.fontName ?? "") + " " + family).lowercased()
            let bold = traits.contains(.bold)
                || lower.contains("bold")
                || lower.contains("semibold")
                || lower.contains("heavy")
                || lower.contains("black")
            let italic = traits.contains(.italic)
                || lower.contains("italic")
                || lower.contains("oblique")
            let underline = ((attrs[.underlineStyle] as? Int) ?? 0) != 0
            let size = max(1, (font?.pointSize ?? fallbackSize / max(scale, 0.01)) * scale)

            runs.append(TextRun(
                text: text,
                family: family,
                size: size,
                bold: bold,
                italic: italic,
                underline: underline
            ))
        }

        // 合并相邻同样式 run，减少 XML 体积。
        return combineRuns(runs)
    }

    private static func mapToWordRect(
        bounds: CGRect,
        boxOrigin: CGPoint,
        pageWidth: CGFloat,
        pageHeight: CGFloat,
        rotation: Int,
        wordWidth: CGFloat,
        wordHeight: CGFloat,
        normalizeFactor: CGFloat
    ) -> CGRect {
        let x0 = bounds.minX - boxOrigin.x
        let y0 = bounds.minY - boxOrigin.y
        let x1 = bounds.maxX - boxOrigin.x
        let y1 = bounds.maxY - boxOrigin.y
        let corners = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]

        let mapped: [(CGFloat, CGFloat)]
        switch rotation {
        case 90:
            mapped = corners.map { ($0.1, pageWidth - $0.0) }
        case 180:
            mapped = corners.map { (pageWidth - $0.0, pageHeight - $0.1) }
        case 270:
            mapped = corners.map { (pageHeight - $0.1, $0.0) }
        default:
            mapped = corners
        }

        let xs = mapped.map { $0.0 }
        let ys = mapped.map { $0.1 }
        let minX = (xs.min() ?? 0) * normalizeFactor
        let maxX = (xs.max() ?? 0) * normalizeFactor
        let minY = (ys.min() ?? 0) * normalizeFactor
        let maxY = (ys.max() ?? 0) * normalizeFactor

        // PDF 坐标原点在左下角；Word 文本框坐标原点在页面左上角。
        return CGRect(
            x: minX,
            y: wordHeight - maxY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
    }

    // MARK: - 页面渲染、文字擦除和取色

    private static func renderBackground(
        page: CGPDFPage,
        pageBox: CGRect,
        rotation: Int,
        wordWidth: CGFloat,
        wordHeight: CGFloat,
        dpi: CGFloat,
        masks: [CGRect]
    ) -> (data: Data?, ext: String, colors: [RGBColor]) {
        let scale = dpi / 72.0
        let pixelWidth = max(1, Int((wordWidth * scale).rounded(.up)))
        let pixelHeight = max(1, Int((wordHeight * scale).rounded(.up)))
        var pixels = [UInt8](repeating: 255, count: pixelWidth * pixelHeight * 4)
        var colors = [RGBColor](repeating: .black, count: masks.count)

        let rendered: CGImage? = pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> CGImage? in
            guard let base = raw.baseAddress else { return nil }
            let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(
                data: base,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: pixelWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo
            ) else { return nil }

            let destination = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(destination)
            context.interpolationQuality = .high
            context.setShouldAntialias(true)

            let quarterTurn = (rotation == 90 || rotation == 270)
            let sourceWidth = quarterTurn ? pixelHeight : pixelWidth
            let sourceHeight = quarterTurn ? pixelWidth : pixelHeight

            if rotation != 0 {
                context.translateBy(x: CGFloat(pixelWidth) / 2, y: CGFloat(pixelHeight) / 2)
                context.rotate(by: -CGFloat(rotation) * .pi / 180)
                context.translateBy(x: -CGFloat(sourceWidth) / 2, y: -CGFloat(sourceHeight) / 2)
            }

            let scaleX = CGFloat(sourceWidth) / pageBox.width
            let scaleY = CGFloat(sourceHeight) / pageBox.height
            let transform = CGAffineTransform(
                a: scaleX, b: 0, c: 0, d: scaleY,
                tx: -pageBox.minX * scaleX,
                ty: -pageBox.minY * scaleY
            )
            context.concatenate(transform)
            context.drawPDFPage(page)

            let buffer = raw.bindMemory(to: UInt8.self)
            guard let bufferBase = buffer.baseAddress else { return nil }
            let pixelRects = masks.map { mask -> PixelRect in
                let x0 = max(0, min(pixelWidth - 1, Int(floor(mask.minX * scale)) - 1))
                let y0 = max(0, min(pixelHeight - 1, Int(floor(mask.minY * scale)) - 1))
                let x1 = max(x0 + 1, min(pixelWidth, Int(ceil(mask.maxX * scale)) + 1))
                let y1 = max(y0 + 1, min(pixelHeight, Int(ceil(mask.maxY * scale)) + 1))
                return PixelRect(x0: x0, y0: y0, x1: x1, y1: y1)
            }

            // 先取色（此时图像还没被擦除）。
            for index in pixelRects.indices {
                let info = sampleColors(
                    buffer: bufferBase,
                    width: pixelWidth,
                    height: pixelHeight,
                    rect: pixelRects[index]
                )
                colors[index] = info.ink
                maskText(
                    buffer: bufferBase,
                    width: pixelWidth,
                    height: pixelHeight,
                    rect: pixelRects[index],
                    background: info.background,
                    ink: info.ink,
                    flatBackground: info.flat
                )
            }

            return context.makeImage()
        }

        guard let image = rendered else { return (nil, "png", colors) }

        // 统计非白像素；纯白页面不需要嵌入背景图。
        var nonWhite = 0
        var total = 0
        if let dataProvider = image.dataProvider, let cfData = dataProvider.data {
            let bytes = CFDataGetBytePtr(cfData)
            let length = CFDataGetLength(cfData)
            if let bytes {
                var i = 0
                while i + 3 < length {
                    let r = bytes[i]
                    let g = bytes[i + 1]
                    let b = bytes[i + 2]
                    if r < 245 || g < 245 || b < 245 { nonWhite += 1 }
                    total += 1
                    i += 4
                }
            }
        }
        let nonWhiteRatio = total > 0 ? Double(nonWhite) / Double(total) : 0
        if nonWhiteRatio < 0.003 {
            return (nil, "png", colors)
        }

        if nonWhiteRatio < 0.35 {
            if let png = encodeImage(image, type: "public.png", quality: nil) {
                return (png, "png", colors)
            }
        }
        if let jpeg = encodeImage(image, type: "public.jpeg", quality: 0.86) {
            return (jpeg, "jpeg", colors)
        }
        if let png = encodeImage(image, type: "public.png", quality: nil) {
            return (png, "png", colors)
        }
        return (nil, "png", colors)
    }

    private struct PixelRect {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int
    }

    private static func sampleColors(
        buffer: UnsafeMutablePointer<UInt8>,
        width: Int,
        height: Int,
        rect: PixelRect
    ) -> (background: RGBColor, ink: RGBColor, flat: Bool) {
        var samples: [RGBColor] = []
        samples.reserveCapacity(256)

        let outerX0 = max(0, rect.x0 - 3)
        let outerY0 = max(0, rect.y0 - 3)
        let outerX1 = min(width, rect.x1 + 3)
        let outerY1 = min(height, rect.y1 + 3)

        // 取文本框外圈像素，用中位数估计背景色。
        let ringPoints = 80
        for i in 0..<ringPoints {
            let t = Double(i) / Double(max(1, ringPoints - 1))
            let topX = outerX0 + Int(t * Double(max(0, outerX1 - outerX0 - 1)))
            let sideY = outerY0 + Int(t * Double(max(0, outerY1 - outerY0 - 1)))
            samples.append(readPixel(buffer, width: width, x: topX, y: outerY0))
            samples.append(readPixel(buffer, width: width, x: topX, y: max(0, outerY1 - 1)))
            samples.append(readPixel(buffer, width: width, x: outerX0, y: sideY))
            samples.append(readPixel(buffer, width: width, x: max(0, outerX1 - 1), y: sideY))
        }

        let background = medianColor(samples)
        var nearBackground = 0
        for color in samples {
            if colorDistance(color, background) <= 32 * 32 {
                nearBackground += 1
            }
        }
        let flat = Double(nearBackground) / Double(max(1, samples.count)) >= 0.6

        var maxDistance = 0
        for y in rect.y0..<rect.y1 {
            for x in rect.x0..<rect.x1 {
                let pixel = readPixel(buffer, width: width, x: x, y: y)
                let d = colorDistance(pixel, background)
                if d > maxDistance { maxDistance = d }
            }
        }

        if maxDistance < 24 {
            return (background, .black, flat)
        }

        let threshold = maxDistance * 45 / 100
        var sumR = 0
        var sumG = 0
        var sumB = 0
        var count = 0
        for y in rect.y0..<rect.y1 {
            for x in rect.x0..<rect.x1 {
                let pixel = readPixel(buffer, width: width, x: x, y: y)
                if colorDistance(pixel, background) >= threshold {
                    sumR += Int(pixel.r)
                    sumG += Int(pixel.g)
                    sumB += Int(pixel.b)
                    count += 1
                }
            }
        }
        guard count > 0 else { return (background, .black, flat) }
        let ink = RGBColor(
            r: UInt8(max(0, min(255, sumR / count))),
            g: UInt8(max(0, min(255, sumG / count))),
            b: UInt8(max(0, min(255, sumB / count)))
        )
        return (background, ink, flat)
    }

    private static func maskText(
        buffer: UnsafeMutablePointer<UInt8>,
        width: Int,
        height: Int,
        rect: PixelRect,
        background: RGBColor,
        ink: RGBColor,
        flatBackground: Bool
    ) {
        for y in rect.y0..<rect.y1 {
            for x in rect.x0..<rect.x1 {
                let pixel = readPixel(buffer, width: width, x: x, y: y)
                let dBg = colorDistance(pixel, background)
                guard dBg > 10 else { continue }
                let dInk = colorDistance(pixel, ink)
                let shouldMask: Bool
                if flatBackground {
                    shouldMask = true
                } else {
                    shouldMask = dInk < dBg
                }
                if shouldMask {
                    let offset = (y * width + x) * 4
                    buffer[offset] = background.r
                    buffer[offset + 1] = background.g
                    buffer[offset + 2] = background.b
                    buffer[offset + 3] = 255
                }
            }
        }
    }

    private static func readPixel(
        _ buffer: UnsafeMutablePointer<UInt8>,
        width: Int,
        x: Int,
        y: Int
    ) -> RGBColor {
        let offset = (y * width + x) * 4
        return RGBColor(r: buffer[offset], g: buffer[offset + 1], b: buffer[offset + 2])
    }

    private static func colorDistance(_ a: RGBColor, _ b: RGBColor) -> Int {
        let dr = Int(a.r) - Int(b.r)
        let dg = Int(a.g) - Int(b.g)
        let db = Int(a.b) - Int(b.b)
        return dr * dr + dg * dg + db * db
    }

    private static func medianColor(_ colors: [RGBColor]) -> RGBColor {
        guard !colors.isEmpty else { return RGBColor(r: 255, g: 255, b: 255) }
        let rs = colors.map { Int($0.r) }.sorted()
        let gs = colors.map { Int($0.g) }.sorted()
        let bs = colors.map { Int($0.b) }.sorted()
        let mid = colors.count / 2
        return RGBColor(r: UInt8(rs[mid]), g: UInt8(gs[mid]), b: UInt8(bs[mid]))
    }

    private static func encodeImage(_ image: CGImage, type: String, quality: CGFloat?) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            type as CFString,
            1,
            nil
        ) else { return nil }
        var properties: [CFString: Any] = [:]
        if let quality {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - WordprocessingML

    private static func buildDocumentXML(body: String, finalSection: String) -> String {
        let namespaces = [
            "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"",
            "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"",
            "xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\"",
            "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"",
            "xmlns:pic=\"http://schemas.openxmlformats.org/drawingml/2006/picture\"",
            "xmlns:wps=\"http://schemas.microsoft.com/office/word/2010/wordprocessingShape\"",
            "xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\"",
            "mc:Ignorable=\"wps\""
        ].joined(separator: " ")

        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document \(namespaces)><w:body>\(body)\(finalSection)</w:body></w:document>
        """
    }

    private static func tinyParagraph() -> String {
        "<w:p><w:pPr><w:spacing w:before=\"0\" w:after=\"0\" w:line=\"20\" w:lineRule=\"exact\"/><w:rPr><w:sz w:val=\"2\"/></w:rPr></w:pPr></w:p>"
    }

    private static func backgroundParagraph(
        relationshipID: String,
        mediaName: String,
        pageWidth: CGFloat,
        pageHeight: CGFloat,
        docPrID: inout Int
    ) -> String {
        let id = docPrID
        docPrID += 1
        let cx = emu(pageWidth)
        let cy = emu(pageHeight)
        return """
        <w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="20" w:lineRule="exact"/><w:rPr><w:sz w:val="2"/></w:rPr></w:pPr><w:r><w:drawing><wp:anchor distT="0" distB="0" distL="0" distR="0" simplePos="0" relativeHeight="1" behindDoc="1" locked="0" layoutInCell="1" allowOverlap="1"><wp:simplePos x="0" y="0"/><wp:positionH relativeFrom="page"><wp:posOffset>0</wp:posOffset></wp:positionH><wp:positionV relativeFrom="page"><wp:posOffset>0</wp:posOffset></wp:positionV><wp:extent cx="\(cx)" cy="\(cy)"/><wp:effectExtent l="0" t="0" r="0" b="0"/><wp:wrapNone/><wp:docPr id="\(id)" name="Page Background \(id)"/><wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect="1"/></wp:cNvGraphicFramePr><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic><pic:nvPicPr><pic:cNvPr id="\(id)" name="\(xmlEscape(mediaName))"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="\(relationshipID)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:anchor></w:drawing></w:r></w:p>
        """
    }

    private static func textBoxParagraph(line: TextLine, rotation: Int, docPrID: inout Int) -> String {
        let id = docPrID
        docPrID += 1
        let mainSize = max(1, line.fontSize)
        let quarterTurn = (rotation == 90 || rotation == 270)

        // line.rect 是页面旋转后的视觉包围盒；恢复出文字自身坐标下的宽高。
        let localWidth = quarterTurn ? line.rect.height : line.rect.width
        let localHeight = quarterTurn ? line.rect.width : line.rect.height
        let width = localWidth + max(12, mainSize * 1.2)
        let height = max(localHeight, mainSize * 1.35) + mainSize * 0.35

        // 文字起点在旋转后的视觉页面中的位置（左上角/右上角/右下角/左下角）。
        var startX = (rotation == 90 || rotation == 180) ? line.rect.maxX : line.rect.minX
        var startY = (rotation == 180 || rotation == 270) ? line.rect.maxY : line.rect.minY
        let baselineLift = mainSize * 0.06
        switch rotation {
        case 90:
            startX += baselineLift
        case 180:
            startY += baselineLift
        case 270:
            startX -= baselineLift
        default:
            startY -= baselineLift
        }

        // 形状绕中心旋转后，要让文本框本地左上角落到 start。
        let anchorX: CGFloat
        let anchorY: CGFloat
        switch rotation {
        case 90:
            anchorX = startX - height / 2 - width / 2
            anchorY = startY + width / 2 - height / 2
        case 180:
            anchorX = startX - width
            anchorY = startY - height
        case 270:
            anchorX = startX + height / 2 - width / 2
            anchorY = startY - width / 2 - height / 2
        default:
            anchorX = startX
            anchorY = startY
        }

        let xEmu = emu(anchorX)
        let yEmu = emu(anchorY)
        let wEmu = emu(width)
        let hEmu = emu(height)
        let rotationAttr = rotation == 0 ? "" : " rot=\"\(rotation * 60000)\""

        let textColor = line.ink.hex
        let widthPercent = horizontalScalePercent(for: line, targetWidth: localWidth)
        let runsXML = line.runs.map { run -> String in
            let text = xmlEscape(run.text)
            let halfPoints = max(1, Int((run.size * 2).rounded()))
            let asciiFamily = xmlEscape(run.family)
            let eastAsia = eastAsiaFont(for: run)
            var props = "<w:rFonts w:ascii=\"\(asciiFamily)\" w:hAnsi=\"\(asciiFamily)\" w:eastAsia=\"\(xmlEscape(eastAsia))\" w:cs=\"\(asciiFamily)\"/>"
            if run.bold { props += "<w:b/><w:bCs/>" }
            if run.italic { props += "<w:i/><w:iCs/>" }
            props += "<w:color w:val=\"\(textColor)\"/><w:w w:val=\"\(widthPercent)\"/>"
            props += "<w:sz w:val=\"\(halfPoints)\"/><w:szCs w:val=\"\(halfPoints)\"/>"
            if run.underline { props += "<w:u w:val=\"single\"/>" }
            return "<w:r><w:rPr>\(props)</w:rPr><w:t xml:space=\"preserve\">\(text)</w:t></w:r>"
        }.joined()

        let mainHalfPoints = max(1, Int((mainSize * 2).rounded()))
        let mainFamily = xmlEscape(line.runs.first?.family ?? "Arial")
        let mainEastAsia = line.runs.first.map { eastAsiaFont(for: $0) } ?? mainFamily
        let paragraphProps =
            "<w:spacing w:before=\"0\" w:after=\"0\" w:line=\"240\" w:lineRule=\"auto\"/>" +
            "<w:ind w:left=\"0\" w:right=\"0\" w:firstLine=\"0\"/>" +
            "<w:jc w:val=\"left\"/>" +
            "<w:rPr><w:rFonts w:ascii=\"\(mainFamily)\" w:hAnsi=\"\(mainFamily)\" w:eastAsia=\"\(xmlEscape(mainEastAsia))\"/><w:sz w:val=\"\(mainHalfPoints)\"/></w:rPr>"

        return """
        <w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="20" w:lineRule="exact"/><w:rPr><w:sz w:val="2"/></w:rPr></w:pPr><w:r><w:drawing><wp:anchor distT="0" distB="0" distL="0" distR="0" simplePos="0" relativeHeight="\(id + 10)" behindDoc="0" locked="0" layoutInCell="1" allowOverlap="1"><wp:simplePos x="0" y="0"/><wp:positionH relativeFrom="page"><wp:posOffset>\(xEmu)</wp:posOffset></wp:positionH><wp:positionV relativeFrom="page"><wp:posOffset>\(yEmu)</wp:posOffset></wp:positionV><wp:extent cx="\(wEmu)" cy="\(hEmu)"/><wp:effectExtent l="0" t="0" r="0" b="0"/><wp:wrapNone/><wp:docPr id="\(id)" name="TextBox \(id)"/><wp:cNvGraphicFramePr/><a:graphic><a:graphicData uri="http://schemas.microsoft.com/office/word/2010/wordprocessingShape"><wps:wsp><wps:cNvSpPr txBox="1"/><wps:spPr><a:xfrm\(rotationAttr)><a:off x="0" y="0"/><a:ext cx="\(wEmu)" cy="\(hEmu)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/><a:ln><a:noFill/></a:ln></wps:spPr><wps:txbx><w:txbxContent><w:p><w:pPr>\(paragraphProps)</w:pPr>\(runsXML)</w:p></w:txbxContent></wps:txbx><wps:bodyPr rot="0" vert="horz" wrap="none" lIns="0" tIns="0" rIns="0" bIns="0" anchor="t" anchorCtr="0"><a:noAutofit/></wps:bodyPr></wps:wsp></a:graphicData></a:graphic></wp:anchor></w:drawing></w:r></w:p>
        """
    }

    private static func sectionPropertiesXML(width: CGFloat, height: CGFloat, includeType: Bool) -> String {
        let w = max(20, Int((width * 20).rounded()))
        let h = max(20, Int((height * 20).rounded()))
        let orient = width > height ? " w:orient=\"landscape\"" : ""
        let type = includeType ? "<w:type w:val=\"nextPage\"/>" : ""
        return "<w:sectPr>\(type)<w:pgSz w:w=\"\(w)\" w:h=\"\(h)\"\(orient)/><w:pgMar w:top=\"0\" w:right=\"0\" w:bottom=\"0\" w:left=\"0\" w:header=\"0\" w:footer=\"0\" w:gutter=\"0\"/><w:cols w:space=\"720\"/><w:docGrid w:linePitch=\"360\"/></w:sectPr>"
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    private static func horizontalScalePercent(for line: TextLine, targetWidth: CGFloat) -> Int {
        guard targetWidth > 0.5 else { return 100 }
        var naturalWidth: CGFloat = 0
        for run in line.runs {
            let eastAsia = eastAsiaFont(for: run)
            let fontName = containsCJK(run.text) && eastAsia != run.family ? eastAsia : run.family
            var font = NSFont(name: fontName, size: run.size)
                ?? NSFont(name: run.family, size: run.size)
                ?? NSFont.systemFont(ofSize: run.size)
            if run.bold {
                font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
            if run.italic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            naturalWidth += (run.text as NSString).size(withAttributes: [.font: font]).width
        }
        guard naturalWidth > 0.5 else { return 100 }
        // 用 Word 的字符横向缩放（w:w）让替代字体的行宽尽量贴合原 PDF 行宽。
        let ratio = targetWidth / naturalWidth
        let clamped = min(1.08, max(0.55, ratio))
        return max(55, min(108, Int((clamped * 100).rounded())))
    }

    private static func eastAsiaFont(for run: TextRun) -> String {
        guard containsCJK(run.text) else { return run.family }
        let lower = run.family.lowercased()
        if lower.contains("pingfang")
            || lower.contains("song")
            || lower.contains("hei")
            || lower.contains("kai")
            || lower.contains("noto")
            || lower.contains("source han")
            || lower.contains("yahei")
            || lower.contains("simsun")
            || lower.contains("ming") {
            return run.family
        }
        return "PingFang SC"
    }

    private static func buildDocumentRels(media: [(rid: String, media: String)]) -> String {
        var relationships = [
            "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>"
        ]
        for item in media {
            relationships.append(
                "<Relationship Id=\"\(item.rid)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"media/\(item.media)\"/>"
            )
        }
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(relationships.joined())</Relationships>
        """
    }

    private static func buildContentTypes() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="xml" ContentType="application/xml"/>
        <Default Extension="png" ContentType="image/png"/>
        <Default Extension="jpeg" ContentType="image/jpeg"/>
        <Default Extension="jpg" ContentType="image/jpeg"/>
        <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
        <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
        <Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>
        </Types>
        """
    }

    private static func buildRootRels() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
        <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>
        </Relationships>
        """
    }

    private static func buildStyles() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial" w:eastAsia="PingFang SC"/><w:sz w:val="20"/><w:szCs w:val="20"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:before="0" w:after="0" w:line="240" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>
        <w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style>
        </w:styles>
        """
    }

    private static func buildCoreProperties() -> String {
        let formatter = ISO8601DateFormatter()
        let now = formatter.string(from: Date())
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        <dc:title>PDF 转 Word</dc:title><dc:creator>PDF 压缩工具</dc:creator><cp:lastModifiedBy>PDF 压缩工具</cp:lastModifiedBy><dcterms:created xsi:type="dcterms:W3CDTF">\(now)</dcterms:created><dcterms:modified xsi:type="dcterms:W3CDTF">\(now)</dcterms:modified>
        </cp:coreProperties>
        """
    }

    private static func buildAppProperties() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><Application>PDF 压缩工具</Application></Properties>
        """
    }

    // MARK: - 工具函数

    private static func emu(_ points: CGFloat) -> Int {
        Int((points * 12700.0).rounded())
    }

    private static func xmlEscape(_ string: String) -> String {
        var result = ""
        result.reserveCapacity(string.count)
        for scalar in string.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            default:
                if scalar.value < 0x20 && scalar != "\t" && scalar != "\n" && scalar != "\r" {
                    continue
                }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func withSuppressedStderr<T>(_ body: () -> T) -> T {
        let saved = dup(STDERR_FILENO)
        let nullFD = open("/dev/null", O_WRONLY)
        if saved >= 0, nullFD >= 0 {
            dup2(nullFD, STDERR_FILENO)
        }
        defer {
            if saved >= 0 {
                dup2(saved, STDERR_FILENO)
                close(saved)
            }
            if nullFD >= 0 { close(nullFD) }
        }
        return body()
    }

    private static func replaceMatches(pattern: String, with replacement: String, in attr: NSMutableAttributedString) {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = attr.string as NSString
        let matches = regex.matches(in: attr.string, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            attr.replaceCharacters(in: match.range, with: replacement)
        }
    }

    private static func deleteMatches(pattern: String, in attr: NSMutableAttributedString) {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = attr.string as NSString
        let matches = regex.matches(in: attr.string, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            attr.deleteCharacters(in: match.range)
        }
    }

    private static func effectiveBox(for page: CGPDFPage) -> CGRect {
        let crop = page.getBoxRect(.cropBox)
        if crop.width > 1, crop.height > 1 { return crop }
        return page.getBoxRect(.mediaBox)
    }

    private static func normalizedRotation(_ angle: Int32) -> Int {
        let value = Int(angle) % 360
        return value < 0 ? value + 360 : value
    }

    private static func normalizedPageSize(width: CGFloat, height: CGFloat) -> (width: CGFloat, height: CGFloat) {
        let longest = max(width, height)
        guard longest > 1200 else { return (width, height) }
        let factor = 842.0 / longest
        return (width * factor, height * factor)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return 0 }
        return Int64(size)
    }

    private static func ensureParentDirectory(for url: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            throw ShrinkError.cannotWrite(error.localizedDescription)
        }
    }

    // MARK: - 无压缩 ZIP 写入（DOCX 本质是 ZIP）

    private static func writeStoredZip(entries: [ZipEntry], to url: URL) throws {
        var archive = Data()
        var central = Data()

        let now = Date()
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        let year = max(1980, parts.year ?? 2020)
        let month = parts.month ?? 1
        let day = parts.day ?? 1
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        let second = parts.second ?? 0
        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)

        for entry in entries {
            guard archive.count <= Int(UInt32.max), entry.data.count <= Int(UInt32.max) else {
                throw ShrinkError.cannotWrite("生成的 docx 超过 4 GB")
            }
            let nameData = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let localOffset = UInt32(archive.count)

            archive.appendLE32(0x04034b50)
            archive.appendLE16(20)
            archive.appendLE16(0x0800)
            archive.appendLE16(0)
            archive.appendLE16(dosTime)
            archive.appendLE16(dosDate)
            archive.appendLE32(crc)
            archive.appendLE32(size)
            archive.appendLE32(size)
            archive.appendLE16(UInt16(nameData.count))
            archive.appendLE16(0)
            archive.append(nameData)
            archive.append(entry.data)

            central.appendLE32(0x02014b50)
            central.appendLE16(20)
            central.appendLE16(20)
            central.appendLE16(0x0800)
            central.appendLE16(0)
            central.appendLE16(dosTime)
            central.appendLE16(dosDate)
            central.appendLE32(crc)
            central.appendLE32(size)
            central.appendLE32(size)
            central.appendLE16(UInt16(nameData.count))
            central.appendLE16(0)
            central.appendLE16(0)
            central.appendLE16(0)
            central.appendLE16(0)
            central.appendLE32(0)
            central.appendLE32(localOffset)
            central.append(nameData)
        }

        guard archive.count <= Int(UInt32.max), central.count <= Int(UInt32.max) else {
            throw ShrinkError.cannotWrite("生成的 docx 超过 4 GB")
        }
        let centralOffset = UInt32(archive.count)
        let centralSize = UInt32(central.count)
        archive.append(central)

        archive.appendLE32(0x06054b50)
        archive.appendLE16(0)
        archive.appendLE16(0)
        archive.appendLE16(UInt16(entries.count))
        archive.appendLE16(UInt16(entries.count))
        archive.appendLE32(centralSize)
        archive.appendLE32(centralOffset)
        archive.appendLE16(0)

        do {
            try archive.write(to: url, options: .atomic)
        } catch {
            throw ShrinkError.cannotWrite(error.localizedDescription)
        }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        let table = crcTable
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<bytes.count {
                let index = Int((crc ^ UInt32(bytes[i])) & 0xFF)
                crc = table[index] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()
}

private extension Data {
    mutating func appendLE16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE32(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
