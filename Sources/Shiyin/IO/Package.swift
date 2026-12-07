import Foundation

/// 整场会议封包 .shiyin（design §10、R7.4、R3.3）：zip 里有 manifest、会议、逐字稿、录音
enum MeetingPackage {
    static let formatVersion = 1

    struct Manifest: Codable {
        var format: Int
        var app: String
        var exportedAt: String
        var audio: String?
    }

    struct MeetingJSON: Codable {
        var title: String
        var titleLocked: Bool
        var meetingDate: String
        var participants: String
        var sourceFilename: String
        var durationSeconds: Int?
        var templateId: String
        var userNotes: String
        var channels: String
        /// 文件夹名称（R9.2）；旧封包没有这个字段。子文件夹照旧只写自己的名称（旧版看得懂）
        var folder: String?
        /// 文件夹的完整路径（名称数组，第一层到这一层；R153.8、design §128.4）；旧封包没有这个字段
        var folderPath: [String]? = nil
        /// 会议语言（design §16.3）；旧封包没有这个字段，当成中文
        var language: String?
        var notes: MeetingNotes?
        var notesBy: String?
        var speakers: [SpeakerJSON]
        var bookmarks: [BookmarkJSON]
    }

    struct SpeakerJSON: Codable { var idx: Int; var name: String }
    struct BookmarkJSON: Codable { var time: Double; var label: String }
    struct SegmentJSON: Codable { var start: Double; var end: Double; var text: String; var lowConfidence: Bool; var speaker: Int? }
    /// 参考文件（design §39.5）：documents.json 的一项，file 是封包里源文件的位置。
    /// at：会议中的画面的录音时间（design §83.6）；一般的文件没有这个键，旧版拾音读到会忽略（画面变成一般的文件）
    struct DocumentJSON: Codable { var name: String; var file: String; var kind: String; var pages: [String]; var ocr: Bool; var at: Double? }

    /// documents.json 的内容：源文件放 documents/<序号>-<文件名>，序号从 1
    static func documentEntries(_ documents: [MeetingDocument]) -> [DocumentJSON] {
        documents.enumerated().map { i, d in
            DocumentJSON(name: d.name, file: "documents/\(i + 1)-\(d.name)", kind: d.kind, pages: d.pageTexts, ocr: d.ocr, at: d.at)
        }
    }

    /// 封包里文档的位置只能是 documents/<一般的文件名>：封包可能来自别人，不能指到别的地方
    static func isSafeDocumentPath(_ file: String) -> Bool {
        let parts = file.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "documents" else { return false }
        let name = parts[1]
        return !name.isEmpty && !name.hasPrefix(".") && !name.contains("\\")
    }

    enum PackageError: LocalizedError {
        case invalid(String), tooNew(Int)
        var errorDescription: String? {
            switch self {
            case .invalid(let reason): return String(localized: "这不是有效的拾音封包：\(reason)")
            case .tooNew(let v): return String(localized: "这个封包是新版拾音导出的（格式 \(v)），请先更新拾音再导入")
            }
        }
    }

    /// progress：完成的比例（R120、design §94）：复制录音 0～10%，压缩时照写出来的大小估 10～99%；
    /// 在 Task 里跑时每一步看取消，压缩中取消就停掉 ditto、删掉写到一半的文件
    /// includeAudio：云端记录的内容封包不带录音（录音另外传，design §117）
    static func export(_ b: ExportBundle, to url: URL, includeAudio: Bool = true, progress: ((Double) -> Void)? = nil) throws {
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = b.meeting
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var audioName: String?
        if m.hasAudio && includeAudio {
            audioName = "audio.\(m.audioURL.pathExtension.lowercased())"
            try FileManager.default.copyItem(at: m.audioURL, to: dir.appendingPathComponent(audioName!))
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        try encoder.encode(Manifest(format: formatVersion, app: version, exportedAt: Clock.now(), audio: audioName))
            .write(to: dir.appendingPathComponent("manifest.json"))
        try encoder.encode(MeetingJSON(
            title: m.title, titleLocked: m.titleLocked, meetingDate: m.meetingDate, participants: m.participants,
            sourceFilename: m.sourceFilename, durationSeconds: m.durationSeconds, templateId: m.templateId,
            userNotes: m.userNotes, channels: m.channels, folder: b.folderName, folderPath: b.folderPath.isEmpty ? nil : b.folderPath,
            language: m.language, notes: b.notes, notesBy: m.notesBy,
            speakers: b.speakers.map { SpeakerJSON(idx: $0.key, name: $0.value) }.sorted { $0.idx < $1.idx },
            bookmarks: b.bookmarks.map { BookmarkJSON(time: $0.time, label: $0.label) }))
            .write(to: dir.appendingPathComponent("meeting.json"))
        try encoder.encode(b.segments.map { SegmentJSON(start: $0.start, end: $0.end, text: $0.text, lowConfidence: $0.lowConfidence, speaker: $0.speaker) })
            .write(to: dir.appendingPathComponent("transcript.json"))
        // 参考文件、会议中的画面（design §83.6）：源文件不在了的那份不放（不然导入时会被当成坏掉的封包）
        let documents = (b.documents + b.screens).filter { FileManager.default.fileExists(atPath: $0.fileURL.path) }
        if !documents.isEmpty {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("documents"), withIntermediateDirectories: true)
            let entries = documentEntries(documents)
            for (entry, document) in zip(entries, documents) {
                try FileManager.default.copyItem(at: document.fileURL, to: dir.appendingPathComponent(entry.file))
            }
            try encoder.encode(entries).write(to: dir.appendingPathComponent("documents.json"))
        }
        try Task.checkCancellation()
        progress?(0.1)
        let total = folderSize(dir)
        // 先写暂存档、成功才换掉（R120.2）：取消时存档时选了取代的原本那份照样在
        try ExportFile.replacing(url) { out in
            try ditto(["-c", "-k", "--norsrc", "--noextattr", "--noqtn", dir.path, out.path], watching: out) { written in
                progress?(0.1 + 0.89 * min(1, Double(written) / Double(max(1, total))))
            }
        }
        progress?(1)
    }

    /// folder：封包没带文件夹时放进的文件夹（目前正在看的那个）。封包带的是名字（R118）：有完整路径（folderPath）的照路径一层一层找、
    /// 没有就建（超过三层的放在第三层），只有名字的（旧封包）放第一层的同名文件夹（R153.8）。在背景执行（design §21.13）
    /// shared：从企业服务器的分享导入时，分享者和分享 id（design §99.4），跟会议一起写进去
    /// 解开、检查过的封包（导入、云端记录的套用共用）
    struct Unpacked {
        var dir: URL
        var info: MeetingJSON
        var segments: [SegmentJSON]
        var audioName: String?
        var documents: [DocumentJSON]
    }

    /// folderFromPackage：false 时不照封包里的文件夹名字建文件夹（云端记录用云端的文件夹 id，名字可能是改名前的，design §117.3）
    /// inTransaction：整场的写入包成一个交易，最后在同一个交易里叫它（云端记录记下文件夹、垃圾桶、云端的版本，design §117.3）；
    /// 中途失败、app 被结束都是整场没进来，不会留下半场会议
    static func importPackage(_ url: URL, db: AppDatabase, folder: Int64? = nil, shared: (from: String, id: String)? = nil,
                              folderFromPackage: Bool = true, inTransaction: ((Int64) throws -> Void)? = nil) throws -> Meeting {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let unpacked = try unpack(url, into: dir)
        guard let inTransaction else { return try insert(unpacked, db: db, folder: folder, shared: shared, folderFromPackage: folderFromPackage) }
        // 交易退回时数据库里什么都没有，但复制好的文件源文件要自己清
        var created: [String] = []
        do {
            return try db.transaction {
                let meeting = try insert(unpacked, db: db, folder: folder, shared: shared, folderFromPackage: folderFromPackage) { created.append($0) }
                try inTransaction(meeting.id!)
                return try db.meeting(meeting.id!) ?? meeting
            }
        } catch {
            created.forEach(db.removeDocumentFile)
            throw error
        }
    }

    /// 封包带的文件夹（R153.8、design §128.4）：有 folderPath 照路径放，只有 folder 的放第一层的同名文件夹；没有是 nil。
    /// 同名的是共用文件夹时不放进去（createOwnFolder；放进共用文件夹要经过确认，design §126.2）
    static func packageFolder(_ info: MeetingJSON, db: AppDatabase) throws -> Int64? {
        if let path = info.folderPath, let id = try db.folderId(creatingPath: path) { return id }
        guard let name = info.folder?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return try db.createOwnFolder(name)
    }

    /// 解开的封包写成新的一场。created：每放好一份文件的源文件就回报它的位置（documents 底下）
    private static func insert(_ unpacked: Unpacked, db: AppDatabase, folder: Int64?, shared: (from: String, id: String)?, folderFromPackage: Bool,
                               created: (String) -> Void = { _ in }) throws -> Meeting {
        let dir = unpacked.dir
        let (info, segments, audioName, documents) = (unpacked.info, unpacked.segments, unpacked.audioName, unpacked.documents)

        let audioExt = audioName.map { Importer.safeExtension(URL(fileURLWithPath: $0)) }

        var meeting = try db.insertMeeting(Meeting(
            title: info.title, titleLocked: info.titleLocked, meetingDate: info.meetingDate, participants: info.participants,
            sourceFilename: info.sourceFilename, durationSeconds: info.durationSeconds, notesBy: info.notesBy,
            templateId: info.templateId, userNotes: info.userNotes, source: "package", channels: info.channels,
            folderId: try (folderFromPackage ? packageFolder(info, db: db) : nil) ?? folder,
            language: info.language ?? "zh",
            sharedFrom: shared?.from, sharedId: shared?.id),
            audioExtension: audioExt)
        do {
            if let audioName {
                try FileManager.default.copyItem(at: dir.appendingPathComponent(audioName), to: meeting.audioURL)
            }
            let id = meeting.id!
            try db.saveTranscript(id, segments: segments.enumerated().map { i, s in
                // 封包是别人给的：时间先限在合理的范围（TimeFormat.sane）
                Segment(meetingId: id, seq: i, start: TimeFormat.sane(s.start), end: TimeFormat.sane(s.end), text: s.text,
                        lowConfidence: s.lowConfidence, speaker: s.speaker, kind: "final")
            }, duration: info.durationSeconds ?? 0, speakerCount: 0)
            for speaker in info.speakers { try db.renameSpeaker(id, idx: speaker.idx, name: speaker.name) }
            for bookmark in info.bookmarks { try db.addBookmark(id, time: TimeFormat.sane(bookmark.time), label: bookmark.label) }
            if let notes = info.notes { try db.saveNotes(id, notes: notes, by: info.notesBy, reason: String(localized: "导入")) }
            try db.updateUserNotes(id, info.userNotes)
            for entry in documents { created(try addDocument(entry, from: dir, to: id, db: db)) }
            meeting = try db.meeting(id) ?? meeting
        } catch {
            try? db.deleteMeeting(meeting.id!)
            // 没带录音的封包（只有文字的、云端记录的内容封包）audioFile 是空的，audioURL 就是整个录音文件夹：不能删
            if audioName != nil { try? FileManager.default.removeItem(at: meeting.audioURL) }
            throw error
        }
        return meeting
    }

    /// 解开封包、检查内容（design §20.10）：manifest、meeting、逐字稿、录音档的名字、参考文件都检查过才回传
    static func unpack(_ url: URL, into dir: URL) throws -> Unpacked {
        try ditto(["-x", "-k", url.path, dir.path])

        let decoder = JSONDecoder()
        guard let manifestData = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let manifest = try? decoder.decode(Manifest.self, from: manifestData) else { throw PackageError.invalid(String(localized: "缺少 manifest.json")) }
        guard manifest.format <= formatVersion else { throw PackageError.tooNew(manifest.format) }
        guard let meetingData = try? Data(contentsOf: dir.appendingPathComponent("meeting.json")),
              let info = try? decoder.decode(MeetingJSON.self, from: meetingData) else { throw PackageError.invalid(String(localized: "缺少 meeting.json")) }
        // transcript.json 存在却读不出来就报错，不要当成没有逐字稿（design §20.10、R18.10）
        let transcriptURL = dir.appendingPathComponent("transcript.json")
        var segments: [SegmentJSON] = []
        if FileManager.default.fileExists(atPath: transcriptURL.path) {
            guard let data = try? Data(contentsOf: transcriptURL), let decoded = try? decoder.decode([SegmentJSON].self, from: data) else {
                throw PackageError.invalid(String(localized: "transcript.json 读不出来"))
            }
            segments = decoded
        }
        // 录音档只接受封包里的一般文件：封包可能来自别人，路径或符号链接可以指到这台电脑上的任何文件
        var audioName: String?
        if let audio = manifest.audio {
            let name = (audio as NSString).lastPathComponent
            let values = try? dir.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard name == audio, !name.isEmpty, !name.hasPrefix("."), values?.isRegularFile == true, values?.isSymbolicLink != true else {
                throw PackageError.invalid(String(localized: "封包里的录音档不正确"))
            }
            audioName = name
        }
        // 参考文档（design §39.5）：先全部检查过，再创建会议
        var documents: [DocumentJSON] = []
        let documentsURL = dir.appendingPathComponent("documents.json")
        if FileManager.default.fileExists(atPath: documentsURL.path) {
            guard let data = try? Data(contentsOf: documentsURL), let decoded = try? decoder.decode([DocumentJSON].self, from: data),
                  decoded.allSatisfy({ entry in
                      let values = try? dir.appendingPathComponent(entry.file).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                      return DocumentKind(rawValue: entry.kind) != nil && isSafeDocumentPath(entry.file)
                          && values?.isRegularFile == true && values?.isSymbolicLink != true
                  })
            else { throw PackageError.invalid(String(localized: "封包里的文档不正确")) }
            documents = decoded
        }
        return Unpacked(dir: dir, info: info, segments: segments, audioName: audioName, documents: documents)
    }

    /// 封包里的一份文件或画面放进这场：写数据库、复制源文件。回传源文件的位置（documents 底下）
    private static func addDocument(_ entry: DocumentJSON, from dir: URL, to id: Int64, db: AppDatabase) throws -> String {
        if let at = entry.at {
            // 会议中的画面：照原本的时间和读出来的文字放回去
            let screen = try db.addScreen(id, at: TimeFormat.sane(at))
            let destination = Paths.documentsDir.appendingPathComponent(screen.file)
            try? FileManager.default.removeItem(at: destination)   // 同 DocumentStore.save：退回的交易留下的
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: dir.appendingPathComponent(entry.file), to: destination)
            try db.setScreenText(screen.id!, text: entry.pages.joined(separator: "\n"))
            return screen.file
        }
        return try DocumentStore.save(dir.appendingPathComponent(entry.file), name: entry.name, kind: DocumentKind(rawValue: entry.kind)!,
                                      pages: entry.pages, ocr: entry.ocr, meetingId: id, db: db).file
    }

    /// 云端记录（design §117.3）：把别台的版本套用到这台已经有的那场。会议的信息、段落、说话者的名字、重点、笔记、会议记录、
    /// 参考文件和画面换成封包的；这台才有的（说话者连到的认识的人、声纹）照旧。录音由调用的人处理。
    /// 整个是一个交易，also 在同一个交易的最后叫（记下文件夹、垃圾桶、云端的版本）：中途失败、app 被结束，数据库就是套用前的样子，下一轮重来。
    /// 文件：新的文件源文件在交易里复制（退回时清掉），旧的等交易成功才删（documents 的 id 是 AUTOINCREMENT，新的不会用到旧的 id）
    static func apply(_ url: URL, into id: Int64, db: AppDatabase, also: (() throws -> Void)? = nil) throws {
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let unpacked = try unpack(url, into: dir)   // 解压缩、检查在交易外面（慢）
        let info = unpacked.info
        var created: [String] = [], removed: [String] = []
        do {
            try db.transaction {
                guard var meeting = try db.meeting(id) else { return }
                meeting.title = info.title
                meeting.titleLocked = info.titleLocked
                meeting.meetingDate = info.meetingDate
                meeting.participants = info.participants
                meeting.sourceFilename = info.sourceFilename
                meeting.durationSeconds = info.durationSeconds
                meeting.templateId = info.templateId
                meeting.userNotes = info.userNotes
                meeting.channels = info.channels
                meeting.language = info.language ?? "zh"
                try db.updateMeeting(meeting)
                // 段落：说话者的名字、连到的人照编号保留，再换成封包的名字
                let speakerCount = max(info.speakers.map(\.idx).max() ?? 0, unpacked.segments.compactMap(\.speaker).max() ?? 0)
                try db.saveTranscript(id, segments: unpacked.segments.enumerated().map { i, s in
                    Segment(meetingId: id, seq: i, start: TimeFormat.sane(s.start), end: TimeFormat.sane(s.end), text: s.text,
                            lowConfidence: s.lowConfidence, speaker: s.speaker, kind: "final")
                }, duration: info.durationSeconds ?? 0, speakerCount: speakerCount)
                for speaker in info.speakers { try db.renameSpeaker(id, idx: speaker.idx, name: speaker.name) }
                for bookmark in try db.bookmarks(id) { try db.deleteBookmark(bookmark.id!) }
                for bookmark in info.bookmarks { try db.addBookmark(id, time: TimeFormat.sane(bookmark.time), label: bookmark.label) }
                // 会议记录一样就不存（不多一个版本记录）
                if let notes = info.notes, notes != meeting.decodedNotes {
                    try db.saveNotes(id, notes: notes, by: info.notesBy, reason: String(localized: "从其他设备同步"))
                }
                // 参考文件、画面：整份换掉（旧的只先删数据库的列）
                for document in try db.documents(id) + db.screens(id) {
                    if let gone = try db.deleteDocumentRow(document.id!) { removed.append(gone.file) }
                }
                for entry in unpacked.documents { created.append(try addDocument(entry, from: dir, to: id, db: db)) }
                try also?()
            }
        } catch {
            created.forEach(db.removeDocumentFile)
            throw error
        }
        removed.forEach(db.removeDocumentFile)
    }

    private static func ditto(_ arguments: [String], watching output: URL? = nil, written: ((Int64) -> Void)? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        if let output {
            while process.isRunning {
                if Task.isCancelled {
                    process.terminate()
                    process.waitUntilExit()
                    try? FileManager.default.removeItem(at: output)
                    throw CancellationError()
                }
                written?(Int64((try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw PackageError.invalid(String(localized: "压缩档读写失败")) }
    }

    /// 文件夹里所有文件的大小（封包的进度用）
    private static func folderSize(_ dir: URL) -> Int64 {
        let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// 导入逐字稿（srt、vtt、txt，R3.4）
enum TranscriptImporter {
    struct Parsed { var segments: [(start: Double, end: Double, text: String)] }

    static func parse(_ text: String, ext: String) -> Parsed {
        if ext == "txt" {
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return Parsed(segments: lines.map { (0, 0, $0) })
        }
        // srt／vtt：时间码行之后到空行之前是文字
        var segments: [(Double, Double, String)] = []
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
            guard let index = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let times = lines[index].components(separatedBy: "-->").map { $0.trimmingCharacters(in: .whitespaces) }
            guard times.count == 2, let start = seconds(times[0]), let end = seconds(times[1].components(separatedBy: " ")[0]) else { continue }
            let content = lines[(index + 1)...].joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if !content.isEmpty { segments.append((start, end, content)) }
        }
        return Parsed(segments: segments)
    }

    /// 00:01:02,345 或 00:01:02.345 或 01:02.345
    static func seconds(_ text: String) -> Double? {
        let parts = text.replacingOccurrences(of: ",", with: ".").split(separator: ":").map { Double($0) }
        // Double("inf")、Double("nan") 也解得出来：不是有限的数字、负的都不算时间
        guard !parts.isEmpty, parts.allSatisfy({ $0?.isFinite == true && $0! >= 0 }) else { return nil }
        return TimeFormat.sane(parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 })
    }
}
