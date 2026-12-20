import AppKit
import UniformTypeIdentifiers

final class DropView: NSView {
    var onFile: ((URL) -> Void)?
    var onChoose: (() -> Void)?
    var displayTitle = "把 PDF 拖到这里\n或点击选择文件"
    var isEnabled = true {
        didSet { needsDisplay = true }
    }

    private var isHighlighted = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let rect = bounds.insetBy(dx: 2, dy: 2)
        let fill = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
        let fillColor: NSColor
        if !isEnabled {
            fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45)
        } else if isHighlighted {
            fillColor = NSColor.controlAccentColor.withAlphaComponent(0.14)
        } else {
            fillColor = NSColor.controlBackgroundColor
        }
        fillColor.setFill()
        fill.fill()

        let stroke = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
        stroke.lineWidth = isHighlighted ? 2.2 : 1.5
        stroke.setLineDash([7, 5], count: 2, phase: 0)
        (isHighlighted ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        stroke.stroke()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 6

        let color: NSColor = isEnabled ? .labelColor : .tertiaryLabelColor
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
        let text = displayTitle as NSString
        let textSize = text.size(withAttributes: attributes)
        let textRect = NSRect(
            x: 16,
            y: (bounds.height - textSize.height) / 2,
            width: bounds.width - 32,
            height: textSize.height
        )
        text.draw(in: textRect, withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        if isEnabled { onChoose?() }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isEnabled, pdfURL(from: sender.draggingPasteboard) != nil else { return [] }
        isHighlighted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isHighlighted = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        isHighlighted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isHighlighted = false
        guard isEnabled, let url = pdfURL(from: sender.draggingPasteboard) else { return false }
        onFile?(url)
        return true
    }

    private func pdfURL(from pasteboard: NSPasteboard) -> URL? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        return objects.first { $0.pathExtension.lowercased() == "pdf" }
    }
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var modeControl: NSSegmentedControl!
    private var dropView: DropView!
    private var targetLabel: NSTextField!
    private var targetField: NSTextField!
    private var unitLabel: NSTextField!
    private var hintLabel: NSTextField!
    private var actionButton: NSButton!
    private var progressBar: NSProgressIndicator!
    private var statusLabel: NSTextField!
    private var revealButton: NSButton!

    private var selectedURL: URL?
    private var resultURL: URL?
    private var isWorking = false

    private var isWordMode: Bool {
        modeControl.selectedSegment == 1
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let pdf = urls.first(where: { $0.pathExtension.lowercased() == "pdf" }) {
            window?.makeKeyAndOrderFront(nil)
            selectFile(pdf)
        }
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(
            withTitle: "退出 PDF 压缩工具",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        NSApp.mainMenu = mainMenu
    }

    private func buildWindow() {
        let width: CGFloat = 560
        let height: CGFloat = 486
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PDF 压缩工具"
        window.isReleasedWhenClosed = false
        window.center()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        window.contentView = content

        let titleLabel = NSTextField(labelWithString: "PDF 压缩工具")
        titleLabel.font = .systemFont(ofSize: 24, weight: .bold)
        titleLabel.frame = NSRect(x: 24, y: 430, width: 240, height: 34)
        content.addSubview(titleLabel)

        modeControl = NSSegmentedControl(
            labels: ["压缩 PDF", "PDF 转 Word"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(modeChanged)
        )
        modeControl.frame = NSRect(x: 272, y: 434, width: 264, height: 28)
        modeControl.selectedSegment = 0
        modeControl.setWidth(116, forSegment: 0)
        modeControl.setWidth(144, forSegment: 1)
        content.addSubview(modeControl)

        let subtitleLabel = NSTextField(labelWithString: "压缩 PDF 到指定大小，或转成保持原排版的 Word")
        subtitleLabel.font = .systemFont(ofSize: 13)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.frame = NSRect(x: 24, y: 402, width: 510, height: 20)
        content.addSubview(subtitleLabel)

        dropView = DropView(frame: NSRect(x: 24, y: 216, width: 512, height: 172))
        dropView.onChoose = { [weak self] in self?.chooseFile() }
        dropView.onFile = { [weak self] url in self?.selectFile(url) }
        content.addSubview(dropView)

        targetLabel = NSTextField(labelWithString: "目标大小")
        targetLabel.font = .systemFont(ofSize: 14, weight: .medium)
        targetLabel.frame = NSRect(x: 24, y: 170, width: 78, height: 24)
        content.addSubview(targetLabel)

        targetField = NSTextField(frame: NSRect(x: 106, y: 167, width: 86, height: 28))
        targetField.stringValue = "20"
        targetField.alignment = .right
        targetField.font = .monospacedDigitSystemFont(ofSize: 16, weight: .medium)
        targetField.placeholderString = "20"
        content.addSubview(targetField)

        unitLabel = NSTextField(labelWithString: "MB")
        unitLabel.font = .systemFont(ofSize: 14, weight: .medium)
        unitLabel.frame = NSRect(x: 198, y: 170, width: 32, height: 24)
        content.addSubview(unitLabel)

        hintLabel = NSTextField(labelWithString: "例如 100 MB 压到 20 MB 以内，就填 20")
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.frame = NSRect(x: 236, y: 170, width: 300, height: 22)
        content.addSubview(hintLabel)

        actionButton = NSButton(title: "选择 PDF 并压缩", target: self, action: #selector(actionButtonClicked))
        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .large
        actionButton.font = .systemFont(ofSize: 14, weight: .medium)
        actionButton.frame = NSRect(x: 24, y: 112, width: 190, height: 38)
        actionButton.keyEquivalent = "\r"
        content.addSubview(actionButton)

        progressBar = NSProgressIndicator(frame: NSRect(x: 232, y: 124, width: 304, height: 14))
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0
        content.addSubview(progressBar)

        statusLabel = NSTextField(labelWithString: "等待选择 PDF 文件")
        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.frame = NSRect(x: 24, y: 76, width: 512, height: 22)
        content.addSubview(statusLabel)

        revealButton = NSButton(title: "在访达中显示", target: self, action: #selector(revealOutput))
        revealButton.bezelStyle = .rounded
        revealButton.frame = NSRect(x: 24, y: 24, width: 150, height: 32)
        revealButton.isHidden = true
        content.addSubview(revealButton)

        window.makeKeyAndOrderFront(nil)
    }

    @objc private func modeChanged() {
        guard !isWorking else { return }
        resetForMode()
    }

    private func resetForMode() {
        selectedURL = nil
        resultURL = nil
        progressBar.doubleValue = 0
        revealButton.isHidden = true
        let word = isWordMode
        targetLabel.isHidden = word
        targetField.isHidden = word
        unitLabel.isHidden = word
        hintLabel.isHidden = word
        dropView.displayTitle = word
            ? "把 PDF 拖到这里\n转成保持排版的 Word"
            : "把 PDF 拖到这里\n或点击选择文件"
        dropView.needsDisplay = true
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = word ? "等待选择 PDF 文件（PDF 转 Word）" : "等待选择 PDF 文件"
        statusLabel.toolTip = nil
        actionButton.title = word ? "选择 PDF 并转 Word" : "选择 PDF 并压缩"
    }

    @objc private func actionButtonClicked() {
        if selectedURL == nil || resultURL != nil {
            chooseFile()
        } else {
            startCurrentAction()
        }
    }

    private func startCurrentAction() {
        if isWordMode {
            startWordConversion()
        } else {
            startCompression()
        }
    }

    @objc private func chooseFile() {
        guard !isWorking else { return }
        let panel = NSOpenPanel()
        panel.title = isWordMode ? "选择要转成 Word 的 PDF" : "选择要压缩的 PDF"
        panel.prompt = "选择"
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.selectFile(url)
        }
    }

    private func selectFile(_ url: URL) {
        guard !isWorking else { return }
        let standardized = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            showError("找不到文件：\(standardized.lastPathComponent)")
            return
        }
        selectedURL = standardized
        resultURL = nil
        let bytes = fileSize(standardized)
        let note: String
        if isWordMode {
            note = "将转换为保持排版的 Word（.docx）"
        } else {
            let currentTarget = parsedTargetBytes() ?? 0
            if bytes > 0, currentTarget > 0, bytes <= currentTarget {
                note = "当前文件已小于目标，可直接压缩或调小目标"
            } else {
                note = "点击按钮开始压缩"
            }
        }
        dropView.displayTitle = "\(standardized.lastPathComponent)\n\(formatBytes(bytes)) · \(note)"
        dropView.needsDisplay = true
        statusLabel.stringValue = "已选择：\(standardized.lastPathComponent)"
        statusLabel.textColor = .secondaryLabelColor
        progressBar.doubleValue = 0
        revealButton.isHidden = true
        startCurrentAction()
    }

    @objc private func startCompression() {
        guard !isWorking, let input = selectedURL else {
            chooseFile()
            return
        }
        guard let targetMB = parseTargetMB(targetField.stringValue), targetMB > 0 else {
            showError("请输入大于 0 的目标大小，例如 20")
            return
        }
        let targetBytes = Int64((targetMB * 1_048_576.0).rounded())
        let output = uniqueOutputURL(for: input, suffix: "compressed", fileExtension: "pdf")

        isWorking = true
        dropView.isEnabled = false
        modeControl.isEnabled = false
        actionButton.isEnabled = false
        targetField.isEnabled = false
        revealButton.isHidden = true
        progressBar.doubleValue = 0
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = "准备压缩…"
        actionButton.title = "正在压缩…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try PDFShrinkCore.compress(
                    input: input,
                    output: output,
                    targetBytes: targetBytes
                ) { fraction, message in
                    DispatchQueue.main.async {
                        guard let self, self.isWorking else { return }
                        self.progressBar.doubleValue = fraction
                        self.statusLabel.stringValue = message
                    }
                }
                DispatchQueue.main.async { self?.finishSuccess(result) }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async { self?.finishFailure(message) }
            }
        }
    }

    @objc private func startWordConversion() {
        guard !isWorking, let input = selectedURL else {
            chooseFile()
            return
        }
        let output = uniqueOutputURL(for: input, suffix: "", fileExtension: "docx")

        isWorking = true
        dropView.isEnabled = false
        modeControl.isEnabled = false
        actionButton.isEnabled = false
        targetField.isEnabled = false
        revealButton.isHidden = true
        progressBar.doubleValue = 0
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = "准备转换…"
        actionButton.title = "正在转换为 Word…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try PDFToWord.convert(
                    input: input,
                    output: output,
                    dpi: 180
                ) { fraction, message in
                    DispatchQueue.main.async {
                        guard let self, self.isWorking else { return }
                        self.progressBar.doubleValue = fraction
                        self.statusLabel.stringValue = message
                    }
                }
                DispatchQueue.main.async { self?.finishWordSuccess(result) }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async { self?.finishFailure(message) }
            }
        }
    }

    private func finishWordSuccess(_ result: PDFWordResult) {
        isWorking = false
        resultURL = result.outputURL
        progressBar.doubleValue = 1
        dropView.isEnabled = true
        modeControl.isEnabled = true
        targetField.isEnabled = true
        actionButton.isEnabled = true
        actionButton.title = "选择其他 PDF"
        revealButton.isHidden = false

        statusLabel.textColor = .labelColor
        statusLabel.stringValue = "完成：PDF → Word · \(result.pageCount) 页 · \(result.textLineCount) 行可编辑文字 · \(formatBytes(result.outputBytes))"
        statusLabel.toolTip = "输出文件：\(result.outputURL.path)"
    }

    private func finishSuccess(_ result: ShrinkResult) {
        isWorking = false
        resultURL = result.outputURL
        progressBar.doubleValue = 1
        dropView.isEnabled = true
        modeControl.isEnabled = true
        targetField.isEnabled = true
        actionButton.isEnabled = true
        actionButton.title = "选择其他 PDF"
        revealButton.isHidden = false

        let percent = String(format: "%.1f", result.ratio * 100)
        let detail: String
        if let dpi = result.dpi, let quality = result.jpegQuality {
            detail = "\(dpi) DPI · JPEG \(quality)%"
        } else {
            detail = result.method
        }
        statusLabel.textColor = .labelColor
        statusLabel.stringValue = "完成：\(formatBytes(result.originalBytes)) → \(formatBytes(result.outputBytes))（\(percent)%）· \(detail)"
        statusLabel.toolTip = "输出文件：\(result.outputURL.path)"
    }

    private func finishFailure(_ message: String) {
        isWorking = false
        dropView.isEnabled = true
        modeControl.isEnabled = true
        targetField.isEnabled = !isWordMode
        actionButton.isEnabled = true
        actionButton.title = isWordMode ? "重试转换" : "重新压缩"
        showError(message)
    }

    private func showError(_ message: String) {
        statusLabel.textColor = .systemRed
        statusLabel.stringValue = message
        statusLabel.toolTip = message
        NSSound.beep()
    }

    @objc private func revealOutput() {
        guard let url = resultURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func parseTargetMB(_ raw: String) -> Double? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        for suffix in ["MB", "M", "兆"] {
            if value.hasSuffix(suffix) {
                value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        guard let number = Double(value), number > 0, number.isFinite else { return nil }
        return number
    }

    private func parsedTargetBytes() -> Int64? {
        guard let mb = parseTargetMB(targetField.stringValue), mb > 0 else { return nil }
        return Int64((mb * 1_048_576.0).rounded())
    }

    private func fileSize(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return 0 }
        return Int64(size)
    }

    private func uniqueOutputURL(for input: URL, suffix: String, fileExtension: String) -> URL {
        let directory = input.deletingLastPathComponent()
        let stem = input.deletingPathExtension().lastPathComponent
        let baseName = suffix.isEmpty
            ? "\(stem).\(fileExtension)"
            : "\(stem)-\(suffix).\(fileExtension)"
        var candidate = directory.appendingPathComponent(baseName)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = suffix.isEmpty
                ? "\(stem)-\(counter).\(fileExtension)"
                : "\(stem)-\(suffix)-\(counter).\(fileExtension)"
            candidate = directory.appendingPathComponent(name)
            counter += 1
        }
        return candidate
    }
}
