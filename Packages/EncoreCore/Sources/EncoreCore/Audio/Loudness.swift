import Accelerate
import Foundation

/// Loudness per ITU-R BS.1770-4 / EBU R128 for a mono signal (channel weight 1.0; a mono file is
/// measured as one channel, like ffmpeg's `ebur128` without `dualmono`).
public struct LoudnessMeasurement: Sendable, Codable, Equatable {
    /// Gated integrated loudness, LUFS. −∞ when everything is below the absolute gate (or shorter than 400 ms).
    public var integrated: Double
    /// Loudness range (EBU Tech 3342), LU.
    public var loudnessRange: Double
    /// Highest momentary (400 ms) loudness, LUFS.
    public var maxMomentary: Double
    /// Highest short-term (3 s) loudness, LUFS.
    public var maxShortTerm: Double
    /// True peak (oversampled), dBTP.
    public var truePeak: Double
    /// Sample peak, dBFS.
    public var samplePeak: Double
    public var duration: TimeInterval
}

public enum Loudness {
    /// Default true-peak ceiling for normalization, dBTP (EBU R128 / common streaming practice).
    public static let defaultTruePeakCeiling: Double = -1

    public static func measure(_ buffer: AudioBuffer) -> LoudnessMeasurement {
        let meter = LoudnessMeter(sampleRate: buffer.sampleRate)
        meter.process(buffer.samples)
        return meter.result
    }

    public static func integratedLoudness(_ buffer: AudioBuffer) -> Double {
        let meter = LoudnessMeter(sampleRate: buffer.sampleRate, measureTruePeak: false)
        meter.process(buffer.samples)
        return meter.integrated
    }

    /// True peak in dBTP.
    public static func truePeak(_ buffer: AudioBuffer) -> Double {
        let meter = TruePeakMeter(sampleRate: buffer.sampleRate)
        meter.process(buffer.samples)
        return AudioMath.decibels(Double(meter.peak))
    }

    /// Streams a file of any length through the meter.
    public static func measure(fileAt url: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> LoudnessMeasurement {
        let reader = try await AudioFileReader(url: url)
        let meter = LoudnessMeter(sampleRate: reader.outputSampleRate)
        let total = Double(max(1, reader.expectedFrameCount ?? 1))
        var done = 0
        while let chunk = try reader.next() {
            try Task.checkCancellation()
            meter.process(chunk)
            done += chunk.count
            progress?(min(1, Double(done) / total))
        }
        return meter.result
    }

    public struct NormalizationReport: Sendable, Codable, Equatable {
        public var inputLUFS: Double
        public var outputLUFS: Double
        public var outputTruePeak: Double
        /// Overall gain applied, dB.
        public var gainDB: Double
        /// Largest gain reduction the peak limiter applied, dB (0 when it wasn't needed).
        public var limiterReductionDB: Double
    }

    /// Normalizes to `targetLUFS` (integrated) without letting the true peak exceed `truePeakCeiling`.
    ///
    /// When reaching the target would push peaks over the ceiling, a look-ahead limiter shaves just those peaks.
    /// Brief transients can be limited as hard as needed; what's capped is the limiter's audible cost, measured as
    /// the loudness it takes away (`maxLimiterLossLU`). If the target would cost more than that, the gain is
    /// lowered until it doesn't, so the result lands below the target rather than sounding squashed.
    /// Silent input is returned unchanged.
    public static func normalize(_ buffer: AudioBuffer, targetLUFS: Double,
                                 truePeakCeiling: Double = defaultTruePeakCeiling,
                                 maxLimiterLossLU: Double = 1) -> (AudioBuffer, NormalizationReport) {
        let lufsMeter = LoudnessMeter(sampleRate: buffer.sampleRate, measureTruePeak: false)
        lufsMeter.process(buffer.samples)
        let inputLUFS = lufsMeter.integrated
        guard inputLUFS.isFinite, !buffer.samples.isEmpty else {
            let peak = buffer.samples.isEmpty ? -.infinity : truePeak(buffer)
            return (buffer, NormalizationReport(inputLUFS: inputLUFS, outputLUFS: inputLUFS,
                                                outputTruePeak: peak, gainDB: 0, limiterReductionDB: 0))
        }

        // Compute the true-peak envelope once on the input: FIR oversampling + abs + max is positively
        // homogeneous, so envelope(gain * x) == gain * envelope(x). Reusing it avoids recomputing the
        // oversampled filter bank on every limiter attempt.
        let (baseEnv, baseEnvPeak, inputTruePeakAmp) = TruePeakMeter.envelopeWithPeak(buffer.samples, sampleRate: buffer.sampleRate)
        let inputTruePeak = AudioMath.decibels(Double(inputTruePeakAmp))
        guard inputTruePeak.isFinite else {
            return (buffer, NormalizationReport(inputLUFS: inputLUFS, outputLUFS: inputLUFS,
                                                outputTruePeak: inputTruePeak, gainDB: 0, limiterReductionDB: 0))
        }

        // True-peak meters differ by a few hundredths of a dB (interpolation filters), so aim a little under.
        let safeCeiling = truePeakCeiling - 0.05
        let limiterCeiling = truePeakCeiling - 0.1

        var gainDB = targetLUFS - inputLUFS
        var outSamples: [Float]
        var reduction = 0.0
        var outputLUFS = inputLUFS + gainDB

        if inputTruePeak + gainDB <= safeCeiling {
            outSamples = AudioEdit.gain(buffer, decibels: gainDB).samples
        } else {
            let n = buffer.samples.count
            var workspace = PeakLimiter.Workspace(count: n, sampleRate: buffer.sampleRate)
            // Reuse two output buffers across attempts so makeup/binary-search iterations never reallocate.
            var trialBuf = [Float](unsafeUninitializedCapacity: n) { _, c in c = n }
            var bestBuf = [Float](unsafeUninitializedCapacity: n) { _, c in c = n }

            func evaluate(_ gain: Double, into dst: inout [Float]) -> (reduction: Double, lufs: Double) {
                let scale = Float(AudioMath.amplitude(decibels: gain))
                let red = PeakLimiter.limit(
                    source: buffer.samples,
                    scale: scale,
                    baseEnvelope: baseEnv,
                    baseEnvelopePeak: baseEnvPeak,
                    sampleRate: buffer.sampleRate,
                    ceilingDB: limiterCeiling,
                    into: &dst,
                    workspace: &workspace
                )
                let lufs: Double
                if red > 0 {
                    lufsMeter.reset()
                    lufsMeter.process(dst)
                    lufs = lufsMeter.integrated
                } else {
                    lufs = inputLUFS + gain
                }
                return (red, lufs)
            }
            func loss(_ gain: Double, _ lufs: Double) -> Double { inputLUFS + gain - lufs }

            var best = evaluate(gainDB, into: &bestBuf)
            if loss(gainDB, best.lufs) <= maxLimiterLossLU {
                // Make up what the limiter took, while that stays within budget.
                for _ in 0..<3 {
                    let shortfall = targetLUFS - best.lufs
                    guard shortfall > 0.05 else { break }
                    let nextGain = gainDB + shortfall
                    let next = evaluate(nextGain, into: &trialBuf)
                    guard loss(nextGain, next.lufs) <= maxLimiterLossLU else { break }
                    gainDB = nextGain
                    best = next
                    swap(&bestBuf, &trialBuf)
                }
            } else {
                // Too costly: find the largest gain whose limiting stays within budget.
                var lo = min(gainDB, safeCeiling - inputTruePeak), hi = gainDB
                best = evaluate(lo, into: &bestBuf)
                for _ in 0..<7 where hi - lo > 0.1 {
                    let mid = (lo + hi) / 2
                    let r = evaluate(mid, into: &trialBuf)
                    if loss(mid, r.lufs) <= maxLimiterLossLU {
                        lo = mid
                        best = r
                        swap(&bestBuf, &trialBuf)
                    } else {
                        hi = mid
                    }
                }
                gainDB = lo
            }
            outSamples = bestBuf
            reduction = best.reduction
            outputLUFS = best.lufs
        }

        var out = AudioBuffer(samples: outSamples, sampleRate: buffer.sampleRate)
        let peak: Double
        if reduction == 0 {
            // Pure scalar gain shifts both integrated loudness and true peak by exactly gainDB.
            peak = inputTruePeak + gainDB
        } else {
            // Hard guarantee: whatever the limiter left, the true peak ends up at or below the ceiling.
            var measuredPeak = truePeak(out)
            if measuredPeak > safeCeiling {
                let trim = safeCeiling - measuredPeak
                var factor = Float(AudioMath.amplitude(decibels: trim))
                out.samples.withUnsafeMutableBufferPointer { buf in
                    vDSP_vsmul(buf.baseAddress!, 1, &factor, buf.baseAddress!, 1, vDSP_Length(buf.count))
                }
                gainDB += trim
                measuredPeak += trim
                outputLUFS += trim
            }
            peak = measuredPeak
        }
        let report = NormalizationReport(inputLUFS: inputLUFS, outputLUFS: outputLUFS,
                                         outputTruePeak: peak, gainDB: gainDB, limiterReductionDB: reduction)
        return (out, report)
    }
}

// MARK: - Meter

/// Streaming BS.1770 meter. Feed it chunks with `process`, read `result` at the end.
public final class LoudnessMeter {
    public let sampleRate: Double
    private var delay = [Double](repeating: 0, count: 6)
    private let coefficients: [Double]
    private let biquadSetup: vDSP_biquad_SetupD?
    private let subBlockLength: Int
    private var subBlockSum = 0.0
    private var subBlockCount = 0
    /// Mean square of each completed 100 ms sub-block after K-weighting.
    private var subBlocks: [Double] = []
    private var scratch: [Double] = []
    private var filtered: [Double] = []
    private let truePeakMeter: TruePeakMeter?
    private var samplePeak: Float = 0
    private var frames = 0

    public init(sampleRate: Double, measureTruePeak: Bool = true) {
        self.sampleRate = sampleRate
        coefficients = Self.kWeighting(sampleRate: sampleRate)
        biquadSetup = coefficients.withUnsafeBufferPointer { c in
            vDSP_biquad_CreateSetupD(c.baseAddress!, 2)
        }
        subBlockLength = max(1, Int((sampleRate * 0.1).rounded()))
        truePeakMeter = measureTruePeak ? TruePeakMeter(sampleRate: sampleRate) : nil
    }

    deinit {
        if let biquadSetup { vDSP_biquad_DestroySetupD(biquadSetup) }
    }

    /// Resets accumulated state so the meter (and its biquad setup and scratch buffers) can be reused.
    func reset() {
        for i in delay.indices { delay[i] = 0 }
        subBlockSum = 0
        subBlockCount = 0
        subBlocks.removeAll(keepingCapacity: true)
        samplePeak = 0
        frames = 0
        truePeakMeter?.reset()
    }

    public func process(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        samples.withUnsafeBufferPointer { process($0) }
    }

    public func process(_ samples: UnsafeBufferPointer<Float>) {
        let n = samples.count
        guard n > 0 else { return }
        frames += n
        var peak: Float = 0
        vDSP_maxmgv(samples.baseAddress!, 1, &peak, vDSP_Length(n))
        samplePeak = max(samplePeak, peak)
        truePeakMeter?.process(samples)

        if scratch.count < n { scratch = [Double](repeating: 0, count: n) }
        if filtered.count < n { filtered = [Double](repeating: 0, count: n) }
        scratch.withUnsafeMutableBufferPointer { s in
            filtered.withUnsafeMutableBufferPointer { f in
                vDSP_vspdp(samples.baseAddress!, 1, s.baseAddress!, 1, vDSP_Length(n))
                // Two biquads in series: high-shelf "head" filter, then the RLB high-pass.
                if let biquadSetup {
                    vDSP_biquadD(biquadSetup, &delay, s.baseAddress!, 1, f.baseAddress!, 1, vDSP_Length(n))
                }
                // Accumulate squares into 100 ms sub-blocks.
                let neededSubBlocks = (subBlockCount + n) / subBlockLength
                if subBlocks.capacity < subBlocks.count + neededSubBlocks {
                    subBlocks.reserveCapacity(subBlocks.count + neededSubBlocks)
                }
                var i = 0
                let invSubBlock = 1.0 / Double(subBlockLength)
                while i < n {
                    let take = min(subBlockLength - subBlockCount, n - i)
                    var sum = 0.0
                    vDSP_svesqD(f.baseAddress! + i, 1, &sum, vDSP_Length(take))
                    subBlockSum += sum
                    subBlockCount += take
                    i += take
                    if subBlockCount == subBlockLength {
                        subBlocks.append(subBlockSum * invSubBlock)
                        subBlockSum = 0
                        subBlockCount = 0
                    }
                }
            }
        }
    }

    /// Gated integrated loudness so far.
    public var integrated: Double { Self.gatedLoudness(blocks: blockPowers(subBlocksPerBlock: 4), relativeGate: -10) }

    public var result: LoudnessMeasurement {
        let momentary = blockPowers(subBlocksPerBlock: 4)
        let shortTerm = blockPowers(subBlocksPerBlock: 30)
        return LoudnessMeasurement(
            integrated: Self.gatedLoudness(blocks: momentary, relativeGate: -10),
            loudnessRange: Self.loudnessRange(shortTerm),
            maxMomentary: momentary.map(Self.lufs).max() ?? -.infinity,
            maxShortTerm: shortTerm.map(Self.lufs).max() ?? -.infinity,
            truePeak: AudioMath.decibels(Double(max(truePeakMeter?.peak ?? 0, samplePeak))),
            samplePeak: AudioMath.decibels(Double(samplePeak)),
            duration: Double(frames) / sampleRate)
    }

    // MARK: Internals

    /// Mean square of each sliding window of `subBlocksPerBlock` sub-blocks, stepping one sub-block (100 ms)
    /// at a time: 400 ms blocks with 75 % overlap for momentary, 3 s for short-term.
    private func blockPowers(subBlocksPerBlock k: Int) -> [Double] {
        guard subBlocks.count >= k else { return [] }
        var out = [Double](); out.reserveCapacity(subBlocks.count - k + 1)
        var running = subBlocks[0..<k].reduce(0, +)
        out.append(running / Double(k))
        for i in k..<subBlocks.count {
            running += subBlocks[i] - subBlocks[i - k]
            out.append(max(0, running) / Double(k))
        }
        return out
    }

    static func lufs(_ power: Double) -> Double { power > 0 ? -0.691 + 10 * log10(power) : -.infinity }

    /// Absolute gate at −70 LUFS, then a relative gate `relativeGate` LU below the loudness of the survivors.
    static func gatedLoudness(blocks: [Double], relativeGate: Double) -> Double {
        let absolute = blocks.filter { lufs($0) > -70 }
        guard !absolute.isEmpty else { return -.infinity }
        let threshold = lufs(absolute.reduce(0, +) / Double(absolute.count)) + relativeGate
        let gated = absolute.filter { lufs($0) > threshold }
        guard !gated.isEmpty else { return -.infinity }
        return lufs(gated.reduce(0, +) / Double(gated.count))
    }

    /// EBU Tech 3342: short-term values gated at −70 LUFS and −20 LU relative; spread between the 10th
    /// and 95th percentiles.
    static func loudnessRange(_ shortTerm: [Double]) -> Double {
        let absolute = shortTerm.filter { lufs($0) > -70 }
        guard !absolute.isEmpty else { return 0 }
        let threshold = lufs(absolute.reduce(0, +) / Double(absolute.count)) - 20
        let values = absolute.map(lufs).filter { $0 > threshold }.sorted()
        guard values.count > 1 else { return 0 }
        func percentile(_ p: Double) -> Double {
            let pos = p * Double(values.count - 1)
            let lo = Int(pos.rounded(.down)), hi = min(values.count - 1, lo + 1)
            return values[lo] + (values[hi] - values[lo]) * (pos - Double(lo))
        }
        return percentile(0.95) - percentile(0.10)
    }

    /// The BS.1770 K-weighting pre-filter, recomputed for any sample rate (same derivation as libebur128).
    /// Returns two biquad sections as [b0, b1, b2, a1, a2] each.
    static func kWeighting(sampleRate fs: Double) -> [Double] {
        // Stage 1: high shelf (+4 dB above ~1.7 kHz) modeling the head.
        var f0 = 1681.974450955533
        let gain = 3.999843853973347
        var q = 0.7071752369554196
        var k = tan(.pi * f0 / fs)
        let vh = pow(10, gain / 20)
        let vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        let shelf = [(vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0,
                     2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0]
        // Stage 2: RLB high-pass at ~38 Hz.
        f0 = 38.13547087602444
        q = 0.5003270373238773
        k = tan(.pi * f0 / fs)
        a0 = 1 + k / q + k * k
        let highPass = [1, -2, 1, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0]
        return shelf + highPass
    }
}

// MARK: - True peak

/// Streaming true-peak meter: polyphase windowed-sinc oversampling to ≥ 192 kHz (4× at 48 kHz, as
/// BS.1770-4 Annex 2 asks; 8× at 24 kHz and below).
public final class TruePeakMeter {
    public let factor: Int
    public private(set) var peak: Float = 0
    /// phases[k][j]: coefficient for output phase k applied to input x[n - j].
    let phases: [[Float]]
    /// Pre-reversed phase coefficients so `vDSP_conv` can stride forward (+1).
    private let reversedPhases: [[Float]]
    let taps: Int
    private var history: [Float]
    private var ext: [Float] = []
    private var out: [Float] = []

    /// Precomputed 32-tap polyphase filter banks for every oversampling factor (2…8).
    private static let cachedBanks: [Int: (phases: [[Float]], reversed: [[Float]])] = {
        var banks: [Int: ([[Float]], [[Float]])] = [:]
        for f in 1...8 {
            let p = design(factor: f, tapsPerPhase: 32)
            banks[f] = (p, p.map { Array($0.reversed()) })
        }
        return banks
    }()

    public init(sampleRate: Double) {
        factor = sampleRate >= 192_000 ? 1 : Int((192_000 / sampleRate).rounded(.up)).clamped(to: 2...8)
        taps = 32
        if let bank = Self.cachedBanks[factor] {
            phases = bank.phases
            reversedPhases = bank.reversed
        } else {
            phases = Self.design(factor: factor, tapsPerPhase: taps)
            reversedPhases = phases.map { Array($0.reversed()) }
        }
        history = [Float](repeating: 0, count: taps - 1)
    }

    func reset() {
        peak = 0
        for i in history.indices { history[i] = 0 }
    }

    public func process(_ samples: [Float]) { samples.withUnsafeBufferPointer { process($0) } }

    /// Cache-friendly tile size (4,096 samples = 16 KB) so `ext`, `out`, and `env` stay hot in L1 cache across all phases.
    private static let tileSize = 4_096

    public func process(_ samples: UnsafeBufferPointer<Float>) {
        let count = samples.count
        guard count > 0, let src = samples.baseAddress else { return }
        var p: Float = 0
        vDSP_maxmgv(src, 1, &p, vDSP_Length(count))
        peak = max(peak, p)
        guard factor > 1 else { return }

        let histLen = taps - 1
        let tile = min(count, Self.tileSize)
        if ext.count < histLen + tile { ext = [Float](repeating: 0, count: histLen + tile) }
        if out.count < tile { out = [Float](repeating: 0, count: tile) }

        let vTaps = vDSP_Length(taps)
        ext.withUnsafeMutableBufferPointer { extBuf in
            let extBase = extBuf.baseAddress!
            out.withUnsafeMutableBufferPointer { outBuf in
                let outBase = outBuf.baseAddress!
                var offset = 0
                while offset < count {
                    let take = min(Self.tileSize, count - offset)
                    if offset == 0 {
                        history.withUnsafeBufferPointer { histBuf in
                            extBase.update(from: histBuf.baseAddress!, count: histLen)
                        }
                    } else {
                        extBase.update(from: src + (offset - histLen), count: histLen)
                    }
                    (extBase + histLen).update(from: src + offset, count: take)

                    let vTake = vDSP_Length(take)
                    for rev in reversedPhases {
                        rev.withUnsafeBufferPointer { h in
                            vDSP_conv(extBase, 1, h.baseAddress!, 1, outBase, 1, vTake, vTaps)
                        }
                        vDSP_maxmgv(outBase, 1, &p, vTake)
                        peak = max(peak, p)
                    }
                    offset += take
                }
                // Update history from the last `histLen` samples of `ext` (handles `count < histLen` too).
                let lastTake = count - ((count - 1) / Self.tileSize) * Self.tileSize
                history.withUnsafeMutableBufferPointer { histBuf in
                    histBuf.baseAddress!.update(from: extBase + lastTake, count: histLen)
                }
            }
        }
    }

    /// Per-sample true-peak magnitude (max over the oversampled points near each sample), for limiting.
    static func envelope(_ samples: [Float], sampleRate: Double) -> [Float] {
        envelopeWithPeak(samples, sampleRate: sampleRate).envelope
    }

    /// Computes the per-sample true-peak envelope, its maximum, and the overall true-peak amplitude in one pass.
    /// Processes in L1-cache-sized tiles so multi-phase FIR convolution avoids repeatedly streaming large arrays from RAM.
    static func envelopeWithPeak(_ samples: [Float], sampleRate: Double) -> (envelope: [Float], envelopePeak: Float, truePeak: Float) {
        let count = samples.count
        guard count > 0 else { return ([], 0, 0) }
        var env = [Float](unsafeUninitializedCapacity: count) { dst, initializedCount in
            samples.withUnsafeBufferPointer { src in
                vDSP_vabs(src.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(count))
            }
            initializedCount = count
        }
        var samplePeak: Float = 0
        vDSP_maxv(env, 1, &samplePeak, vDSP_Length(count))
        let meter = TruePeakMeter(sampleRate: sampleRate)
        guard meter.factor > 1 else { return (env, samplePeak, samplePeak) }

        let taps = meter.taps
        let histLen = taps - 1
        // Pad so the filter's group delay (≈ taps/2 input samples) can be re-aligned.
        let delay = taps / 2
        let tile = Self.tileSize
        // Each tile produces `take` envelope samples at indices `offset ..< offset + take`,
        // which need convolution outputs at `offset + delay - 1 ..< offset + take + delay`
        // (i.e. `take + 1` outputs starting at `outStart = offset + delay - 1`), plus for `offset == 0`
        // we also inspect `0 ..< delay - 1` so `rawTruePeak` matches `TruePeakMeter.process`.
        var extTile = [Float](repeating: 0, count: histLen + tile + delay + 1)
        var outTile = [Float](repeating: 0, count: tile + delay + 1)
        var rawTruePeak = samplePeak
        var envPeak = samplePeak
        let vTaps = vDSP_Length(taps)

        samples.withUnsafeBufferPointer { srcBuf in
            let srcBase = srcBuf.baseAddress!
            env.withUnsafeMutableBufferPointer { envBuf in
                let envBase = envBuf.baseAddress!
                extTile.withUnsafeMutableBufferPointer { extBuf in
                    let extBase = extBuf.baseAddress!
                    outTile.withUnsafeMutableBufferPointer { outBuf in
                        let outBase = outBuf.baseAddress!
                        var offset = 0
                        while offset < count {
                            let take = min(tile, count - offset)
                            // Convolution outputs needed:
                            // - First tile: `0 ..< take + delay` (length `outLen = take + delay`)
                            //   so we get both rawTruePeak[0..<take] and env[0..<take] (via delay-1 and delay).
                            // - Subsequent tiles: `offset + delay - 1 ..< offset + take + delay` (length `take + 1`).
                            let outStart = offset == 0 ? 0 : (offset + delay - 1)
                            let outLen = offset == 0 ? (take + delay) : (take + 1)
                            let extStart = outStart - histLen
                            let extLen = histLen + outLen

                            // Populate `extTile[0..<extLen]` with zeros outside `0..<count` and `samples` inside.
                            let leadZeros = max(0, -extStart)
                            if leadZeros > 0 {
                                extBase.update(repeating: 0, count: min(leadZeros, extLen))
                            }
                            let srcStart = max(0, extStart)
                            let srcEnd = min(count, extStart + extLen)
                            let copyCount = max(0, srcEnd - srcStart)
                            if copyCount > 0 {
                                (extBase + (srcStart - extStart)).update(from: srcBase + srcStart, count: copyCount)
                            }
                            let filled = leadZeros + copyCount
                            if filled < extLen {
                                (extBase + filled).update(repeating: 0, count: extLen - filled)
                            }

                            let vOutLen = vDSP_Length(outLen)
                            let vTake = vDSP_Length(take)
                            let alignOff = offset == 0 ? delay : 1 // index in outTile corresponding to `offset + delay`
                            let envSlice = envBase + offset
                            // Also track raw truePeak over outputs with global index < count.
                            let rawLen = max(0, min(outLen, count - outStart))

                            for rev in meter.reversedPhases {
                                rev.withUnsafeBufferPointer { h in
                                    vDSP_conv(extBase, 1, h.baseAddress!, 1, outBase, 1, vOutLen, vTaps)
                                }
                                vDSP_vabs(outBase, 1, outBase, 1, vOutLen)
                                if rawLen > 0 {
                                    var p: Float = 0
                                    vDSP_maxv(outBase, 1, &p, vDSP_Length(rawLen))
                                    if p > rawTruePeak { rawTruePeak = p }
                                }
                                vDSP_vmax(envSlice, 1, outBase + alignOff, 1, envSlice, 1, vTake)
                                vDSP_vmax(envSlice, 1, outBase + (alignOff - 1), 1, envSlice, 1, vTake)
                            }
                            var tileMax: Float = 0
                            vDSP_maxv(envSlice, 1, &tileMax, vTake)
                            if tileMax > envPeak { envPeak = tileMax }
                            offset += take
                        }
                    }
                }
            }
        }
        return (env, envPeak, max(rawTruePeak, envPeak))
    }

    static func design(factor: Int, tapsPerPhase: Int) -> [[Float]] {
        guard factor > 1 else { return [[1]] }
        let n = factor * tapsPerPhase
        let beta = 8.0
        let center = Double(n - 1) / 2
        var h = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let t = (Double(i) - center) / Double(factor)
            let sinc = t == 0 ? 1 : sin(.pi * t) / (.pi * t)
            let r = 2 * Double(i) / Double(n - 1) - 1
            h[i] = sinc * besselI0(beta * (1 - r * r).squareRoot()) / besselI0(beta)
        }
        return (0..<factor).map { k in
            let coeffs = stride(from: k, to: n, by: factor).map { h[$0] }
            // Normalize each phase to unity DC gain so a constant signal reads exactly its level.
            let sum = coeffs.reduce(0, +)
            return coeffs.map { Float($0 / sum) }
        }
    }

    static func besselI0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0, k = 1.0
        while term > 1e-12 * sum {
            term *= (x / (2 * k)) * (x / (2 * k))
            sum += term
            k += 1
        }
        return sum
    }
}

// MARK: - Limiter

enum PeakLimiter {
    /// Reusable scratch buffers for running the limiter across multiple gain attempts without reallocating.
    struct Workspace {
        var forwardMin: [Float]
        var gain: [Float]
        var dequeIdx: [Int]
        var dequeVal: [Float]
        var window: [Float]
        let lookahead: Int
        let dequeMask: Int

        init(count: Int, sampleRate: Double) {
            let look = max(1, Int(0.005 * sampleRate))
            lookahead = look
            var cap = 4
            while cap < look + 2 { cap <<= 1 }
            dequeMask = cap - 1
            forwardMin = [Float](repeating: 1, count: count)
            gain = [Float](repeating: 1, count: count)
            dequeIdx = [Int](repeating: 0, count: cap)
            dequeVal = [Float](repeating: 1, count: cap)
            window = [Float](repeating: 1, count: look + 1)
        }
    }

    /// Look-ahead true-peak limiter (5 ms attack, 80 ms release). Returns the largest reduction applied, dB.
    @discardableResult
    static func limit(_ samples: inout [Float], sampleRate: Double, ceilingDB: Double) -> Double {
        let (env, maxEnv, _) = TruePeakMeter.envelopeWithPeak(samples, sampleRate: sampleRate)
        let ceiling = Float(AudioMath.amplitude(decibels: ceilingDB))
        guard maxEnv > ceiling else { return 0 }
        var workspace = Workspace(count: samples.count, sampleRate: sampleRate)
        var out = [Float](unsafeUninitializedCapacity: samples.count) { _, initializedCount in
            initializedCount = samples.count
        }
        let reduction = limit(source: samples, scale: 1, baseEnvelope: env, baseEnvelopePeak: maxEnv,
                              sampleRate: sampleRate, ceilingDB: ceilingDB, into: &out, workspace: &workspace)
        samples = out
        return reduction
    }

    /// Applies `scale` and look-ahead true-peak limiting from a precomputed input `baseEnvelope`, writing directly
    /// into `output` (same length as `source`). Returns the largest gain reduction applied, dB.
    @discardableResult
    static func limit(source: [Float], scale: Float, baseEnvelope: [Float], baseEnvelopePeak: Float,
                      sampleRate: Double, ceilingDB: Double, into output: inout [Float],
                      workspace: inout Workspace) -> Double {
        let n = source.count
        let ceiling = Float(AudioMath.amplitude(decibels: ceilingDB))
        guard n > 0 else { return 0 }
        let effectiveCeiling = scale > 0 ? ceiling / scale : Float.infinity
        guard baseEnvelopePeak > effectiveCeiling else {
            var s = scale
            source.withUnsafeBufferPointer { src in
                output.withUnsafeMutableBufferPointer { dst in
                    vDSP_vsmul(src.baseAddress!, 1, &s, dst.baseAddress!, 1, vDSP_Length(n))
                }
            }
            return 0
        }

        let lookahead = workspace.lookahead
        let dequeMask = workspace.dequeMask
        let winLen = lookahead + 1
        let invWinLen = 1.0 / Double(winLen)
        let release = Float(1 - exp(-1 / (0.08 * sampleRate)))
        var minGain: Float = 1

        baseEnvelope.withUnsafeBufferPointer { envBuf in
            workspace.forwardMin.withUnsafeMutableBufferPointer { fwdBuf in
                workspace.gain.withUnsafeMutableBufferPointer { gainBuf in
                    workspace.dequeIdx.withUnsafeMutableBufferPointer { dqIdxBuf in
                        workspace.dequeVal.withUnsafeMutableBufferPointer { dqValBuf in
                            workspace.window.withUnsafeMutableBufferPointer { winBuf in
                                let env = envBuf.baseAddress!
                                let fwd = fwdBuf.baseAddress!
                                let gain = gainBuf.baseAddress!
                                let dqIdx = dqIdxBuf.baseAddress!
                                let dqVal = dqValBuf.baseAddress!
                                let win = winBuf.baseAddress!

                                // Fused required-gain + forward-looking minimum `m[j] = min(required[j ... j+L])`.
                                // Since every required gain is <= 1, samples with `env[j] <= effectiveCeiling`
                                // (required == 1) never need to enter the deque at all.
                                var head = 0
                                var tail = 0
                                var j = n - 1
                                while j >= 0 {
                                    let e = env[j]
                                    if e > effectiveCeiling {
                                        let rj = effectiveCeiling / e
                                        while head != tail, dqVal[(tail - 1) & dequeMask] >= rj {
                                            tail = (tail - 1) & dequeMask
                                        }
                                        dqIdx[tail] = j
                                        dqVal[tail] = rj
                                        tail = (tail + 1) & dequeMask
                                        let limitIdx = j + lookahead
                                        while head != tail, dqIdx[head] > limitIdx {
                                            head = (head + 1) & dequeMask
                                        }
                                        fwd[j] = dqVal[head]
                                    } else if head == tail {
                                        fwd[j] = 1
                                    } else {
                                        let limitIdx = j + lookahead
                                        while head != tail, dqIdx[head] > limitIdx {
                                            head = (head + 1) & dequeMask
                                        }
                                        fwd[j] = head == tail ? 1 : dqVal[head]
                                    }
                                    j -= 1
                                }

                                // Fused exponential release + attack box filter.
                                for i in 0..<winLen { win[i] = 1 }
                                var g: Float = 1
                                var sum = Double(winLen)
                                var w = 0
                                var mg: Float = 1
                                var nonUnitInWindow = 0
                                for i in 0..<n {
                                    let target = fwd[i]
                                    if g == 1 && target == 1 {
                                        if nonUnitInWindow == 0 {
                                            gain[i] = scale
                                            continue
                                        }
                                    } else {
                                        let recovered = g + (1 - g) * release
                                        g = target < recovered ? target : recovered
                                        if g > 0.999_999 && target == 1 { g = 1 }
                                    }
                                    let old = win[w]
                                    if old != 1 { nonUnitInWindow -= 1 }
                                    if g != 1 { nonUnitInWindow += 1 }
                                    sum += Double(g) - Double(old)
                                    win[w] = g
                                    w += 1
                                    if w == winLen { w = 0 }
                                    let gi = nonUnitInWindow == 0 ? Float(1) : Float(sum * invWinLen)
                                    gain[i] = gi * scale
                                    if gi < mg { mg = gi }
                                }
                                minGain = mg
                            }
                        }
                    }
                }
            }
        }

        source.withUnsafeBufferPointer { src in
            workspace.gain.withUnsafeBufferPointer { g in
                output.withUnsafeMutableBufferPointer { dst in
                    vDSP_vmul(src.baseAddress!, 1, g.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(n))
                }
            }
        }
        return -AudioMath.decibels(Double(minGain))
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
