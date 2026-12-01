import Foundation
import ImageIO

/// 导出里的会议中的画面（design §83.6、R109.8、D189）：md 旁边文件夹里的文件名、HTML 里的位置标记、Word 档补图片
enum ScreenExport {
    /// md 旁边的图片文件名：12-34.jpg，同一个时间第二张起加 -2、-3
    static func fileNames(_ screens: [MeetingDocument]) -> [String] {
        var used = Set<String>()
        return screens.map { screen in
            let base = TimeFormat.string(screen.at ?? 0).replacingOccurrences(of: ":", with: "-")
            var name = base + ".jpg"
            var n = 2
            while used.contains(name) { name = "\(base)-\(n).jpg"; n += 1 }
            used.insert(name)
            return name
        }
    }

    /// md 的图片文件夹：「<文件名> 的画面」（跟着会议语言）
    static func folderName(for url: URL, language: MeetingLanguage) -> String {
        url.deletingPathExtension().lastPathComponent + language.text(zh: " 的画面", en: " screens", ja: " の画面")  // l10n-skip
    }

    /// 把图片复制到 md 旁边的文件夹
    static func writeFolder(_ screens: [MeetingDocument], next url: URL, language: MeetingLanguage) throws {
        guard !screens.isEmpty else { return }
        let folder = url.deletingLastPathComponent().appendingPathComponent(folderName(for: url, language: language), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (screen, name) in zip(screens, fileNames(screens)) {
            let target = folder.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: screen.fileURL, to: target)
        }
    }

    /// 取消导出时收掉 writeFolder 写的图片（R120、design §94）：只删这次的文件名，文件夹空了才删文件夹
    static func removeFolder(_ screens: [MeetingDocument], next url: URL, language: MeetingLanguage) {
        guard !screens.isEmpty else { return }
        let folder = url.deletingLastPathComponent().appendingPathComponent(folderName(for: url, language: language), isDirectory: true)
        for name in fileNames(screens) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// HTML 里图片的位置标记（一段只有这个字的段落）：简繁转换做完才换成图片，不让几 MB 的图片资料经过转换
    static func marker(_ index: Int) -> String { String(format: "SHIYINSCREEN%04d", index + 1) }

    /// PDF：标记的段落换成内嵌的图片
    static func inlineImages(_ html: String, _ screens: [MeetingDocument]) -> String {
        var out = html
        for (index, screen) in screens.enumerated() {
            // 文件不见了：拿掉那一段，不要把标记印出来
            let image = (try? Data(contentsOf: screen.fileURL)).map {
                "<p class=\"screen\"><img src=\"data:image/jpeg;base64,\($0.base64EncodedString())\" width=\"480\"></p>"
            } ?? ""
            out = out.replacingOccurrences(of: "<p class=\"screen\">\(marker(index))</p>", with: image)
        }
        return out
    }

    /// 图片的像素大小
    static func pixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }
}

/// Word 档补上图片（design §83.6、D189）：NSAttributedString 写出的 docx 不带图片（2026-11-19 试过），
/// 所以先让标记的段落照常写出来，再解开 docx、把那一段换成图片（w:drawing）、补 word/media/、关联和内容类型，重新压缩
enum DocxImages {
    struct Failure: LocalizedError {
        var reason: String
        var errorDescription: String? { reason }
    }

    /// 版面的宽度（A4 扣掉边界约 15 公分），EMU
    static let maxWidth = 5_400_000

    static func embed(_ docx: Data, markers: [String], images: [Data]) throws -> Data {
        guard !images.isEmpty else { return docx }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ShiyinDocx-\(UUID().uuidString)", isDirectory: true)
        let dir = root.appendingPathComponent("docx", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("in.docx"), output = root.appendingPathComponent("out.docx")
        try docx.write(to: source)
        try run("/usr/bin/unzip", ["-q", "-o", source.path, "-d", dir.path])

        let documentURL = dir.appendingPathComponent("word/document.xml")
        var document = try String(contentsOf: documentURL, encoding: .utf8)
        let relsURL = dir.appendingPathComponent("word/_rels/document.xml.rels")
        var rels = try String(contentsOf: relsURL, encoding: .utf8)
        let media = dir.appendingPathComponent("word/media", isDirectory: true)
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        for (index, (marker, jpeg)) in zip(markers, images).enumerated() {
            guard let at = document.range(of: marker), let start = paragraphStart(document, before: at.lowerBound),
                  let end = document.range(of: "</w:p>", range: at.upperBound..<document.endIndex)?.upperBound else { continue }
            // 文件不见了：拿掉那一段，不要把标记留在文件里
            guard let size = ScreenExport.pixelSize(jpeg) else {
                document.removeSubrange(start..<end)
                continue
            }
            let name = "screen\(index + 1).jpg", id = "rIdShiyinScreen\(index + 1)"
            try jpeg.write(to: media.appendingPathComponent(name))
            let width = min(maxWidth, size.width * 9525)
            let height = Int(Double(width) * Double(size.height) / Double(size.width))
            document.replaceSubrange(start..<end, with: drawing(id: id, number: index + 1, name: name, width: width, height: height))
            rels = rels.replacingOccurrences(of: "</Relationships>", with:
                "<Relationship Id=\"\(id)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"media/\(name)\"/></Relationships>")
        }
        try document.write(to: documentURL, atomically: true, encoding: .utf8)
        try rels.write(to: relsURL, atomically: true, encoding: .utf8)
        let typesURL = dir.appendingPathComponent("[Content_Types].xml")
        var types = try String(contentsOf: typesURL, encoding: .utf8)
        if !types.contains("Extension=\"jpg\"") {
            types = types.replacingOccurrences(of: "<Default Extension=\"xml\"", with: "<Default Extension=\"jpg\" ContentType=\"image/jpeg\"/><Default Extension=\"xml\"")
            try types.write(to: typesURL, atomically: true, encoding: .utf8)
        }
        // [Content_Types].xml 放第一个（有些读取程序要求）
        let entries = (try fm.contentsOfDirectory(atPath: dir.path)).filter { $0 != "[Content_Types].xml" }.sorted()
        try run("/usr/bin/zip", ["-X", "-q", "-r", output.path, "[Content_Types].xml"] + entries, in: dir)
        return try Data(contentsOf: output)
    }

    /// 标记所在的段落从哪里开始（<w:p> 或 <w:p ...>，不是 <w:pPr>）
    private static func paragraphStart(_ xml: String, before index: String.Index) -> String.Index? {
        var search = xml.startIndex..<index
        while let found = xml.range(of: "<w:p", options: .backwards, range: search) {
            let next = xml[found.upperBound...].first
            if next == ">" || next == " " { return found.lowerBound }
            search = xml.startIndex..<found.lowerBound
        }
        return nil
    }

    private static func drawing(id: String, number: Int, name: String, width: Int, height: Int) -> String {
        "<w:p><w:r><w:drawing><wp:inline distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\"><wp:extent cx=\"\(width)\" cy=\"\(height)\"/>"
            + "<wp:docPr id=\"\(number)\" name=\"Screen \(number)\"/>"
            + "<a:graphic xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\">"
            + "<a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/picture\">"
            + "<pic:pic xmlns:pic=\"http://schemas.openxmlformats.org/drawingml/2006/picture\">"
            + "<pic:nvPicPr><pic:cNvPr id=\"\(number)\" name=\"\(name)\"/><pic:cNvPicPr/></pic:nvPicPr>"
            + "<pic:blipFill><a:blip r:embed=\"\(id)\"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>"
            + "<pic:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"\(width)\" cy=\"\(height)\"/></a:xfrm>"
            + "<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>"
    }

    private static func run(_ tool: String, _ arguments: [String], in directory: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(reason: String(localized: "Word 档加图片失败（\((tool as NSString).lastPathComponent) 结束代码 \(process.terminationStatus)）"))
        }
    }
}
