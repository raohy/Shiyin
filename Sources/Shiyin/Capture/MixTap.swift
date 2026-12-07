import Foundation

/// 录音的单声道混音要同时送给实时逐字稿和语言检测；写档的线程调用 handler，主线程换掉接收端
final class MixTap: @unchecked Sendable {
    private let lock = NSLock()
    private var live: (([Float]) -> Void)?
    private var review: (([Float]) -> Void)?
    private var detector: LanguageDetector.Collector?

    func setLive(_ handler: (([Float]) -> Void)?) { lock.withLock { live = handler } }
    func setReview(_ handler: (([Float]) -> Void)?) { lock.withLock { review = handler } }
    func setDetector(_ collector: LanguageDetector.Collector?) { lock.withLock { detector = collector } }

    var handler: ([Float]) -> Void {
        { [weak self] samples in
            guard let self else { return }
            let (live, review, detector) = self.lock.withLock { (self.live, self.review, self.detector) }
            live?(samples)
            review?(samples)
            detector?.feed(samples)
        }
    }
}
