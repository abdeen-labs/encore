import EncoreCore
import SwiftUI

/// Draws `WaveformPeaks` as mirrored bars for any visible time range: a dim peak envelope with a brighter
/// RMS core, lit up to `played` (players) or inside `highlight` (the trimmer's selection).
///
/// Bar geometry (`peakPath` and `corePath`) is cached and only rebuilt when `peaks`, `range`, size, or gain
/// change — so 30 Hz playback ticks and scrubbing reuse the exact prebuilt paths with zero re-bucketing and
/// at most 4 fill calls instead of hundreds of per-bar draw calls.
struct PeaksWaveform: View {
    var peaks: WaveformPeaks?
    /// Visible span in seconds; nil shows the whole duration.
    var range: ClosedRange<TimeInterval>?
    /// Bars before this time are lit.
    var played: TimeInterval?
    /// Bars inside this range are lit (and others dimmed).
    var highlight: ClosedRange<TimeInterval>?
    var tint: Color = .tangerine
    var gain: Float = 1
    var barWidth: CGFloat = 2
    var gap: CGFloat = 1.5
    /// Total duration when peaks are still loading (so partial peaks fill from the left).
    var duration: TimeInterval?

    @State private var cache = WaveformPathCache()

    var body: some View {
        Canvas(rendersAsynchronously: false) { ctx, size in
            let step = barWidth + gap
            let count = max(1, Int((size.width + gap) / step))
            let mid = size.height / 2
            guard let peaks, peaks.count > 0 else {
                // Waiting for peaks: a quiet dotted center line (batched into one Path).
                var dots = Path()
                var x: CGFloat = 0
                while x < size.width {
                    dots.addRect(CGRect(x: x, y: mid - 0.5, width: barWidth, height: 1))
                    x += step * 2
                }
                ctx.fill(dots, with: .color(Color.textTertiary.opacity(0.35)))
                return
            }
            let total = duration ?? peaks.duration
            let r = range ?? 0...max(total, 0.001)
            let span = max(r.upperBound - r.lowerBound, 0.0001)

            let geometry = cache.paths(
                for: peaks,
                range: r,
                total: total,
                size: size,
                count: count,
                gain: gain,
                barWidth: barWidth,
                gap: gap
            )

            let dimPeak = Color.textTertiary.opacity(0.35)
            let dimCore = Color.textTertiary.opacity(0.85)
            let litPeak = tint.opacity(0.42)
            let litCore = tint

            let litClip = Self.litClipRect(
                highlight: highlight,
                played: played,
                range: r,
                span: span,
                count: count,
                step: step,
                barWidth: barWidth,
                size: size
            )

            if let clip = litClip {
                // Dimmed bars outside the lit clip, lit bars inside — exact per-bar boundary snap.
                if clip.minX > 0 {
                    var leftCtx = ctx
                    leftCtx.clip(to: Path(CGRect(x: 0, y: 0, width: clip.minX, height: size.height)))
                    leftCtx.fill(geometry.peakPath, with: .color(dimPeak))
                    leftCtx.fill(geometry.corePath, with: .color(dimCore))
                }
                if clip.width > 0 {
                    var midCtx = ctx
                    midCtx.clip(to: Path(clip))
                    midCtx.fill(geometry.peakPath, with: .color(litPeak))
                    midCtx.fill(geometry.corePath, with: .color(litCore))
                }
                if clip.maxX < size.width {
                    var rightCtx = ctx
                    rightCtx.clip(to: Path(CGRect(x: clip.maxX, y: 0, width: size.width - clip.maxX, height: size.height)))
                    rightCtx.fill(geometry.peakPath, with: .color(dimPeak))
                    rightCtx.fill(geometry.corePath, with: .color(dimCore))
                }
            } else {
                ctx.fill(geometry.peakPath, with: .color(dimPeak))
                ctx.fill(geometry.corePath, with: .color(dimCore))
            }
        }
        .accessibilityHidden(true)
    }

    /// Computes a clip rectangle aligned to the gap between bars so lit/dim transitions match per-bar center tests
    /// (`t <= played` / `highlight.contains(t)`) without ever splitting a bar in half.
    private static func litClipRect(
        highlight: ClosedRange<TimeInterval>?,
        played: TimeInterval?,
        range r: ClosedRange<TimeInterval>,
        span: TimeInterval,
        count: Int,
        step: CGFloat,
        barWidth: CGFloat,
        size: CGSize
    ) -> CGRect? {
        let firstBar: Int
        let lastBar: Int
        if let h = highlight {
            // Bar i center is t_i = r.lowerBound + (i + 0.5) / count * span.
            // h.lowerBound <= t_i <= h.upperBound  <=>  loF <= i <= hiF
            let loF = (h.lowerBound - r.lowerBound) / span * Double(count) - 0.5
            let hiF = (h.upperBound - r.lowerBound) / span * Double(count) - 0.5
            firstBar = max(0, Int(ceil(loF)))
            lastBar = min(count - 1, Int(floor(hiF)))
        } else if let p = played {
            let hiF = (p - r.lowerBound) / span * Double(count) - 0.5
            firstBar = 0
            lastBar = min(count - 1, Int(floor(hiF)))
        } else {
            return nil
        }
        guard firstBar <= lastBar else { return nil }
        let startX = firstBar == 0 ? 0 : CGFloat(firstBar) * step - (step - barWidth) * 0.5
        let endX = lastBar == count - 1 ? size.width : min(size.width, CGFloat(lastBar) * step + barWidth + (step - barWidth) * 0.5)
        return CGRect(x: startX, y: 0, width: max(0, endX - startX), height: size.height)
    }
}

/// Non-observable cache for a `PeaksWaveform`'s batched peak and core `Path`s.
private final class WaveformPathCache {
    struct Key: Equatable {
        var sampleRate: Double
        var samplesPerBucket: Int
        var peaksCount: Int
        var peaksDuration: TimeInterval
        var firstMin: Float
        var midMax: Float
        var lastRms: Float
        var rangeLower: TimeInterval
        var rangeUpper: TimeInterval
        var total: TimeInterval
        var width: CGFloat
        var height: CGFloat
        var gain: Float
        var barWidth: CGFloat
        var gap: CGFloat
    }

    struct Entry {
        var key: Key
        var peakPath: Path
        var corePath: Path
    }

    private var cached: Entry?

    func paths(
        for peaks: WaveformPeaks,
        range r: ClosedRange<TimeInterval>,
        total: TimeInterval,
        size: CGSize,
        count: Int,
        gain: Float,
        barWidth: CGFloat,
        gap: CGFloat
    ) -> Entry {
        let key = Key(
            sampleRate: peaks.sampleRate,
            samplesPerBucket: peaks.samplesPerBucket,
            peaksCount: peaks.count,
            peaksDuration: peaks.duration,
            firstMin: peaks.mins[0],
            midMax: peaks.maxs[peaks.count / 2],
            lastRms: peaks.rms[peaks.count - 1],
            rangeLower: r.lowerBound,
            rangeUpper: r.upperBound,
            total: total,
            width: size.width,
            height: size.height,
            gain: gain,
            barWidth: barWidth,
            gap: gap
        )
        if let cached, cached.key == key { return cached }

        let step = barWidth + gap
        let mid = size.height / 2
        let usable = size.height
        let span = max(r.upperBound - r.lowerBound, 0.0001)
        let buckets = peaks.buckets(count: count, in: r)
        let radius = CGSize(width: barWidth / 2, height: barWidth / 2)

        var peakPath = Path()
        var corePath = Path()
        for (i, b) in buckets.enumerated() {
            let t = r.lowerBound + (Double(i) + 0.5) / Double(count) * span
            if t > total { break }
            let x = CGFloat(i) * step
            let peakAmp = min(1, max(abs(b.min), abs(b.max)) * gain)
            let coreAmp = min(peakAmp, b.rms * gain * 1.25)
            let ph = max(1.5, CGFloat(peakAmp) * usable)
            let ch = max(1.5, CGFloat(coreAmp) * usable)
            peakPath.addRoundedRect(in: CGRect(x: x, y: mid - ph / 2, width: barWidth, height: ph), cornerSize: radius)
            corePath.addRoundedRect(in: CGRect(x: x, y: mid - ch / 2, width: barWidth, height: ch), cornerSize: radius)
        }
        let entry = Entry(key: key, peakPath: peakPath, corePath: corePath)
        cached = entry
        return entry
    }
}

/// A thin vertical playhead line.
struct Playhead: View {
    var color: Color = .textPrimary
    var body: some View {
        Rectangle().fill(color).frame(width: 1.5)
            .allowsHitTesting(false)
    }
}
