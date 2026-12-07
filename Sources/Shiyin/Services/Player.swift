import AVFoundation
import Observation

/// 播放录音、时间点跳播（R4.2、R5.3）
@MainActor
@Observable
final class Player {
    private(set) var currentTime: Double = 0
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
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                self.isPlaying = player.rate > 0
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
        currentTime = 0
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
        if self.anchor != anchor { self.anchor = anchor }
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if play {
            player.play()
            onPlay?()
        }
        isPlaying = player.rate > 0 || play
    }
}
