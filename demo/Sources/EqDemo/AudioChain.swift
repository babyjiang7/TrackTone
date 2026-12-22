import AudioToolbox
import AVFAudio
import CoreAudio
import Foundation

// MARK: - Errors + Core Audio helpers

struct AudioChainError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func caCheck(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else {
        throw AudioChainError(message: "\(what) failed (OSStatus \(status))")
    }
}

private func defaultOutputDeviceID() throws -> AudioObjectID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    try caCheck(
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID),
        "kAudioHardwarePropertyDefaultOutputDevice"
    )
    guard deviceID != kAudioObjectUnknown else {
        throw AudioChainError(message: "no default output device")
    }
    return deviceID
}

private func deviceStringProperty(
    _ id: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ label: String
) throws -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var value: Unmanaged<CFString>? = nil
    let status = withUnsafeMutablePointer(to: &value) { pointer in
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
    }
    try caCheck(status, label)
    guard let string = value?.takeRetainedValue() else {
        throw AudioChainError(message: "\(label): empty result")
    }
    return string as String
}

/// AudioObjectID of our own process, so a global tap can exclude us
/// (otherwise the muted tap would also silence our AVAudioEngine output).
private func ownProcessAudioObjectID() -> AudioObjectID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var pid = ProcessInfo.processInfo.processIdentifier
    var objectID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        UInt32(MemoryLayout<pid_t>.size),
        &pid,
        &size,
        &objectID
    )
    return status == noErr ? objectID : kAudioObjectUnknown
}

// MARK: - Lock-free SPSC ring buffer (interleaved Float32)

/// Producer = Core Audio IOProc thread (tap input), consumer = AVAudioEngine render thread.
final class RingBuffer {
    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private var writeIndex = 0
    private var readIndex = 0

    init(capacityFrames: Int, channels: Int) {
        capacity = max(1, capacityFrames * max(channels, 1))
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deallocate()
    }

    func write(_ source: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var remaining = count
        var offset = 0
        while remaining > 0 {
            let chunk = min(remaining, capacity - writeIndex)
            storage.advanced(by: writeIndex).update(from: source.advanced(by: offset), count: chunk)
            writeIndex = (writeIndex + chunk) % capacity
            offset += chunk
            remaining -= chunk
        }
    }

    func read(_ destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let available = self.available
        let toRead = min(count, available)
        var remaining = toRead
        var offset = 0
        while remaining > 0 {
            let chunk = min(remaining, capacity - readIndex)
            destination.advanced(by: offset).update(from: storage.advanced(by: readIndex), count: chunk)
            readIndex = (readIndex + chunk) % capacity
            offset += chunk
            remaining -= chunk
        }
        return toRead
    }

    private var available: Int {
        let write = writeIndex
        let read = readIndex
        if write >= read { return write - read }
        return capacity - read + write
    }
}

// MARK: - Realtime globals (touched from the Core Audio IO thread)

private nonisolated(unsafe) var rtRing: RingBuffer?
private nonisolated(unsafe) var rtChannels: Int = 2
private nonisolated(unsafe) var rtScratch: UnsafeMutablePointer<Float>?
private nonisolated(unsafe) var rtScratchCapacity = 0
private nonisolated(unsafe) var rtFramesCaptured = 0
private nonisolated(unsafe) var rtFramesRendered = 0
private nonisolated(unsafe) var rtEnergySum: Float = 0
private nonisolated(unsafe) var rtEnergyCount = 0
private nonisolated(unsafe) var rtPeak: Float = 0

// Output-side meter (tapped from mainMixerNode, i.e. after EQ + limiter)
private nonisolated(unsafe) var rtOutEnergySum: Float = 0
private nonisolated(unsafe) var rtOutCount = 0
private nonisolated(unsafe) var rtOutPeak: Float = 0
private nonisolated(unsafe) var rtOutClipCount = 0
private nonisolated(unsafe) var rtOutFrames = 0

// Mono ring for the per-song spectral analysis (fed by the IOProc, drained by the main loop)
private nonisolated(unsafe) var rtAnalysisRing: RingBuffer?
private nonisolated(unsafe) var rtMonoScratch: UnsafeMutablePointer<Float>?
private nonisolated(unsafe) var rtMonoScratchCapacity = 0

/// Downmix one interleaved stereo block to mono and append it to the analysis ring.
private func feedAnalysis(_ samples: UnsafePointer<Float>, count: Int, channels: Int) {
    guard let analysisRing = rtAnalysisRing, channels > 0 else { return }
    let frames = count / channels
    guard frames > 0 else { return }
    if rtMonoScratchCapacity < frames {
        rtMonoScratch?.deallocate()
        rtMonoScratch = .allocate(capacity: frames)
        rtMonoScratchCapacity = frames
    }
    guard let mono = rtMonoScratch else { return }
    let scale = 1 / Float(channels)
    for frame in 0..<frames {
        var sum: Float = 0
        let base = frame * channels
        for channel in 0..<channels { sum += samples[base + channel] }
        mono[frame] = sum * scale
    }
    analysisRing.write(mono, count: frames)
}

private func fourCC(_ value: UInt32) -> String {
    let bytes = [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
    return String(bytes: bytes, encoding: .ascii) ?? "?"
}

/// AVAudioSourceNode render block: pulls interleaved tapped audio from the ring buffer
/// and spreads it into the node's non-interleaved channel buffers.
private func sourceRenderBlock(
    _: UnsafeMutablePointer<ObjCBool>,
    _: UnsafePointer<AudioTimeStamp>,
    frameCount: AVAudioFrameCount,
    audioBufferList: UnsafeMutablePointer<AudioBufferList>
) -> OSStatus {
    let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
    let frames = Int(frameCount)
    let channels = max(rtChannels, 1)

    guard let ring = rtRing, frames > 0 else {
        for buffer in buffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        return noErr
    }

    let needed = frames * channels
    if rtScratchCapacity < needed {
        rtScratch?.deallocate()
        rtScratch = .allocate(capacity: needed)
        rtScratchCapacity = needed
    }
    guard let scratch = rtScratch else { return noErr }

    let got = ring.read(scratch, count: needed)
    if got < needed {
        scratch.advanced(by: got).initialize(repeating: 0, count: needed - got)
    }
    rtFramesRendered += frames

    for (channelIndex, buffer) in buffers.enumerated() {
        guard let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let channel = min(channelIndex, channels - 1)
        for frame in 0..<frames {
            out[frame] = scratch[frame * channels + channel]
        }
    }
    return noErr
}

// MARK: - AudioChain

/// Core Audio process tap (muted) → ring buffer → AVAudioSourceNode → AVAudioUnitEQ → limiter → output device.
final class AudioChain {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var engine: AVAudioEngine?
    private var eqNode: AVAudioUnitEQ?
    private var limiterNode: AVAudioUnitEffect?
    private var sourceNode: AVAudioSourceNode?
    private var ring: RingBuffer?
    private var analysisRing: RingBuffer?

    private let bandCount = EQPreset.bandFrequencies.count

    private(set) var outputName = "—"
    private(set) var outputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private(set) var sampleRate: Double = 48000
    private(set) var channelCount: Int = 2
    private(set) var tapFormatSummary = ""
    private(set) var ownProcessObjectID = AudioObjectID(kAudioObjectUnknown)
    private(set) var activePresetName = "flat"
    private(set) var isRunning = false
    private(set) var lastError: String?

    /// Genre preset chosen for the current track (without the per-song correction).
    private var basePreset = Presets.named("flat")!
    /// Per-song spectral correction, added on top of `basePreset`.
    private var correctionGains = [Float](repeating: 0, count: EQPreset.bandFrequencies.count)
    private var currentGains = [Float](repeating: 0, count: EQPreset.bandFrequencies.count)
    private var currentPreamp: Float = 0

    private struct Ramp {
        let from: [Float]
        let to: [Float]
        let fromPreamp: Float
        let toPreamp: Float
        let start: TimeInterval
        let duration: TimeInterval
    }
    private var ramp: Ramp?

    var summary: String {
        "output \"\(outputName)\" [\(outputProfileName)] | \(Int(sampleRate)) Hz | \(channelCount) ch | tap muted → AVAudioUnitEQ (\(bandCount) bands) → limiter → output"
    }

    var currentFirstBandGain: Float { currentGains.first ?? 0 }
    var correctionFirstBand: Float { correctionGains.first ?? 0 }
    /// Current applied gains (post-ramp) for all bands — used by the manual EQ sliders.
    var currentBandGains: [Float] { currentGains }
    var currentPreampValue: Float { currentPreamp }
    /// Which kind of output device we're on (builtinSpeaker / headphone / other).
    private(set) var outputProfileName = "other"
    /// Baseline added on top of preset + correction (e.g. Apple「小型扬声器」for built-in speakers).
    private var deviceBaselineGains = [Float](repeating: 0, count: EQPreset.bandFrequencies.count)
    var isRamping: Bool { ramp != nil }

    // MARK: Start / stop

    func start() throws {
        guard !isRunning else { return }

        var didStart = false
        defer { if !didStart { teardown() } }

        // 1. Output device
        let outputDevice = try defaultOutputDeviceID()
        outputDeviceID = outputDevice
        outputName = try deviceStringProperty(outputDevice, kAudioDevicePropertyDeviceNameCFString, "device name")
        let outputUID = try deviceStringProperty(outputDevice, kAudioDevicePropertyDeviceUID, "device UID")
        // Output-device profile → baseline EQ (built-in speakers get Apple「小型扬声器」,
        // headphones / others stay neutral).
        let profile = OutputDeviceProfile.detect(deviceID: outputDevice, uid: outputUID, name: outputName)
        outputProfileName = profile.rawValue
        deviceBaselineGains = profile.baseline

        // 2. Device-scoped tap: all processes' audio DESTINED FOR the default output device,
        //    except ourselves. NOT a global tap: a global tap also captures audio going to
        //    *other* output devices — when another app (e.g. eqMac) takes the system audio,
        //    processes it and plays it to the real speaker, that playback got tapped again
        //    → feedback loop → runaway levels (+9 dBFS peak). Tying the tap to the output
        //    device breaks the loop.
        let myProcess = ownProcessAudioObjectID()
        ownProcessObjectID = myProcess
        let excluded: [AudioObjectID] = myProcess != kAudioObjectUnknown ? [myProcess] : []
        let tapDescription = CATapDescription(
            excludingProcesses: excluded,
            deviceUID: outputUID,
            stream: 0
        )
        let tapUUID = UUID()
        tapDescription.uuid = tapUUID
        tapDescription.name = "EqDemo"
        tapDescription.muteBehavior = .muted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        try caCheck(AudioHardwareCreateProcessTap(tapDescription, &newTapID), "AudioHardwareCreateProcessTap")
        tapID = newTapID

        // 3. Tap stream format
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var tapFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try caCheck(
            AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &formatSize, &tapFormat),
            "kAudioTapPropertyFormat"
        )
        channelCount = max(Int(tapFormat.mChannelsPerFrame), 1)
        let nonInterleaved = (tapFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        tapFormatSummary = "tap fmt: \(fourCC(tapFormat.mFormatID)) flags=0x\(String(tapFormat.mFormatFlags, radix: 16)) "
            + "ch=\(tapFormat.mChannelsPerFrame) bits=\(tapFormat.mBitsPerChannel) "
            + "bytesPerFrame=\(tapFormat.mBytesPerFrame) rate=\(tapFormat.mSampleRate) interleaved=\(!nonInterleaved)"

        // 4. Prefer the output device's nominal rate (the aggregate makes both sides agree)
        var rateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceRate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(outputDevice, &rateAddress, 0, nil, &rateSize, &deviceRate)
        sampleRate = deviceRate > 0
            ? deviceRate
            : (tapFormat.mSampleRate > 0 ? tapFormat.mSampleRate : 48000)

        // 5. Private aggregate device: tap as input + output sub-device
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "EqDemo-Aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tapUUID.uuidString,
            ]],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        try caCheck(
            AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &newAggregateID),
            "AudioHardwareCreateAggregateDevice"
        )
        aggregateID = newAggregateID

        // Wait until the aggregate is alive (up to ~3 s)
        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for _ in 0..<30 {
            var alive: UInt32 = 0
            var aliveSize = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(aggregateID, &aliveAddress, 0, nil, &aliveSize, &alive)
            if alive != 0 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }

        // 6. Ring buffer + AVAudioEngine graph: source → EQ → limiter → real output device
        let newRing = RingBuffer(capacityFrames: Int(sampleRate * 0.5), channels: channelCount)
        ring = newRing
        rtRing = newRing
        rtChannels = channelCount
        rtFramesCaptured = 0
        rtFramesRendered = 0
        rtEnergySum = 0
        rtEnergyCount = 0

        // 4 s mono ring for the per-song spectral analysis
        let newAnalysisRing = RingBuffer(capacityFrames: Int(sampleRate * 4), channels: 1)
        analysisRing = newAnalysisRing
        rtAnalysisRing = newAnalysisRing

        let avEngine = AVAudioEngine()

        // Pin AVAudioEngine's output to the real hardware device. Without this, audio goes to
        // the default output, which our muted tap is silencing.
        var hardwareDevice = outputDevice
        if let outputAU = avEngine.outputNode.audioUnit {
            AudioUnitSetProperty(
                outputAU,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &hardwareDevice,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: AVAudioChannelCount(channelCount)
        ) else {
            throw AudioChainError(message: "could not create AVAudioFormat")
        }

        let source = AVAudioSourceNode(format: format, renderBlock: sourceRenderBlock)
        sourceNode = source

        let eq = AVAudioUnitEQ(numberOfBands: bandCount)
        for (index, band) in eq.bands.enumerated() where index < bandCount {
            band.filterType = .parametric
            band.frequency = EQPreset.bandFrequencies[index]
            band.bandwidth = 1.0
            band.gain = 0
            band.bypass = false
        }
        eq.globalGain = 0
        eqNode = eq
        // On a (re)start snap straight to the current effective target (base preset + correction)
        // so a stop mid-ramp can never resume stuck at an intermediate gain.
        // Preamp starts at −60 dB and fades in after start (see end of start()) — starting the
        // tap otherwise pops because the waveform begins abruptly.
        let target = effectiveTarget()
        ramp = nil
        currentGains = target.gains
        currentPreamp = -60
        pushCurrentGains()

        let limiterDescription = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let limiter = AVAudioUnitEffect(audioComponentDescription: limiterDescription)
        limiterNode = limiter

        avEngine.attach(source)
        avEngine.attach(eq)
        avEngine.attach(limiter)
        avEngine.connect(source, to: eq, format: format)
        avEngine.connect(eq, to: limiter, format: format)
        // Through mainMixerNode so we can install a tap and meter the post-EQ/limiter signal.
        // mainMixerNode's default output is 44.1 kHz — connect it to outputNode explicitly
        // with our format, otherwise the engine renders at 44.1k and resamples twice.
        avEngine.connect(limiter, to: avEngine.mainMixerNode, format: format)
        avEngine.connect(avEngine.mainMixerNode, to: avEngine.outputNode, format: format)

        rtOutEnergySum = 0
        rtOutCount = 0
        rtOutPeak = 0
        rtOutClipCount = 0
        rtOutFrames = 0

        avEngine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            let channelCount = Int(buffer.format.channelCount)
            let frames = Int(buffer.frameLength)
            var sum: Float = 0
            var peak = rtOutPeak
            var clip = rtOutClipCount
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for frame in 0..<frames {
                    let value = samples[frame]
                    sum += value * value
                    let magnitude = abs(value)
                    if magnitude > peak { peak = magnitude }
                    if magnitude >= 1.0 { clip += 1 }
                }
            }
            rtOutEnergySum += sum
            rtOutCount += frames * channelCount
            rtOutPeak = peak
            rtOutClipCount = clip
            rtOutFrames += frames
        }

        try avEngine.start()
        engine = avEngine

        // 7. IOProc on the aggregate device: drain the tapped audio into the ring, write silence back.
        let ioBlock: AudioDeviceIOBlock = { _, inputData, _, outputData, _ in
            guard let ring = rtRing else { return }
            let inputList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            let channels = max(rtChannels, 1)
            for index in 0..<inputList.count {
                guard let data = inputList[index].mData else { continue }
                let count = Int(inputList[index].mDataByteSize) / MemoryLayout<Float>.size
                guard count > 0 else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                ring.write(samples, count: count)
                if index == 0 { feedAnalysis(samples, count: count, channels: channels) }

                var sum: Float = 0
                var peak: Float = rtPeak
                for i in 0..<count {
                    let value = samples[i]
                    sum += value * value
                    let magnitude = abs(value)
                    if magnitude > peak { peak = magnitude }
                }
                rtEnergySum += sum
                rtEnergyCount += count
                rtPeak = peak
                rtFramesCaptured += count / channels
            }
            let outputList = UnsafeMutableAudioBufferListPointer(outputData)
            for index in 0..<outputList.count {
                if let data = outputList[index].mData {
                    memset(data, 0, Int(outputList[index].mDataByteSize))
                }
            }
        }

        var newProcID: AudioDeviceIOProcID?
        try caCheck(
            AudioDeviceCreateIOProcIDWithBlock(&newProcID, aggregateID, nil, ioBlock),
            "AudioDeviceCreateIOProcIDWithBlock"
        )
        ioProcID = newProcID
        try caCheck(AudioDeviceStart(aggregateID, newProcID), "AudioDeviceStart")

        isRunning = true
        didStart = true

        // Fade in from silence (80 ms) so starting the tap doesn't pop.
        ramp = Ramp(from: currentGains, to: currentGains, fromPreamp: -60, toPreamp: target.preamp,
                    start: ProcessInfo.processInfo.systemUptime, duration: 0.08)
    }

    func stop() {
        fadeOut(seconds: 0.06)
        teardown()
        isRunning = false
        ramp = nil   // a stopped chain is not "ramping" (also silences the [ramp] trace)
    }

    /// Ramp the master gain down to silence and wait for it (blocking ≤ ~0.1 s).
    /// Run right before teardown so stopping the chain doesn't cut the waveform mid-sample.
    private func fadeOut(seconds: Double) {
        guard isRunning, eqNode != nil else { return }
        ramp = Ramp(from: currentGains, to: currentGains,
                    fromPreamp: currentPreamp, toPreamp: -60,
                    start: ProcessInfo.processInfo.systemUptime, duration: seconds)
        let deadline = Date().addingTimeInterval(seconds + 0.05)
        while ramp != nil, Date() < deadline {
            advanceRamp()
            usleep(6_000)
        }
        eqNode?.globalGain = -60
        currentPreamp = -60
    }

    /// Idempotent teardown. Destroys the tap LAST and unconditionally: while a `.muted` tap
    /// exists it silences the whole system, so a half-started chain must never leak it.
    private func teardown() {
        if let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
            ioProcID = nil
        }

        engine?.mainMixerNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        eqNode = nil
        limiterNode = nil
        sourceNode = nil
        ring = nil
        rtRing = nil
        analysisRing = nil
        rtAnalysisRing = nil

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: Preset application (with optional smooth ramp)

    /// Genre preset chosen for the track. The per-song spectral correction is kept
    /// and re-applied on top of the new preset.
    func setPreset(_ preset: EQPreset, rampSeconds: Double) {
        guard preset.gains.count == bandCount else { return }
        basePreset = preset
        activePresetName = preset.name
        rampToTarget(rampSeconds: rampSeconds)
    }

    /// Per-song correction (dB per band, added on top of the genre preset).
    func setCorrection(_ correction: [Float], rampSeconds: Double) {
        guard correction.count == bandCount else { return }
        correctionGains = correction
        rampToTarget(rampSeconds: rampSeconds)
    }

    private func effectiveTarget() -> (gains: [Float], preamp: Float) {
        // The manual preset is absolute (what the sliders show is what you get) → no
        // device baseline on top, otherwise e.g. +5.0 would become +8.0 on built-in speakers.
        let manual = basePreset.name == "manual"
        var gains = [Float](repeating: 0, count: bandCount)
        for i in 0..<bandCount {
            let baseline = manual ? 0 : deviceBaselineGains[i]
            gains[i] = max(-12, min(12, basePreset.gains[i] + correctionGains[i] + baseline))
        }
        return (gains, basePreset.preamp)
    }

    private func rampToTarget(rampSeconds: Double) {
        let target = effectiveTarget()
        if rampSeconds <= 0.001 {
            ramp = nil
            currentGains = target.gains
            currentPreamp = target.preamp
            pushCurrentGains()
        } else {
            ramp = Ramp(
                from: currentGains,
                to: target.gains,
                fromPreamp: currentPreamp,
                toPreamp: target.preamp,
                start: ProcessInfo.processInfo.systemUptime,
                duration: rampSeconds
            )
        }
    }

    /// Call from the main loop every ~16 ms; interpolates gains toward the target preset.
    func advanceRamp() {
        guard let ramp, let eq = eqNode else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - ramp.start
        let t = min(max(elapsed / ramp.duration, 0), 1)
        let eased = Float(t * t * (3 - 2 * t))   // smoothstep

        for index in 0..<bandCount {
            let value = ramp.from[index] + (ramp.to[index] - ramp.from[index]) * eased
            currentGains[index] = value
            eq.bands[index].gain = value
        }
        currentPreamp = ramp.fromPreamp + (ramp.toPreamp - ramp.fromPreamp) * eased
        eq.globalGain = currentPreamp

        if t >= 1 {
            currentGains = ramp.to
            currentPreamp = ramp.toPreamp
            pushCurrentGains()
            self.ramp = nil
        }
    }

    private func pushCurrentGains() {
        guard let eq = eqNode else { return }
        for index in 0..<bandCount {
            eq.bands[index].gain = currentGains[index]
        }
        eq.globalGain = currentPreamp
    }

    // MARK: Per-song analysis feed

    /// Drains the mono analysis ring — everything captured since the last call (up to 4 s).
    func takeAnalysisAudio() -> [Float] {
        guard let ring = analysisRing else { return [] }
        let maxFrames = Int(sampleRate * 4)
        var buffer = [Float](repeating: 0, count: maxFrames)
        let got = buffer.withUnsafeMutableBufferPointer { pointer -> Int in
            guard let base = pointer.baseAddress else { return 0 }
            return ring.read(base, count: maxFrames)
        }
        return Array(buffer[0..<got])
    }

    // MARK: Output-device change detection

    /// True when the system's default output device — or that device's nominal sample rate —
    /// differs from what this chain was built against.
    func systemOutputChanged() -> Bool {
        guard isRunning else { return false }
        guard let current = try? defaultOutputDeviceID() else { return false }
        if current != outputDeviceID { return true }
        if let rate = Self.nominalSampleRate(of: current), rate > 0, abs(rate - sampleRate) > 1 { return true }
        return false
    }

    private static func nominalSampleRate(of device: AudioObjectID) -> Float64? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? rate : nil
    }

    /// Rebuild the chain against the current default output device.
    @discardableResult
    func restart() -> Bool {
        stop()
        do {
            try start()
            lastError = nil
            return true
        } catch {
            lastError = "\(error)"
            return false
        }
    }

    // MARK: Meter (proof that audio is actually flowing)

    struct Meter {
        let frames: Int
        let renderedFrames: Int
        let rmsDBFS: Float
        let peakDBFS: Float
        // output side (tapped after EQ + limiter)
        let outFrames: Int
        let outRMSDBFS: Float
        let outPeakDBFS: Float
        let clipCount: Int
    }

    func takeMeter() -> Meter {
        let frames = rtFramesCaptured
        let rendered = rtFramesRendered
        let energy = rtEnergySum
        let count = rtEnergyCount
        let peak = rtPeak
        rtFramesCaptured = 0
        rtFramesRendered = 0
        rtEnergySum = 0
        rtEnergyCount = 0
        rtPeak = 0

        let outFrames = rtOutFrames
        let outEnergy = rtOutEnergySum
        let outCount = rtOutCount
        let outPeak = rtOutPeak
        let clip = rtOutClipCount
        rtOutFrames = 0
        rtOutEnergySum = 0
        rtOutCount = 0
        rtOutPeak = 0
        rtOutClipCount = 0

        let rms: Float = count > 0 ? sqrt(energy / Float(count)) : 0
        let rmsDB: Float = rms > 1e-7 ? 20 * log10(rms) : -120
        let peakDB: Float = peak > 1e-7 ? 20 * log10(peak) : -120
        let outRMS: Float = outCount > 0 ? sqrt(outEnergy / Float(outCount)) : 0
        let outRMSDB: Float = outRMS > 1e-7 ? 20 * log10(outRMS) : -120
        let outPeakDB: Float = outPeak > 1e-7 ? 20 * log10(outPeak) : -120
        return Meter(
            frames: frames, renderedFrames: rendered, rmsDBFS: rmsDB, peakDBFS: peakDB,
            outFrames: outFrames, outRMSDBFS: outRMSDB, outPeakDBFS: outPeakDB, clipCount: clip
        )
    }
}
