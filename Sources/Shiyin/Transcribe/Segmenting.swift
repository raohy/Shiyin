import Accelerate
import Foundation

/// 内置识别的段落切细（design-ios §8.1、D88）：内置识别常常不加句号，依句子切不开，一段 15～40 秒、跨过换人。
/// 正式转录在换人的地方切开（要说话者识别的结果），还是太长的在最安静的地方切开；实时逐字稿只切太长的。
/// 内置识别的字的时间是连着的（停顿算在字里面），所以停顿用录音的音量找。文字不变，只改切法
enum Segmenting {
    /// 超过这么长就切
    static let maxSeconds = 8.0
    /// 切出来的每一块至少这么长
    static let minPart = 2.0
    /// 说话者识别在换人处常常抖一下：连续同一人不到这么久的，并进旁边比较长的那串
    static let minTurnRun = 1.0

    /// 每 10 毫秒的音量（dB）
    struct Loudness {
        static let hop = Int(AudioDecoder.sampleRate / 100)
        private(set) var db: [Float] = []
        /// 不满 10 毫秒的尾巴，等下一批声音
        private var pending: [Float] = []

        init() {}
        init(samples: [Float]) { append(samples) }

        /// 接着加 16 kHz 单声道的声音（实时逐字稿一批一批送进来）
        mutating func append(_ samples: [Float]) {
            var input = samples
            if !pending.isEmpty {
                input = pending + samples
                pending = []
            }
            let frames = input.count / Self.hop
            db.reserveCapacity(db.count + frames)
            input.withUnsafeBufferPointer { buffer in
                for i in 0..<frames {
                    var meanSquare: Float = 0
                    vDSP_measqv(buffer.baseAddress! + i * Self.hop, 1, &meanSquare, vDSP_Length(Self.hop))
                    db.append(10 * log10(meanSquare + 1e-18))
                }
            }
            pending = Array(input[(frames * Self.hop)...])
        }

        /// from…to 秒之间，0.15 秒平均音量最低的地方（秒）
        func quietest(from: Double, to: Double) -> Double? {
            let half = 7
            let first = max(0, Int(from * 100)), last = min(db.count - 1, Int(to * 100))
            guard last > first else { return nil }
            var best: (frame: Int, average: Float)?
            // 以每一格为中心、前后各 7 格的平均（边界只算有的格数）
            for frame in first...last {
                let lo = max(0, frame - half), hi = min(db.count - 1, frame + half)
                var sum: Float = 0
                for k in lo...hi { sum += db[k] }
                let average = sum / Float(hi - lo + 1)
                if best == nil || average < best!.average { best = (frame, average) }
            }
            return best.map { (Double($0.frame) + 0.5) / 100 }
        }
    }

    // MARK: 太长的在最安静的地方切开

    /// 超过 maxSeconds 的段落从前面往后切：每次在接下来 maxSeconds 内（切出的两边都至少 minPart）最安静的地方、
    /// 最近的字的分界切开。前面切好的不会因为后面多了字而改变，还没定稿、一直变长的实时逐字稿也能用。没有每个字的时间就不切
    static func splitLong(_ segments: [TranscribedSegment], loudness: Loudness) -> [TranscribedSegment] {
        segments.flatMap { segment -> [TranscribedSegment] in
            guard segment.words.count > 1, segment.end - segment.start > maxSeconds else { return [segment] }
            return lines(segment.words, loudness: loudness).map { piece(of: $0, from: segment) }
        }
    }

    private static func lines(_ words: [TranscribedWord], loudness: Loudness) -> [ArraySlice<TranscribedWord>] {
        var result: [ArraySlice<TranscribedWord>] = []
        var first = 0
        let end = words[words.count - 1].end
        while first < words.count - 1 {
            let start = words[first].start
            guard end - start > maxSeconds else { break }
            let allowed = (first + 1..<words.count).filter { words[$0].start - start >= minPart && end - words[$0].start >= minPart }
            guard let next = allowed.first else { break }
            let limit = min(start + maxSeconds, end - minPart)
            let window = allowed.filter { words[$0].start <= limit }
            let cut: Int
            if window.isEmpty {
                cut = next   // 接下来 maxSeconds 内没有分界（很长的一个字）：在下一个分界切
            } else {
                let quiet = loudness.quietest(from: start + minPart, to: limit) ?? limit
                cut = window.min { abs(words[$0].start - quiet) < abs(words[$1].start - quiet) }!
            }
            result.append(words[first..<cut])
            first = cut
        }
        result.append(words[first...])
        return result
    }

    // MARK: 换人的地方切开

    /// 每个字依时间标上说话者识别的结果，在换人的地方切开；连续同一人不到 minTurnRun 的并进旁边比较长的那串
    static func splitAtTurns(_ segments: [TranscribedSegment], turns: [Diarizer.Turn]) -> [TranscribedSegment] {
        guard !turns.isEmpty else { return segments }
        return segments.flatMap { segment -> [TranscribedSegment] in
            let words = segment.words
            guard words.count > 1 else { return [segment] }
            let nearby = turns.filter { $0.end > segment.start && $0.start < segment.end }
            var runs: [(speaker: Int?, range: Range<Int>)] = []
            for (i, word) in words.enumerated() {
                let speaker = speaker(of: word, nearby.isEmpty ? turns : nearby)
                if let last = runs.last, last.speaker == speaker {
                    runs[runs.count - 1].range = last.range.lowerBound..<(i + 1)
                } else {
                    runs.append((speaker, i..<(i + 1)))
                }
            }
            func duration(_ run: (speaker: Int?, range: Range<Int>)) -> Double {
                words[run.range.upperBound - 1].end - words[run.range.lowerBound].start
            }
            while runs.count > 1 {
                let k = runs.indices.min { duration(runs[$0]) < duration(runs[$1]) }!
                guard duration(runs[k]) < minTurnRun else { break }
                let j = k == 0 ? 1 : k == runs.count - 1 ? k - 1 : duration(runs[k - 1]) >= duration(runs[k + 1]) ? k - 1 : k + 1
                let (lo, hi) = (min(j, k), max(j, k))
                runs.replaceSubrange(lo...hi, with: [(runs[j].speaker, runs[lo].range.lowerBound..<runs[hi].range.upperBound)])
                // 并完后跟前后同一人的接起来
                var merged: [(speaker: Int?, range: Range<Int>)] = []
                for run in runs {
                    if let last = merged.last, last.speaker == run.speaker {
                        merged[merged.count - 1].range = last.range.lowerBound..<run.range.upperBound
                    } else {
                        merged.append(run)
                    }
                }
                runs = merged
            }
            guard runs.count > 1 else { return [segment] }
            return runs.map { piece(of: words[$0.range], from: segment) }
        }
    }

    /// 这个字是谁说的：重叠最多的人；没有重叠时用中点最近的（同 Diarizer.assign）
    private static func speaker(of word: TranscribedWord, _ turns: [Diarizer.Turn]) -> Int? {
        let (start, end) = (word.start, max(word.end, word.start + 0.01))
        var overlap: [Int: Double] = [:]
        for turn in turns where turn.end > start && turn.start < end {
            overlap[turn.speaker, default: 0] += min(turn.end, end) - max(turn.start, start)
        }
        if let best = overlap.max(by: { $0.value < $1.value }) { return best.key }
        let middle = (start + end) / 2
        return turns.min(by: { abs(($0.start + $0.end) / 2 - middle) < abs(($1.start + $1.end) / 2 - middle) })?.speaker
    }

    private static func piece(of words: ArraySlice<TranscribedWord>, from segment: TranscribedSegment) -> TranscribedSegment {
        TranscribedSegment(start: words.first!.start, end: words.last!.end,
                           text: words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines),
                           lowConfidence: segment.lowConfidence, words: Array(words))
    }
}
