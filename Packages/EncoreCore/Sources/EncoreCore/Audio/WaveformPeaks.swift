import Accelerate
import Foundation

/// One column of a drawn waveform.
public struct PeakBucket: Sendable, Equatable, Hashable, Codable {
    public var min: Float
    public var max: Float
    public var rms: Float
    public init(min: Float, max: Float, rms: Float) { self.min = min; self.max = max; self.rms = rms }
    public static let zero = PeakBucket(min: 0, max: 0, rms: 0)
}

/// Min/max/RMS summary of audio at a fixed base resolution. Compute it once (from a buffer, or streamed from a
/// file of any length), then call `buckets(count:in:)` for each zoom level — that's cheap (O(base buckets in range)).
public struct WaveformPeaks: Sendable, Equatable, Codable {
    /// Sample rate of the analyzed audio.
    public var sampleRate: Double
    /// Source samples per base bucket.
    public var samplesPerBucket: Int
    public var mins: [Float]
    public var maxs: [Float]
    public var rms: [Float]
    /// Duration of the whole source. While a file is still being analyzed this is larger than `coveredDuration`.
    public var duration: TimeInterval

    public var count: Int { mins.count }
    public var bucketDuration: TimeInterval { Double(samplesPerBucket) / sampleRate }
    public var coveredDuration: TimeInterval { min(duration, Double(count) * bucketDuration) }
    public var isComplete: Bool { coveredDuration >= duration - bucketDuration }

    /// Gain that makes the loudest peak fill the drawing height (capped, so near-silence stays flat).
    public func displayGain() -> Float {
        guard count > 0 else { return 1 }
        var hi: Float = 0, lo: Float = 0
        vDSP_maxv(maxs, 1, &hi, vDSP_Length(count))
        vDSP_minv(mins, 1, &lo, vDSP_Length(count))
        let peak = max(hi, -lo)
        guard peak > 0.0005 else { return 1 }
        return min(8, 0.92 / peak)
    }

    public init(sampleRate: Double, samplesPerBucket: Int, mins: [Float] = [], maxs: [Float] = [], rms: [Float] = [],
                duration: TimeInterval) {
        self.sampleRate = sampleRate; self.samplesPerBucket = samplesPerBucket
        self.mins = mins; self.maxs = maxs; self.rms = rms; self.duration = duration
    }

    public subscript(index: Int) -> PeakBucket { PeakBucket(min: mins[index], max: maxs[index], rms: rms[index]) }

    /// Peaks of an in-memory buffer. `samplesPerBucket` defaults to ~5 ms of audio.
    public init(buffer: AudioBuffer, samplesPerBucket: Int? = nil) {
        let spb = Swift.max(1, samplesPerBucket ?? Int((buffer.sampleRate * 0.005).rounded()))
        let expected = (buffer.samples.count + spb - 1) / spb
        var acc = PeakAccumulator(samplesPerBucket: spb, expectedBuckets: expected)
        buffer.samples.withUnsafeBufferPointer { acc.add($0) }
        acc.flush()
        self.init(sampleRate: buffer.sampleRate, samplesPerBucket: spb, mins: acc.mins, maxs: acc.maxs, rms: acc.rms,
                  duration: buffer.duration)
    }

    /// Streams a media file of any length (memory stays bounded by the peaks themselves: ~200 buckets/s).
    /// `onUpdate` receives growing partial results a few times a second, for progressive drawing.
    /// Honors task cancellation.
    public static func compute(fileAt url: URL, bucketsPerSecond: Double = 200,
                               onUpdate: (@Sendable (WaveformPeaks) -> Void)? = nil) async throws -> WaveformPeaks {
        try await compute(fileAt: url, bucketsPerSecond: bucketsPerSecond, onInfo: nil, onUpdate: onUpdate)
    }

    /// Streams a media file of any length, also reporting `MediaInfo` via `onInfo` as soon as the file opens
    /// so callers don't need a separate `AudioReader.probe` pass.
    public static func compute(fileAt url: URL, bucketsPerSecond: Double = 200,
                               onInfo: (@Sendable (MediaInfo) -> Void)?,
                               onUpdate: (@Sendable (WaveformPeaks) -> Void)? = nil) async throws -> WaveformPeaks {
        let reader = try await AudioFileReader(url: url)
        onInfo?(reader.info)
        let rate = reader.outputSampleRate
        let spb = Swift.max(1, Int((rate / bucketsPerSecond).rounded()))
        let expected = reader.expectedFrameCount.map { ($0 + spb - 1) / spb } ?? 0
        var acc = PeakAccumulator(samplesPerBucket: spb, expectedBuckets: expected)
        let total = reader.info.duration
        var lastUpdate = Date()
        while let chunk = try reader.next() {
            try Task.checkCancellation()
            chunk.withUnsafeBufferPointer { acc.add($0) }
            if let onUpdate, Date().timeIntervalSince(lastUpdate) > 0.2 {
                lastUpdate = Date()
                onUpdate(WaveformPeaks(sampleRate: rate, samplesPerBucket: spb, mins: acc.mins, maxs: acc.maxs,
                                       rms: acc.rms, duration: total))
            }
        }
        acc.flush()
        let covered = Double(acc.mins.count * spb) / rate
        // Trust the decoded length over the header's when they disagree.
        let result = WaveformPeaks(sampleRate: rate, samplesPerBucket: spb, mins: acc.mins, maxs: acc.maxs, rms: acc.rms,
                                   duration: abs(covered - total) > Double(spb) / rate ? covered : total)
        onUpdate?(result)
        return result
    }

    /// `count` display buckets spanning `range` (seconds; the whole duration by default). Each output bucket
    /// combines the base buckets it covers; when zoomed in past the base resolution, buckets repeat.
    public func buckets(count outCount: Int, in range: ClosedRange<TimeInterval>? = nil) -> [PeakBucket] {
        guard outCount > 0 else { return [] }
        let r = range ?? 0...duration
        let span = r.upperBound - r.lowerBound
        guard span > 0, bucketDuration > 0, count > 0 else { return Array(repeating: .zero, count: outCount) }
        var out = [PeakBucket]()
        out.reserveCapacity(outCount)
        let startBucket = r.lowerBound / bucketDuration
        let perOut = span / bucketDuration / Double(outCount)
        let totalBuckets = count
        mins.withUnsafeBufferPointer { minsBuf in
            maxs.withUnsafeBufferPointer { maxsBuf in
                rms.withUnsafeBufferPointer { rmsBuf in
                    let minP = minsBuf.baseAddress!
                    let maxP = maxsBuf.baseAddress!
                    let rmsP = rmsBuf.baseAddress!
                    for b in 0..<outCount {
                        let lo = Int((startBucket + Double(b) * perOut).rounded(.down))
                        var hi = Int((startBucket + Double(b + 1) * perOut).rounded(.down))
                        hi = Swift.max(hi, lo + 1)
                        let a = Swift.max(0, lo), z = Swift.min(totalBuckets, hi)
                        let len = z - a
                        if len <= 0 {
                            out.append(.zero)
                        } else if len == 1 {
                            out.append(PeakBucket(min: minP[a], max: maxP[a], rms: rmsP[a]))
                        } else if len <= 8 {
                            var mn = minP[a], mx = maxP[a]
                            var sq = rmsP[a] * rmsP[a]
                            for k in (a + 1)..<z {
                                let vMin = minP[k], vMax = maxP[k], vRms = rmsP[k]
                                if vMin < mn { mn = vMin }
                                if vMax > mx { mx = vMax }
                                sq += vRms * vRms
                            }
                            out.append(PeakBucket(min: mn, max: mx, rms: (sq / Float(len)).squareRoot()))
                        } else {
                            var mn: Float = 0, mx: Float = 0, sq: Float = 0
                            let vLen = vDSP_Length(len)
                            vDSP_minv(minP + a, 1, &mn, vLen)
                            vDSP_maxv(maxP + a, 1, &mx, vLen)
                            vDSP_measqv(rmsP + a, 1, &sq, vLen)
                            out.append(PeakBucket(min: mn, max: mx, rms: sq.squareRoot()))
                        }
                    }
                }
            }
        }
        return out
    }
}

/// Accumulates min/max/sum-of-squares into fixed-size buckets across chunk boundaries.
struct PeakAccumulator {
    let samplesPerBucket: Int
    var mins: [Float] = [], maxs: [Float] = [], rms: [Float] = []
    private var curMin: Float = .infinity, curMax: Float = -.infinity, curSq: Float = 0, curCount = 0

    init(samplesPerBucket: Int, expectedBuckets: Int = 0) {
        self.samplesPerBucket = samplesPerBucket
        if expectedBuckets > 0 {
            mins.reserveCapacity(expectedBuckets)
            maxs.reserveCapacity(expectedBuckets)
            rms.reserveCapacity(expectedBuckets)
        }
    }

    mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        guard let base = samples.baseAddress else { return }
        var i = 0
        let n = samples.count
        let spb = samplesPerBucket
        let invSpb = 1.0 / Float(spb)
        // Finish any partial bucket carried from the previous chunk.
        if curCount > 0 {
            let take = Swift.min(spb - curCount, n)
            var mn: Float = 0, mx: Float = 0, sq: Float = 0
            let vTake = vDSP_Length(take)
            vDSP_minv(base, 1, &mn, vTake)
            vDSP_maxv(base, 1, &mx, vTake)
            vDSP_svesq(base, 1, &sq, vTake)
            curMin = Swift.min(curMin, mn); curMax = Swift.max(curMax, mx); curSq += sq; curCount += take
            i = take
            if curCount == spb { emit() }
        }
        // Fast path: full buckets directly into output arrays without branch checks.
        let vSpb = vDSP_Length(spb)
        while i + spb <= n {
            var mn: Float = 0, mx: Float = 0, sq: Float = 0
            let p = base + i
            vDSP_minv(p, 1, &mn, vSpb)
            vDSP_maxv(p, 1, &mx, vSpb)
            vDSP_svesq(p, 1, &sq, vSpb)
            mins.append(mn)
            maxs.append(mx)
            rms.append((sq * invSpb).squareRoot())
            i += spb
        }
        // Carry any trailing remainder into the next chunk.
        if i < n {
            let take = n - i
            var mn: Float = 0, mx: Float = 0, sq: Float = 0
            let vTake = vDSP_Length(take)
            let p = base + i
            vDSP_minv(p, 1, &mn, vTake)
            vDSP_maxv(p, 1, &mx, vTake)
            vDSP_svesq(p, 1, &sq, vTake)
            curMin = mn; curMax = mx; curSq = sq; curCount = take
        }
    }

    mutating func flush() { if curCount > 0 { emit() } }

    private mutating func emit() {
        mins.append(curMin); maxs.append(curMax); rms.append((curSq / Float(curCount)).squareRoot())
        curMin = .infinity; curMax = -.infinity; curSq = 0; curCount = 0
    }
}
