import Accelerate
import Foundation

/// Per-window analysis of the tapped music itself: band levels vs a target curve,
/// turned into a small, clamped corrective EQ.
///
/// This is the "按这首歌" part: it looks at what this recording actually sounds like
/// (bass-heavy? muffled presence?) rather than guessing from a genre tag.
struct SpectralResult {
    /// Band powers relative to their own mean, dB.
    let bandLevelsDB: [Float]
    /// bandLevelsDB minus the target curve (also mean-removed), dB.
    let deviationDB: [Float]
    /// Correction to add on top of the genre preset, dB (mean-removed, clamped).
    let correctionDB: [Float]
    let rmsDBFS: Float
    /// Number of Welch windows averaged into this result.
    let windowCount: Int
}

enum SpectralAnalyzer {
    /// One Welch window (0.34 s @ 48 kHz). Several overlapping windows from the ~2 s
    /// buffer are averaged (power domain) so one vocal phrase / drum hit cannot swing
    /// the result the way a single 0.68 s window did.
    static let fftSize = 16384
    static let windowHop = fftSize / 2
    static let maxWindows = 6            // ≈ 1.4 s of audio per analysis

    /// The original guess. Kept for `--target-slope` experiments.
    static let targetSlopeDBPerOctave: Float = -4.0

    /// Empirical target curve: band levels relative to their own mean, dB (10 bands,
    /// 31.5 Hz…16 kHz). Measured 2026-12-22 from 10 analysis windows across 4 songs —
    /// median deviation from the −4 dB/oct guess added back onto it. Real music simply
    /// has ~28 dB less 31.5 Hz energy (and ~10 dB less 63 Hz) than that guess assumed,
    /// so with the guess the analyzer tried to boost the bottom every track.
    static let measuredTargetRel: [Float] = [-9.8, 4.0, 6.2, 10.7, 8.1, 0.6, -1.0, -2.5, -4.9, -11.6]

    /// Analysis is skipped when the analysed span is quieter than this (fades, gaps).
    static let rmsGateDBFS: Float = -45

    /// Analyze the tail of `samples` (mono) as an average of up to `maxWindows` overlapping
    /// Welch windows. Returns nil when there's not enough audio or it's basically silence.
    static func analyze(
        samples: [Float],
        sampleRate: Double,
        strength: Float = 0.5,
        maxCorrection: Float = 2.5,
        targetSlope: Float? = nil,
        targetRel: [Float] = SpectralAnalyzer.measuredTargetRel
    ) -> SpectralResult? {
        let n = fftSize
        guard samples.count >= n, sampleRate > 0 else { return nil }

        // Take windows from the END of the buffer (most recent audio).
        let windowCount = min(maxWindows, (samples.count - n) / windowHop + 1)
        let firstStart = samples.count - (n + (windowCount - 1) * windowHop)

        // RMS gate over the analysed span
        var sumSquares: Float = 0
        var sampleCount = 0
        for index in firstStart..<samples.count {
            let value = samples[index]
            sumSquares += value * value
            sampleCount += 1
        }
        let rms = sqrt(sumSquares / Float(max(sampleCount, 1)))
        let rmsDB: Float = rms > 1e-7 ? 20 * log10(rms) : -120
        guard rmsDB > rmsGateDBFS else { return nil }

        // Hann window + FFT scratch
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var windowed = [Float](repeating: 0, count: n)
        let half = n / 2
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        let log2n = vDSP_Length(round(log2(Double(n))))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }

        let centers = EQPreset.bandFrequencies
        let bandCount = centers.count
        var power = [Double](repeating: 0, count: bandCount)

        for w in 0..<windowCount {
            let offset = firstStart + w * windowHop
            for i in 0..<n { windowed[i] = samples[offset + i] * window[i] }
            for i in 0..<half { real[i] = 0; imag[i] = 0 }

            real.withUnsafeMutableBufferPointer { realPtr in
                imag.withUnsafeMutableBufferPointer { imagPtr in
                    var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                    windowed.withUnsafeBufferPointer { wPtr in
                        let complex = UnsafeRawPointer(wPtr.baseAddress!).assumingMemoryBound(to: DSPComplex.self)
                        vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(half))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }

            for bin in 1..<half {
                let freq = Double(bin) * sampleRate / Double(n)
                guard let band = bandIndex(for: freq, centers: centers) else { continue }
                power[band] += Double(real[bin] * real[bin] + imag[bin] * imag[bin])
            }
        }

        // Mean power per window → dB, mean-remove
        var bandDB = [Float](repeating: 0, count: bandCount)
        for i in 0..<bandCount {
            bandDB[i] = 10 * log10(Float(power[i]) / Float(windowCount) + 1e-20)
        }
        let meanDB = bandDB.reduce(0, +) / Float(bandCount)
        let rel = bandDB.map { $0 - meanDB }

        // Target: measured curve by default; an explicit slope overrides it.
        // Either way mean-removed so only the shape matters.
        var target: [Float]
        if let targetSlope {
            target = centers.map { targetSlope * log2($0 / 1000.0) }
        } else {
            target = targetRel
        }
        let targetMean = target.reduce(0, +) / Float(bandCount)
        target = target.map { $0 - targetMean }

        let deviation = zip(rel, target).map { $0 - $1 }
        var correction = deviation.map { max(-maxCorrection, min(maxCorrection, -$0 * strength)) }
        let correctionMean = correction.reduce(0, +) / Float(bandCount)
        correction = correction.map { $0 - correctionMean }

        return SpectralResult(
            bandLevelsDB: rel,
            deviationDB: deviation,
            correctionDB: correction,
            rmsDBFS: rmsDB,
            windowCount: windowCount
        )
    }

    /// Band whose [geometric lower midpoint, geometric upper midpoint) contains `freq`.
    static func bandIndex(for freq: Double, centers: [Float]) -> Int? {
        let f = Double(freq)
        guard f > 20, f < 20000 else { return nil }
        let count = centers.count
        for i in 0..<count {
            let lower = i == 0 ? 20.0 : sqrt(Double(centers[i - 1]) * Double(centers[i]))
            let upper = i == count - 1 ? 20000.0 : sqrt(Double(centers[i]) * Double(centers[i + 1]))
            if f >= lower && f < upper { return i }
        }
        return nil
    }
}
