import AVFoundation
import Combine
import Observation

/// 播放录音、时间点跳播（R4.2、R5.3）
@MainActor
@Observable
final class Player {
    /// 播放的位置（秒）：播放时每 0.1 秒变一次，不让 SwiftUI 观察（GitHub #62、design §21.12）：SwiftUI 里任何一个 view 变了，
    /// 整个窗口都要重新排版，长逐字稿、记录卷起来会卡。要跟着动的画面订阅 `time`、算出来的值变了才改状态，或用 AppKit 自己画（`PlaybackClock`、时间轴的播放头）
    @ObservationIgnored let time = CurrentValueSubject<Double, Never>(0)
    /// 换过几次位置（seek）：逐字稿跟随分得出「跳过去」和主线程卡一下时的时间差（GitHub #68）
    @ObservationIgnored private(set) var seeks = 0
    var currentTime: Double { time.value }
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    private(set) var isLoaded = false
    /// 倍速（R8.2）
    private(set) var rate: Float = 1
    /// 从哪一条记录的时间点开始播的（design §101.2、R127.3）：那一条的时间点用强调色；其他地方跳转就清掉
    private(set) var anchor: String?

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var loadedURL: URL?
    /// 雙聲道的錄音混在一起播（design §49、R73）：音軌讀到、裝好混音後才是 true
    @ObservationIgnored private(set) var isMixing = false
    /// 开始播放时（本机只留最近的录音从最后一次用到算，design §127）
    @ObservationIgnored var onPlay: (() -> Void)?

    /// mixChannels：「麥克風＋電腦聲音」的錄音（左右聲道是不同的音源），兩個聲道混在一起播
    func load(_ url: URL, mixChannels: Bool = false) {
        guard url != loadedURL else { return }
        unload()
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain   // 变速时人声不变调
        let player = AVPlayer(playerItem: item)
        player.defaultRate = rate
        self.player = player
        loadedURL = url
        isLoaded = true
        if mixChannels {
            Task {
                guard let mix = await ChannelMix.audioMix(for: item.asset), self.player?.currentItem === item else { return }
                item.audioMix = mix
                isMixing = true
            }
        }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                self.setTime(time.seconds.isFinite ? time.seconds : 0)
                // 值变了才设（R160.13）：@Observable 设一样的值也会让读它的画面（播放列）重算
                let playing = player.rate > 0
                if self.isPlaying != playing { self.isPlaying = playing }
            }
        }
        Task {
            if let seconds = try? await player.currentItem?.asset.load(.duration).seconds, seconds.isFinite {
                self.duration = seconds
            }
        }
    }

    func unload() {
        if let observer { player?.removeTimeObserver(observer) }
        player?.pause()
        player = nil
        observer = nil
        loadedURL = nil
        isMixing = false
        setTime(0)
        duration = 0
        isPlaying = false
        isLoaded = false
        anchor = nil
    }

    #if DEBUG
    /// shiyinctl playvolume：AVPlayer 的音量在混音的 tap 之後，設 0 時照樣混音、聽不到（design §49.3）
    func setVolume(_ value: Float) {
        player?.volume = value
    }
    #endif

    func setRate(_ value: Float) {
        rate = value
        player?.defaultRate = value
        if let player, player.rate > 0 { player.rate = value }
    }

    func toggle() {
        guard let player else { return }
        if player.rate > 0 {
            player.pause()
        } else {
            if duration > 0 && currentTime >= duration - 0.2 { seek(to: 0, play: false) }
            player.play()
            onPlay?()
        }
        isPlaying = player.rate > 0
    }

    func seek(to seconds: Double, play: Bool = true, anchor: String? = nil) {
        guard let player else { return }
        seeks += 1
        if self.anchor != anchor { self.anchor = anchor }
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if play {
            player.play()
            onPlay?()
        }
        isPlaying = player.rate > 0 || play
        // 最后才送出新的位置：订阅的地方（逐字稿跟随）收到时已经是播放中
        setTime(target)
    }

    private func setTime(_ value: Double) {
        if time.value != value { time.send(value) }
    }
}
