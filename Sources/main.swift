import Foundation
import Darwin

struct CLIOptions {
    var targetMB: Double = 20
    var output: String?
    var outDir: String?
    var force = false
    var quiet = false
    var toWord = false
    var dpi: Double = 180
    var inputs: [String] = []
}

let usage = """
PDF 压缩工具 — 压缩 PDF，或把 PDF 转成保持排版的 Word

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

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("错误：\(message)\n".utf8))
    exit(2)
}

func parseTarget(_ raw: String) -> Double? {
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

func parseArguments() -> CLIOptions {
    var options = CLIOptions()
    let args = Array(CommandLine.arguments.dropFirst())
    var index = 0

    func nextValue(_ flag: String) -> String {
        index += 1
        guard index < args.count else { fail("\(flag) 后面需要参数") }
        return args[index]
    }

    while index < args.count {
        let arg = args[index]
        switch arg {
        case "-h", "--help":
            print(usage)
            exit(0)
        case "-t", "--target":
            let raw = nextValue(arg)
            guard let target = parseTarget(raw) else { fail("无效的目标大小：\(raw)") }
            options.targetMB = target
        case "-o", "--output":
            options.output = nextValue(arg)
        case "-d", "--out-dir":
            options.outDir = nextValue(arg)
        case "-w", "--to-word":
            options.toWord = true
        case "--dpi":
            let raw = nextValue(arg)
            guard let dpi = Double(raw), dpi >= 72, dpi <= 300 else {
                fail("无效的 DPI：\(raw)（可用范围 72–300）")
            }
            options.dpi = dpi
        case "-f", "--force":
            options.force = true
        case "-q", "--quiet":
            options.quiet = true
        default:
            if arg.hasPrefix("--target=") {
                let raw = String(arg.dropFirst("--target=".count))
                guard let target = parseTarget(raw) else { fail("无效的目标大小：\(raw)") }
                options.targetMB = target
            } else if arg.hasPrefix("--output=") {
                options.output = String(arg.dropFirst("--output=".count))
            } else if arg.hasPrefix("--out-dir=") {
                options.outDir = String(arg.dropFirst("--out-dir=".count))
            } else if arg.hasPrefix("--dpi=") {
                let raw = String(arg.dropFirst("--dpi=".count))
                guard let dpi = Double(raw), dpi >= 72, dpi <= 300 else {
                    fail("无效的 DPI：\(raw)（可用范围 72–300）")
                }
                options.dpi = dpi
            } else if arg.hasPrefix("-") {
                fail("未知选项：\(arg)\n\n\(usage)")
            } else {
                options.inputs.append(arg)
            }
        }
        index += 1
    }

    if options.inputs.isEmpty {
        fail("请至少提供一个 PDF 文件\n\n\(usage)")
    }
    if options.output != nil && options.inputs.count > 1 {
        fail("-o / --output 只能用于单个输入文件")
    }
    return options
}

func uniqueDestination(
    for input: URL,
    baseDirectory: URL,
    force: Bool,
    suffix: String,
    fileExtension: String
) -> URL {
    let stem = input.deletingPathExtension().lastPathComponent
    let baseName = suffix.isEmpty ? "\(stem).\(fileExtension)" : "\(stem)-\(suffix).\(fileExtension)"
    let candidate = baseDirectory.appendingPathComponent(baseName)
    if force || !FileManager.default.fileExists(atPath: candidate.path) {
        return candidate
    }
    var counter = 2
    while true {
        let name = suffix.isEmpty
            ? "\(stem)-\(counter).\(fileExtension)"
            : "\(stem)-\(suffix)-\(counter).\(fileExtension)"
        let next = baseDirectory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: next.path) {
            return next
        }
        counter += 1
    }
}

let options = parseArguments()
let targetBytes = Int64((options.targetMB * 1_048_576.0).rounded())
let isTTY = isatty(STDOUT_FILENO) != 0
var hadFailure = false
var successCount = 0

for rawInput in options.inputs {
    let inputURL = URL(fileURLWithPath: rawInput).standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: inputURL.path, isDirectory: &isDirectory) else {
        FileHandle.standardError.write(Data("错误：找不到文件 \(rawInput)\n".utf8))
        hadFailure = true
        continue
    }
    if isDirectory.boolValue {
        FileHandle.standardError.write(Data("错误：输入是文件夹，请指定 PDF 文件：\(rawInput)\n".utf8))
        hadFailure = true
        continue
    }

    let outputURL: URL
    if let explicit = options.output {
        outputURL = URL(fileURLWithPath: explicit).standardizedFileURL
    } else {
        let directory: URL
        if let outDir = options.outDir {
            directory = URL(fileURLWithPath: outDir).standardizedFileURL
        } else {
            directory = inputURL.deletingLastPathComponent()
        }
        if options.toWord {
            outputURL = uniqueDestination(
                for: inputURL,
                baseDirectory: directory,
                force: options.force,
                suffix: "",
                fileExtension: "docx"
            )
        } else {
            outputURL = uniqueDestination(
                for: inputURL,
                baseDirectory: directory,
                force: options.force,
                suffix: "compressed",
                fileExtension: "pdf"
            )
        }
    }

    if !options.quiet {
        print("输入：\(inputURL.path)")
        if options.toWord {
            print("模式：PDF → Word（保持排版）")
        } else {
            print("目标：≤ \(formatBytes(targetBytes))")
        }
    }

    var lastLine = ""
    let progress: ((Double, String) -> Void)? = options.quiet ? nil : { _, message in
        if isTTY {
            let line = String(message.prefix(78))
            if line != lastLine {
                let padded = line.padding(toLength: 78, withPad: " ", startingAt: 0)
                print("\r\(padded)", terminator: "")
                fflush(stdout)
                lastLine = line
            }
        } else if message != lastLine, message.hasPrefix("正在压缩：") || message.hasPrefix("正在转换：") || message.contains("完成") {
            print(message)
            fflush(stdout)
            lastLine = message
        }
    }

    do {
        if options.toWord {
            let result = try PDFToWord.convert(
                input: inputURL,
                output: outputURL,
                dpi: CGFloat(options.dpi),
                progress: progress
            )
            if !options.quiet, isTTY, !lastLine.isEmpty {
                print("\r" + String(repeating: " ", count: 78) + "\r", terminator: "")
            }
            if !options.quiet { print("") }

            print("完成：\(result.outputURL.path)")
            print("  PDF → Word · \(result.pageCount) 页 · \(result.textLineCount) 行可编辑文字 · 背景图 \(result.imagePageCount) 页 · 输出 \(formatBytes(result.outputBytes))")
        } else {
            let result = try PDFShrinkCore.compress(
                input: inputURL,
                output: outputURL,
                targetBytes: targetBytes,
                progress: progress
            )
            if !options.quiet, isTTY, !lastLine.isEmpty {
                print("\r" + String(repeating: " ", count: 78) + "\r", terminator: "")
            }
            if !options.quiet { print("") }

            let percent = result.ratio * 100
            let saved = result.originalBytes - result.outputBytes
            print("完成：\(result.outputURL.path)")
            print("  \(formatBytes(result.originalBytes)) → \(formatBytes(result.outputBytes))（\(String(format: "%.1f", percent))%，减少 \(formatBytes(max(0, saved)))）")
            print("  方式：\(result.method)\(result.dpi.map { " · \($0) DPI" } ?? "")\(result.jpegQuality.map { " · JPEG \($0)%" } ?? "") · \(result.pageCount) 页")
        }
        successCount += 1
    } catch {
        if !options.quiet, isTTY, !lastLine.isEmpty {
            print("\r" + String(repeating: " ", count: 78) + "\r", terminator: "")
        }
        if !options.quiet { print("") }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        FileHandle.standardError.write(Data("失败：\(inputURL.lastPathComponent)：\(message)\n".utf8))
        hadFailure = true
    }
    if !options.quiet { print("") }
}

if options.inputs.count > 1 {
    print("共处理 \(successCount) / \(options.inputs.count) 个文件")
}
exit(hadFailure ? 1 : 0)
