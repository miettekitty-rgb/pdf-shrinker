import Foundation
import PDFKit
import CoreGraphics
import ImageIO

public struct ShrinkResult {
    public let outputURL: URL
    public let originalBytes: Int64
    public let outputBytes: Int64
    public let pageCount: Int
    public let method: String
    public let dpi: Int?
    public let jpegQuality: Int?

    public var ratio: Double {
        guard originalBytes > 0 else { return 1 }
        return Double(outputBytes) / Double(originalBytes)
    }
}

public enum ShrinkError: LocalizedError {
    case unreadable(String)
    case locked(String)
    case emptyPDF
    case cannotWrite(String)
    case targetNotMet(original: Int64, smallest: Int64, target: Int64)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let name):
            return "无法读取 PDF：\(name)"
        case .locked(let name):
            return "PDF 已加密，需要先解除密码：\(name)"
        case .emptyPDF:
            return "PDF 没有任何页面"
        case .cannotWrite(let message):
            return "写入失败：\(message)"
        case .targetNotMet(let original, let smallest, let target):
            return "已使用最低质量档位，仍无法压到目标大小（原文件 \(formatBytes(original))，最小 \(formatBytes(smallest))，目标 \(formatBytes(target))）"
        }
    }
}

public func formatBytes(_ bytes: Int64) -> String {
    let value = Double(bytes)
    if bytes >= 1_048_576 {
        return String(format: "%.2f MB", value / 1_048_576)
    }
    if bytes >= 1024 {
        return String(format: "%.1f KB", value / 1024)
    }
    return "\(bytes) B"
}

public enum PDFShrinkCore {
    private struct RasterCandidate {
        let dpi: CGFloat
        let quality: CGFloat
    }

    // 从高到低依次尝试：第一个满足目标大小的档位就是画质最好的结果。
    private static let rasterCandidates: [RasterCandidate] = [
        .init(dpi: 300, quality: 0.90),
        .init(dpi: 250, quality: 0.86),
        .init(dpi: 210, quality: 0.82),
        .init(dpi: 180, quality: 0.79),
        .init(dpi: 160, quality: 0.76),
        .init(dpi: 144, quality: 0.74),
        .init(dpi: 128, quality: 0.72),
        .init(dpi: 114, quality: 0.70),
        .init(dpi: 100, quality: 0.68),
        .init(dpi: 88,  quality: 0.65),
        .init(dpi: 76,  quality: 0.62),
        .init(dpi: 64,  quality: 0.58),
        .init(dpi: 54,  quality: 0.54),
        .init(dpi: 44,  quality: 0.50),
        .init(dpi: 36,  quality: 0.46),
        .init(dpi: 28,  quality: 0.42)
    ]

    /// 将 input 压缩到 targetBytes 以内并写入 output。
    /// 先尝试保留文字/矢量的 PDFKit 图片优化；不够小再逐档栅格化。
    public static func compress(
        input: URL,
        output: URL,
        targetBytes: Int64,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> ShrinkResult {
        guard targetBytes > 0 else {
            throw ShrinkError.targetNotMet(original: fileSize(input), smallest: 0, target: targetBytes)
        }
        let originalBytes = fileSize(input)
        guard originalBytes > 0 else {
            throw ShrinkError.unreadable(input.lastPathComponent)
        }

        try ensureParentDirectory(for: output)

        // 无论是否需要压缩，都先确认输入是有效且未锁定的 PDF。
        guard let document = CGPDFDocument(input as CFURL), document.numberOfPages > 0 else {
            throw ShrinkError.unreadable(input.lastPathComponent)
        }
        if document.isEncrypted && !document.isUnlocked {
            throw ShrinkError.locked(input.lastPathComponent)
        }
        let pageCount = document.numberOfPages

        if originalBytes <= targetBytes {
            if input.standardizedFileURL != output.standardizedFileURL {
                try copyReplacing(input, with: output)
            }
            progress?(1.0, "文件已经小于目标大小，无需压缩")
            return ShrinkResult(
                outputURL: output,
                originalBytes: originalBytes,
                outputBytes: originalBytes,
                pageCount: pageCount,
                method: "无需压缩",
                dpi: nil,
                jpegQuality: nil
            )
        }

        // 第一阶段：保留文字与矢量，仅优化内嵌图片并做对象压缩。
        progress?(0.02, "正在优化图片与字体（保留文字）…")
        if let smart = try optimizePreservingText(input: input, tempDirectory: output.deletingLastPathComponent()) {
            if smart.bytes <= targetBytes {
                try moveReplacing(smart.url, to: output)
                progress?(1.0, "完成")
                return ShrinkResult(
                    outputURL: output,
                    originalBytes: originalBytes,
                    outputBytes: smart.bytes,
                    pageCount: smart.pageCount,
                    method: "保留文字优化",
                    dpi: nil,
                    jpegQuality: nil
                )
            }
            try? FileManager.default.removeItem(at: smart.url)
        }

        // 第二阶段：逐档栅格化为 JPEG 并写入轻量 PDF。
        // 用二分查找定位“满足目标大小的最高画质档位”，通常只需 4 轮左右。
        var low = 0
        var high = rasterCandidates.count - 1
        var best: (candidate: RasterCandidate, url: URL, bytes: Int64)?
        var passNumber = 0
        var smallestBytes = Int64.max

        while low <= high {
            let middle = (low + high) / 2
            let candidate = rasterCandidates[middle]
            let dpi = Int(candidate.dpi.rounded())
            let qualityPercent = Int((candidate.quality * 100).rounded())
            passNumber += 1
            let start = 0.06 + min(Double(passNumber - 1) / 5.0, 0.88) * 0.88
            let end = 0.06 + min(Double(passNumber) / 5.0, 0.94) * 0.88

            progress?(start, "正在压缩：\(dpi) DPI / JPEG \(qualityPercent)%")

            let tempURL = output.deletingLastPathComponent()
                .appendingPathComponent(".pdfshrink-\(UUID().uuidString).pdf")

            do {
                try rasterize(
                    document: document,
                    to: tempURL,
                    dpi: candidate.dpi,
                    quality: candidate.quality,
                    pageCount: pageCount
                ) { pageFraction in
                    let value = start + (end - start) * pageFraction
                    progress?(value, "正在压缩：第 \(Int((pageFraction * Double(pageCount)).rounded(.up))) / \(pageCount) 页 · \(dpi) DPI")
                }
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                if let old = best { try? FileManager.default.removeItem(at: old.url) }
                throw error
            }

            let bytes = fileSize(tempURL)
            if bytes > 0, bytes <= targetBytes {
                if let old = best { try? FileManager.default.removeItem(at: old.url) }
                best = (candidate, tempURL, bytes)
                high = middle - 1
            } else {
                if bytes > 0 { smallestBytes = min(smallestBytes, bytes) }
                try? FileManager.default.removeItem(at: tempURL)
                low = middle + 1
            }
        }

        if let best {
            do {
                try moveReplacing(best.url, to: output)
            } catch {
                try? FileManager.default.removeItem(at: best.url)
                throw error
            }
            progress?(1.0, "完成")
            let dpi = Int(best.candidate.dpi.rounded())
            let qualityPercent = Int((best.candidate.quality * 100).rounded())
            return ShrinkResult(
                outputURL: output,
                originalBytes: originalBytes,
                outputBytes: best.bytes,
                pageCount: pageCount,
                method: "画面压缩",
                dpi: dpi,
                jpegQuality: qualityPercent
            )
        }

        throw ShrinkError.targetNotMet(
            original: originalBytes,
            smallest: smallestBytes == Int64.max ? originalBytes : smallestBytes,
            target: targetBytes
        )
    }

    // MARK: - 第一阶段：PDFKit 优化

    private static func optimizePreservingText(
        input: URL,
        tempDirectory: URL
    ) throws -> (url: URL, bytes: Int64, pageCount: Int)? {
        guard let document = PDFDocument(url: input) else {
            throw ShrinkError.unreadable(input.lastPathComponent)
        }
        if document.isLocked {
            throw ShrinkError.locked(input.lastPathComponent)
        }
        guard document.pageCount > 0 else { throw ShrinkError.emptyPDF }

        let tempURL = tempDirectory
            .appendingPathComponent(".pdfshrink-smart-\(UUID().uuidString).pdf")
        let options: [PDFDocumentWriteOption: Any] = [
            .saveImagesAsJPEGOption: true,
            .optimizeImagesForScreenOption: true
        ]
        guard document.write(to: tempURL, withOptions: options) else {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
        let bytes = fileSize(tempURL)
        guard bytes > 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
        return (tempURL, bytes, document.pageCount)
    }

    // MARK: - 第二阶段：CoreGraphics 栅格化 + 手写轻量 PDF

    private static func rasterize(
        document: CGPDFDocument,
        to url: URL,
        dpi: CGFloat,
        quality: CGFloat,
        pageCount: Int,
        progress: ((Double) -> Void)?
    ) throws {
        var output = Data()
        output.reserveCapacity(1_048_576)

        // 对象编号：1 Catalog，2 Pages，之后每页 3 个对象（图片、内容流、页面）。
        let totalObjects = 2 + pageCount * 3
        var offsets = [Int](repeating: 0, count: totalObjects + 1)

        func appendASCII(_ string: String) {
            output.append(string.data(using: .ascii) ?? Data())
        }

        func appendObject(_ id: Int, body: Data) {
            offsets[id] = output.count
            appendASCII("\(id) 0 obj\n")
            output.append(body)
            appendASCII("\nendobj\n")
        }

        func appendObject(_ id: Int, ascii: String) {
            appendObject(id, body: ascii.data(using: .ascii) ?? Data())
        }

        appendASCII("%PDF-1.4\n")
        output.append(Data([0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A]))

        appendObject(1, ascii: "<< /Type /Catalog /Pages 2 0 R >>")

        let kids = (0..<pageCount)
            .map { "\(5 + $0 * 3) 0 R" }
            .joined(separator: " ")
        appendObject(2, ascii: "<< /Type /Pages /Kids [\(kids)] /Count \(pageCount) >>")

        for index in 0..<pageCount {
            guard let page = document.page(at: index + 1) else {
                throw ShrinkError.unreadable("第 \(index + 1) 页")
            }

            let pageBox = effectiveBox(for: page)
            let rotation = normalizedRotation(page.rotationAngle)
            let quarterTurn = (rotation == 90 || rotation == 270)

            // 有些由图片生成的 PDF 把像素值直接当作点（如 2480×3508 pt），
            // 物理尺寸会大得离谱。超过 A3 量级时按比例归一到 A4 长边 842 pt。
            let normalized = normalizedPageSize(width: pageBox.width, height: pageBox.height)
            let outputWidth = quarterTurn ? normalized.height : normalized.width
            let outputHeight = quarterTurn ? normalized.width : normalized.height

            let scale = dpi / 72.0
            let pixelWidth = max(1, Int((outputWidth * scale).rounded(.up)))
            let pixelHeight = max(1, Int((outputHeight * scale).rounded(.up)))

            guard let jpeg = renderJPEG(
                page: page,
                pageBox: pageBox,
                rotation: rotation,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                quality: quality
            ) else {
                throw ShrinkError.cannotWrite("第 \(index + 1) 页渲染失败")
            }

            let imageID = 3 + index * 3
            let contentID = imageID + 1
            let pageID = imageID + 2

            var imageBody = Data()
            appendString(
                "<< /Type /XObject /Subtype /Image /Width \(pixelWidth) /Height \(pixelHeight) " +
                "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length \(jpeg.count) >>\nstream\n",
                to: &imageBody
            )
            imageBody.append(jpeg)
            appendString("\nendstream", to: &imageBody)
            appendObject(imageID, body: imageBody)

            let w = pdfNumber(outputWidth)
            let h = pdfNumber(outputHeight)
            let content = "q \(w) 0 0 \(h) 0 0 cm /Im0 Do Q"
            let contentBody = Data(
                "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8
            )
            appendObject(contentID, body: contentBody)

            let pageDict =
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 \(w) \(h)] " +
                "/Resources << /XObject << /Im0 \(imageID) 0 R >> >> /Contents \(contentID) 0 R >>"
            appendObject(pageID, ascii: pageDict)

            progress?(Double(index + 1) / Double(pageCount))
        }

        let xrefOffset = output.count
        appendASCII("xref\n0 \(totalObjects + 1)\n")
        appendASCII("0000000000 65535 f \n")
        for id in 1...totalObjects {
            appendASCII(String(format: "%010d 00000 n \n", offsets[id]))
        }
        appendASCII(
            "trailer\n<< /Size \(totalObjects + 1) /Root 1 0 R >>\n" +
            "startxref\n\(xrefOffset)\n%%EOF\n"
        )

        do {
            try output.write(to: url, options: .atomic)
        } catch {
            throw ShrinkError.cannotWrite(error.localizedDescription)
        }

        // 校验生成文件可被系统 PDF 引擎正常打开。
        guard let check = CGPDFDocument(url as CFURL), check.numberOfPages == pageCount else {
            throw ShrinkError.cannotWrite("生成的 PDF 校验失败")
        }
    }

    private static func renderJPEG(
        page: CGPDFPage,
        pageBox: CGRect,
        rotation: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        quality: CGFloat
    ) -> Data? {
        autoreleasepool { () -> Data? in
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            guard let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return nil }

            let destination = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(destination)
            context.interpolationQuality = .high
            context.setShouldAntialias(true)

            let quarterTurn = (rotation == 90 || rotation == 270)
            let sourceWidth = quarterTurn ? pixelHeight : pixelWidth
            let sourceHeight = quarterTurn ? pixelWidth : pixelHeight

            // CGContextDrawPDFPage 不自动应用 /Rotate。先把未旋转页面画到临时画布，
            // 再在外层按 /Rotate 的角度顺时针转正，避免 getDrawingTransform 在旋转页面上算错缩放。
            if rotation != 0 {
                context.translateBy(x: CGFloat(pixelWidth) / 2, y: CGFloat(pixelHeight) / 2)
                context.rotate(by: -CGFloat(rotation) * .pi / 180)
                context.translateBy(x: -CGFloat(sourceWidth) / 2, y: -CGFloat(sourceHeight) / 2)
            }

            // 直接把未旋转页面框映射到 sourceRect；CGContextDrawPDFPage 不会自动应用 /Rotate。
            let scaleX = CGFloat(sourceWidth) / pageBox.width
            let scaleY = CGFloat(sourceHeight) / pageBox.height
            let transform = CGAffineTransform(
                a: scaleX, b: 0, c: 0, d: scaleY,
                tx: -pageBox.minX * scaleX,
                ty: -pageBox.minY * scaleY
            )
            context.concatenate(transform)
            context.drawPDFPage(page)

            guard let image = context.makeImage() else { return nil }
            let data = NSMutableData()
            guard let destinationRef = CGImageDestinationCreateWithData(
                data as CFMutableData,
                "public.jpeg" as CFString,
                1,
                nil
            ) else { return nil }

            let properties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: quality
            ]
            CGImageDestinationAddImage(destinationRef, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destinationRef) else { return nil }
            return data as Data
        }
    }

    private static func effectiveBox(for page: CGPDFPage) -> CGRect {
        let crop = page.getBoxRect(.cropBox)
        if crop.width > 1, crop.height > 1 {
            return crop
        }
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

    private static func pdfNumber(_ value: CGFloat) -> String {
        String(format: "%.3f", Double(value))
    }

    private static func appendString(_ string: String, to data: inout Data) {
        data.append(string.data(using: .ascii) ?? Data())
    }

    // MARK: - 文件操作

    private static func fileSize(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return 0 }
        return Int64(size)
    }

    private static func ensureParentDirectory(for url: URL) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ShrinkError.cannotWrite(error.localizedDescription)
        }
    }

    private static func copyReplacing(_ source: URL, with destination: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            throw ShrinkError.cannotWrite(error.localizedDescription)
        }
    }

    private static func moveReplacing(_ source: URL, to destination: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            throw ShrinkError.cannotWrite(error.localizedDescription)
        }
    }
}
