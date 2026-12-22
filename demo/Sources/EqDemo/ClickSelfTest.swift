import AVFAudio
import Foundation

/// Offline "does switching presets click?" measurement.
/// Renders a steady 1 kHz sine through AVAudioUnitEQ, switches the 1 kHz band from
/// 0 dB to +6 dB mid-stream — once as a hard step, once with a 250 ms smoothstep ramp
/// (the same curve the live chain uses) — and compares the largest sample-to-sample
/// jump in the output around the switch.
enum ClickSelfTest {
    private static let sampleRate = 48000.0

    static func run() -> Bool {
        guard let hard = render(rampSeconds: 0),
              let ramp = render(rampSeconds: 0.25) else {
            print("FAIL: render failed")
            return false
        }

        let fmt = "%.4f"
        print("steady state (before switch) max |Δsample| = " + String(format: fmt, hard.baseline))
        print("hard switch  → max |Δsample| around switch = " + String(format: fmt, hard.peakStep))
        print("ramped switch→ max |Δsample| around switch = " + String(format: fmt, ramp.peakStep))

        // After the switch the amplitude is 2× (6 dB) → steady max derivative doubles too.
        let steadyAfter = hard.baseline * 2
        print("expected steady-state after +6 dB ≈ " + String(format: fmt, steadyAfter))

        let hardRatio = hard.peakStep / max(steadyAfter, 1e-9)
        let rampRatio = ramp.peakStep / max(steadyAfter, 1e-9)
        print("hard/steadyAfter = " + String(format: "%.2f×", hardRatio)
              + "   ramp/steadyAfter = " + String(format: "%.2f×", rampRatio))

        // "No click" = the largest sample-to-sample step never exceeds what the steady
        // waveform itself produces at the new amplitude (×1.35 tolerance).
        // Note: AVAudioUnitEQ smooths gain changes internally — so even the "hard" case
        // shows no step; the ramp is belt-and-braces on top of that.
        let hardOK = hard.peakStep <= steadyAfter * 1.35
        let rampOK = ramp.peakStep <= steadyAfter * 1.35
        let ok = hardOK && rampOK
        print("no click (hard: \(hardOK), ramp: \(rampOK)) → \(ok ? "OK" : "FAIL")")
        return ok
    }

    private struct Result {
        let baseline: Float      // max |Δ| in the steady-state window before the switch
        let peakStep: Float      // max |Δ| in the window around/after the switch
    }

    private static func render(rampSeconds: Double) -> Result? {
        let toneFreq: Float = 1000
        let total = Int(sampleRate * 1.5)
        let switchFrame = Int(sampleRate * 0.75) + 137   // avoid landing on a zero crossing
        let rampFrames = Int(sampleRate * rampSeconds)

        var input = [Float](repeating: 0, count: total)
        for n in 0..<total {
            input[n] = sinf(2 * Float.pi * toneFreq * Float(n) / Float(sampleRate)) * 0.2
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return nil }
        var cursor = 0
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let count = Int(frameCount)
            for j in 0..<count {
                let index = cursor + j
                ptr[j] = index < total ? input[index] : 0
            }
            cursor += count
            return noErr
        }

        let bandIndex = EQPreset.bandFrequencies.firstIndex(of: 1000) ?? 5
        let eq = AVAudioUnitEQ(numberOfBands: EQPreset.bandFrequencies.count)
        for (i, band) in eq.bands.enumerated() {
            band.filterType = .parametric
            band.frequency = EQPreset.bandFrequencies[i]
            band.bandwidth = 1.0
            band.gain = 0
            band.bypass = (i != bandIndex)
        }
        eq.globalGain = 0

        let engine = AVAudioEngine()
        engine.attach(source)
        engine.attach(eq)
        engine.connect(source, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            try engine.start()
        } catch {
            print("FAIL: manual rendering setup: \(error)")
            return nil
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512) else { return nil }

        var output = [Float](repeating: 0, count: total)
        var rendered = 0
        while rendered < total {
            // Set the gain for the block about to be rendered.
            let t: Float
            if rendered < switchFrame {
                t = 0
            } else if rampFrames == 0 {
                t = 1
            } else {
                t = min(1, Float(rendered - switchFrame) / Float(rampFrames))
            }
            let s = t * t * (3 - 2 * t)          // smoothstep — same as the live ramp
            eq.bands[bandIndex].gain = 6 * s

            let frames = AVAudioFrameCount(min(512, total - rendered))
            do {
                let status = try engine.renderOffline(frames, to: buffer)
                if status != .success { break }
            } catch {
                print("FAIL: renderOffline: \(error)")
                return nil
            }
            guard let data = buffer.floatChannelData?[0] else { break }
            let count = Int(buffer.frameLength)
            for i in 0..<count where rendered + i < total { output[rendered + i] = data[i] }
            rendered += count
        }
        engine.stop()

        // Steady-state baseline just before the switch.
        var baseline: Float = 0
        for i in max(1, switchFrame - Int(sampleRate * 0.2))..<switchFrame {
            baseline = max(baseline, abs(output[i] - output[i - 1]))
        }
        // Window around and after the switch (covers hard step or full ramp).
        var peakStep: Float = 0
        let end = min(total - 1, switchFrame + max(rampFrames, Int(sampleRate * 0.05)) + 1024)
        for i in switchFrame..<end {
            peakStep = max(peakStep, abs(output[i] - output[i - 1]))
        }
        return Result(baseline: baseline, peakStep: peakStep)
    }
}
