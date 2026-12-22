import AVFAudio
import Foundation

/// Offline measurement of the real EQ chain (AVAudioEngine manual rendering).
///
/// The 10 bands are 1-octave parametric filters and overlap, so the response at a centre
/// frequency in the full chain is the sum of all bands — not directly comparable with that
/// band's gain. Therefore each band is measured on its own: one sine tone at the band
/// centre through an EQ where only that band is active → measured gain vs. configured
/// gain (+ global gain). The full chain is rendered separately for the peak/clipping check.
enum ResponseSelfTest {
    private static let sampleRate = 48000.0
    /// Non-trivial fixed test curve (independent of live presets): varied signs + preamp.
    private static let testGains: [Float] = [2, 2, 1, 0, -2, -1, 1, 2, 3, 2]
    private static let testPreamp: Float = -3

    static func run() -> Bool {
        let freqs = EQPreset.bandFrequencies
        print("band   freq    expect(dB)  measured(dB)   err(dB)")
        var maxError: Float = 0
        for i in 0..<freqs.count {
            guard let measured = measureSingleBand(index: i, freq: freqs[i], gain: testGains[i], preamp: testPreamp) else {
                print("band \(i): measurement failed")
                return false
            }
            let expected = testGains[i] + testPreamp
            let err = measured - expected
            maxError = max(maxError, abs(err))
            print(String(format: "  %2d  %7.1f    %+8.2f     %+8.2f   %+7.2f",
                         i, freqs[i], expected, measured, err))
        }

        guard let combined = renderCombined() else {
            print("combined render failed")
            return false
        }
        print(String(format: "combined 10-band peak %.3f (< 1.0 required)", combined.peak))
        let lufsDelta = combined.lufsOut - combined.lufsIn
        print(String(format: "loudness: in %.2f LUFS → out %.2f LUFS (Δ %+.2f dB, |Δ| ≤ 3 required)",
                     combined.lufsIn, combined.lufsOut, lufsDelta))
        let loudOK = abs(lufsDelta) <= 3.0
        let ok = maxError <= 0.3 && combined.peak < 1.0 && loudOK
        print(String(format: "max |error| = %.2f dB → %@", maxError, ok ? "OK" : "FAIL"))
        return ok
    }

    // MARK: - Single band

    private static func measureSingleBand(index: Int, freq: Float, gain: Float, preamp: Float) -> Float? {
        let totalFrames = Int(sampleRate * 1.5)
        var input = [Float](repeating: 0, count: totalFrames)
        for n in 0..<totalFrames {
            input[n] = sinf(2 * Float.pi * freq * Float(n) / Float(sampleRate)) * 0.2
        }
        guard let output = render(input: input, eqSetup: { eq in
            for (i, band) in eq.bands.enumerated() {
                band.filterType = .parametric
                band.frequency = EQPreset.bandFrequencies[i]
                band.bandwidth = 1.0
                band.gain = (i == index) ? gain : 0
                band.bypass = (i != index)
            }
            eq.globalGain = preamp
        }) else { return nil }

        let start = Int(sampleRate * 0.5)   // skip filter settling
        let length = totalFrames - start
        func magnitude(_ samples: [Float]) -> Double {
            var re = 0.0
            var im = 0.0
            for i in 0..<length {
                let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(length - 1))
                let phase = 2 * Double.pi * Double(freq) * Double(i) / sampleRate
                let v = Double(samples[start + i]) * w
                re += v * cos(phase)
                im -= v * sin(phase)
            }
            return sqrt(re * re + im * im)
        }

        let inMag = magnitude(input)
        let outMag = magnitude(output)
        guard inMag > 1e-9 else { return nil }
        return Float(20 * log10(outMag / inMag))
    }

    // MARK: - Combined chain peak

    private static func renderCombined() -> (peak: Float, lufsIn: Double, lufsOut: Double)? {
        let freqs = EQPreset.bandFrequencies
        let totalFrames = Int(sampleRate * 2)
        var input = [Float](repeating: 0, count: totalFrames)
        for n in 0..<totalFrames {
            var value: Float = 0
            for f in freqs {
                value += sinf(2 * Float.pi * f * Float(n) / Float(sampleRate)) * 0.05
            }
            input[n] = value
        }
        guard let output = render(input: input, eqSetup: { eq in
            for (i, band) in eq.bands.enumerated() {
                band.filterType = .parametric
                band.frequency = freqs[i]
                band.bandwidth = 1.0
                band.gain = testGains[i]
                band.bypass = false
            }
            eq.globalGain = testPreamp
        }) else { return nil }
        var peak: Float = 0
        for v in output { peak = max(peak, abs(v)) }
        let lufsIn = Loudness.lufs(input, sampleRate: sampleRate)
        let lufsOut = Loudness.lufs(output, sampleRate: sampleRate)
        return (peak, lufsIn, lufsOut)
    }

    // MARK: - Manual-rendering plumbing

    private static func render(input: [Float], eqSetup: (AVAudioUnitEQ) -> Void) -> [Float]? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return nil }
        let totalFrames = input.count
        var cursor = 0
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let count = Int(frameCount)
            for j in 0..<count {
                let index = cursor + j
                ptr[j] = index < totalFrames ? input[index] : 0
            }
            cursor += count
            return noErr
        }

        let eq = AVAudioUnitEQ(numberOfBands: EQPreset.bandFrequencies.count)
        eqSetup(eq)

        let engine = AVAudioEngine()
        engine.attach(source)
        engine.attach(eq)
        engine.connect(source, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)

        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            try engine.start()
        } catch {
            print("FAIL: manual rendering setup: \(error)")
            return nil
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else {
            return nil
        }
        var output = [Float](repeating: 0, count: totalFrames)
        var rendered = 0
        while rendered < totalFrames {
            let frames = AVAudioFrameCount(min(4096, totalFrames - rendered))
            do {
                let status = try engine.renderOffline(frames, to: buffer)
                if status != .success { break }
            } catch {
                print("FAIL: renderOffline: \(error)")
                return nil
            }
            guard let data = buffer.floatChannelData?[0] else { break }
            let count = Int(buffer.frameLength)
            for i in 0..<count where rendered + i < totalFrames {
                output[rendered + i] = data[i]
            }
            rendered += count
        }
        engine.stop()
        guard rendered > totalFrames / 2 else {
            print("FAIL: rendered only \(rendered)/\(totalFrames) frames")
            return nil
        }
        return output
    }
}
