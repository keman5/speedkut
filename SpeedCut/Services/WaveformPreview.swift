import Foundation
import Combine

/// A dedicated cursor lets a seek bypass the sequential PCM writer without
/// changing the playback decoder or publishing gaps as playable audio.
private actor WaveformSegmentReader {
    private let url: URL
    private var decoder: OpaquePointer?
    private var opened = false

    init(url: URL) { self.url = url }
    deinit { SCClose(decoder) }

    func read(_ range: Range<Int>, bins: Int, samples: Int, pcm: PCMStreamContext?) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        let first = range.lowerBound * samples / bins
        let end = range.upperBound * samples / bins
        if let pcm, end <= pcm.validSampleCount {
            return withExtendedLifetime(pcm) {
                MediaEngine.waveformPeaks(samples: pcm.mapped.samples, firstSample: 0,
                                          totalSamples: samples, bins: bins, range: range)
            }
        }
        if !opened {
            opened = true
            decoder = SCOpen(url.path, true, nil)
        }
        guard let decoder, !Task.isCancelled, end > first else { return nil }
        var audio = [Float](repeating: 0, count: end - first)
        guard SCReadMonoAudio(decoder, Int64(first), Int32(audio.count), &audio) else { return nil }
        return audio.withUnsafeBufferPointer {
            MediaEngine.waveformPeaks(samples: $0, firstSample: first, totalSamples: samples,
                                      bins: bins, range: range)
        }
    }
}

/// Only the timeline observes preview changes. The editor's complete waveform
/// is reserved for the final analysis, including silence detection.
@MainActor
final class WaveformPreview: ObservableObject {
    private let bins: Int
    private let samples: Int
    let binsPerSecond: Double
    let segmentSize: Int
    private var reader: WaveformSegmentReader?
    private var worker: Task<Void, Never>?
    private var queue = [Int]()
    private var visible = Set<Int>()
    private var maximum: Float = 0.001
    @Published private(set) var segments = [Int: [Float]]()
    var gain: Float { 0.95 / maximum }
    weak var pcm: PCMStreamContext?

    init(url: URL, duration: Double) {
        bins = MediaEngine.waveformBins(duration: duration)
        samples = Int(ceil(duration * 48_000))
        binsPerSecond = Double(bins) / duration
        segmentSize = max(1, Int((binsPerSecond * 4).rounded()))
        reader = WaveformSegmentReader(url: url)
    }

    deinit { worker?.cancel() }

    func finish() {
        worker?.cancel()
        worker = nil
        reader = nil
        pcm = nil
        queue.removeAll()
        visible.removeAll()
        if !segments.isEmpty { segments.removeAll() }
    }

    func index(at time: Double) -> Int {
        min(bins - 1, max(0, Int(time * binsPerSecond))) / segmentSize
    }

    func request(clips: [ClipSegment], center: Double, width: Double) {
        guard reader != nil else { return }
        // Include one second of runway on either side of the visible timeline.
        let radius = width / 2 + 1
        var distances = [Int: Double]()
        var start = 0.0
        for clip in clips {
            if start > center + radius { break }
            let end = start + clip.duration
            defer { start = end }
            let left = max(start, center - radius)
            let right = min(end, center + radius)
            guard left < right else { continue }
            let first = index(at: clip.srcStart + left - start)
            let last = index(at: (clip.srcStart + right - start).nextDown)
            guard first <= last else { continue }
            for key in first...last {
                let a = max(left, start + Double(key * segmentSize) / binsPerSecond - clip.srcStart)
                let b = min(right, start + Double((key + 1) * segmentSize) / binsPerSecond - clip.srcStart)
                let distance = center >= a && center < b ? 0 : max(0.001, a - center, center - b)
                distances[key] = min(distances[key] ?? .infinity, distance)
            }
        }
        visible = Set(distances.keys)
        // Replace obsolete requests on every jump. At most one read is in flight.
        queue = distances.filter { segments[$0.key] == nil }
            .sorted { $0.value > $1.value }.map(\.key)
        guard worker == nil, !queue.isEmpty, let reader else { return }
        let bins = self.bins, size = segmentSize, samples = self.samples
        worker = Task(priority: .userInitiated) { [weak self] in
            // Allow a warm cache or an already running writer to satisfy the request.
            try? await Task.sleep(for: .milliseconds(30))
            while !Task.isCancelled, let key = self?.queue.popLast() {
                guard self?.segments[key] == nil else { continue }
                let range = (key * size)..<min((key + 1) * size, bins)
                let values = await reader.read(range, bins: bins, samples: samples, pcm: self?.pcm)
                guard let self, !Task.isCancelled else { return }
                guard let values, self.visible.contains(key) else { continue }
                if self.segments.count >= 96 && self.segments.count > self.visible.count {
                    self.segments = self.segments.filter { self.visible.contains($0.key) }
                }
                self.maximum = max(self.maximum, values.max() ?? 0)
                self.segments[key] = values
            }
            self?.worker = nil
        }
    }
}
