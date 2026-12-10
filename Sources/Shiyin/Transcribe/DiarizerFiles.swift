import FluidAudio
import Foundation

/// 说话者识别模型从镜像下载（design §132.3、R157.2）。FluidAudio 自己下载时用下载来源给的文件清单和哈希，
/// 走镜像时不能当验证；它的主机设置又是全域的。所以来源是镜像时拾音照内置的清单（manifest，固定版本）自己下载、
/// 逐档比对大小和 SHA-256，全部对了才写 FluidAudio 的版本标记、放进模型文件夹。FluidAudio 看到版本标记和文件都在就不连网
enum DiarizerFiles {
    struct File: Sendable {
        let path: String
        let size: Int64
        let sha256: String
    }

    enum Failure: LocalizedError {
        case mismatch(String)
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .mismatch: String(localized: "下载的模型档验证失败（SHA-256 不符），请重新下载")
            case .http(let code): String(localized: "下载失败：服务器回传 HTTP \(code)，请稍后再试")
            }
        }
    }

    /// FluidAudio 的版本标记（ModelCache 的 revisionMarkerName）
    static let revisionMarker = ".fluidaudio-revision"

    /// FluidAudio 放这个 repo 的文件夹：models/fluidaudio/speaker-diarization（fluidaudio 同 Diarizer.modelsDirectory）
    static var directory: URL {
        Paths.modelsDir.appendingPathComponent("fluidaudio", isDirectory: true).appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
    }

    /// 文件齐了：版本标记对、每个档都在而且大小对（放进来之前验过 SHA-256，这里不重算）
    static func isComplete(at folder: URL = directory, manifest: [File] = manifest, revision: String = revision) -> Bool {
        let marker = (try? String(contentsOf: folder.appendingPathComponent(revisionMarker), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard marker == revision else { return false }
        return manifest.allSatisfy { file in
            let size = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(file.path).path))?[.size] as? Int64
            return size == file.size
        }
    }

    /// 来源是镜像而且文件不齐时下载（`Diarizer.prepare` 和评估用的 prepareModels 前调用）；来源是官方时照旧交给 FluidAudio
    static func ensure() async throws {
        let source = AppSettings.modelSource
        guard source == .hfMirror, !isComplete() else { return }
        try await Downloads.shared.run(source: source)
    }

    /// 同时只下载一份：设置页的下载和转录时的说话者识别可能同时要
    private actor Downloads {
        static let shared = Downloads()
        private var running: Task<Void, Error>?

        func run(source: ModelSource) async throws {
            if let running { return try await running.value }
            // 在外面检查时还不齐、等到这里时前一个下载已经放好了：不要再下载一次、换掉别人正在加载的文件夹（code review）
            if DiarizerFiles.isComplete() { return }
            let task = Task { try await DiarizerFiles.download(source: source) }
            running = task
            defer { running = nil }
            try await task.value
        }
    }

    /// 逐档下载到暂存文件夹、比对大小和 SHA-256，全部对了写版本标记、整个换掉目标文件夹；有一个不对就删掉暂存、抛错，目标不动
    static func download(source: ModelSource, to target: URL = directory, manifest: [File] = manifest, revision: String = revision,
                         repo: String = Repo.diarizer.remotePath, session: URLSession = .shared) async throws {
        let fm = FileManager.default
        try Paths.ensureDirectories()
        let staging = Paths.tmpDir.appendingPathComponent("diarizer-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        log.info("model download started: diarizer source=\(source.rawValue, privacy: .public)")
        for file in manifest {
            try Task.checkCancellation()
            guard let official = URL(string: "\(ModelSource.officialPrefix)\(repo)/resolve/\(revision)/\(file.path)") else {
                throw Failure.mismatch(file.path)
            }
            let (downloaded, response) = try await session.download(from: source.url(official))
            defer { try? fm.removeItem(at: downloaded) }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 200
            guard code == 200 else { throw Failure.http(code) }
            let destination = staging.appendingPathComponent(file.path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: downloaded, to: destination)
        }
        try install(staging, to: target, manifest: manifest, revision: revision)
        log.info("model installed: diarizer source=\(source.rawValue, privacy: .public)")
    }

    /// 验证暂存文件夹里的每个档（大小、SHA-256），写版本标记，换掉目标文件夹。验证不过就抛错，目标不动
    static func install(_ staging: URL, to target: URL, manifest: [File] = manifest, revision: String = revision) throws {
        let fm = FileManager.default
        for file in manifest {
            let url = staging.appendingPathComponent(file.path)
            let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int64
            guard size == file.size, (try? ModelStore.sha256(url)) == file.sha256 else {
                log.error("diarizer file mismatch: \(file.path, privacy: .public)")
                throw Failure.mismatch(file.path)
            }
        }
        try Data(revision.utf8).write(to: staging.appendingPathComponent(revisionMarker))
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: staging, to: target)
    }
}
