import Foundation

/// Simplified ITU-R BS.1770 loudness (K-weighted mean square, no gating) for 48 kHz mono.
/// Good enough to compare "before EQ vs after EQ" loudness of the same signal.
enum Loudness {
    // BS.1770-4 coefficients at 48 kHz
    private static let stage1B: [Double] = [1.53512485958697, -2.69169618940638, 1.19839281085285]
    private static let stage1A: [Double] = [1.0, -1.69065929318241, 0.73248077421585]
    private static let stage2B: [Double] = [1.0, -2.0, 1.0]
    private static let stage2A: [Double] = [1.0, -1.99004745483398, 0.99007225036621]

    private static func biquad(_ x: [Float], b: [Double], a: [Double]) -> [Double] {
        var y = [Double](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<x.count {
            let x0 = Double(x[i])
            let out = b[0] * x0 + b[1] * x1 + b[2] * x2 - a[1] * y1 - a[2] * y2
            y[i] = out
            x2 = x1; x1 = x0
            y2 = y1; y1 = out
        }
        return y
    }

    /// Returns LUFS (‑0.691 + 10 log10(mean square of K-weighted signal)).
    static func lufs(_ samples: [Float], sampleRate: Double) -> Double {
        guard sampleRate == 48000, !samples.isEmpty else { return -120 }
        let s1 = biquad(samples, b: stage1B, a: stage1A)
        let s2 = biquad(s1.map { Float($0) }, b: stage2B, a: stage2A)
        var sum = 0.0
        for v in s2 { sum += v * v }
        let meanSquare = sum / Double(s2.count)
        guard meanSquare > 1e-12 else { return -120 }
        return -0.691 + 10 * log10(meanSquare)
    }
}
