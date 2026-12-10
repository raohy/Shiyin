import Foundation

/// 下载一个文件到指定的位置，回报进度（更新的 DMG design §12、从网址导入的 yt-dlp 和直接链接 design §131）：
/// 自己的 URLSession 加 delegate 才拿得到进度（同 ModelStore）。取消调用的 Task 就取消下载
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Response {
        var status: Int
        /// Content-Type 的类型部分（小写、没有参数）
        var mimeType: String?
    }

    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Response, Error>?
    /// 结果比 continuation 早到（还没开始就被取消时，取消的回呼可能先来）：先放着
    private var pending: Result<Response, Error>?
    private var response = Response(status: 0)
    private var moveError: Error?

    init(destination: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func run(_ url: URL) async throws -> Response {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        // 先建好下载的 task，取消只取消它：取消时把 session 作废的话，还没开始就被取消的 Task 会在作废的 session 上
        // 建 task，Foundation 丢 Objective-C 例外、整个 app 当掉
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let early = lock.withLock { () -> Result<Response, Error>? in
                    if let pending { return pending }
                    self.continuation = continuation
                    return nil
                }
                if let early { continuation.resume(with: early) } else if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, max(0, totalBytesExpectedToWrite))
    }

    /// 暂存档在这个方法回传后就会被删掉，要在这里搬走
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let http = downloadTask.response as? HTTPURLResponse
        let result = Response(status: http?.statusCode ?? 0, mimeType: http?.mimeType?.lowercased())
        let error: Error?
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            error = nil
        } catch let e { error = e }
        lock.withLock { response = result; moveError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result) = lock.withLock { () -> (CheckedContinuation<Response, Error>?, Result<Response, Error>) in
            let result: Result<Response, Error> = (error ?? moveError).map { .failure($0) } ?? .success(response)
            defer { self.continuation = nil }
            if self.continuation == nil { pending = result }
            return (self.continuation, result)
        }
        continuation?.resume(with: result)
    }
}
