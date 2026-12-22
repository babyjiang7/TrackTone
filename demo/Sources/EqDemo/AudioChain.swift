import AudioToolbox
import AVFAudio
import CoreAudio
import Foundation
import AtomicSupport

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

/// C11 atomics used by the realtime data path. The backing storage is allocated
/// and destroyed on lifecycle/control threads. The callback only invokes operations
/// that are wait-free at this layer and performs no allocation or blocking.
private final class AtomicInt64Box {
    private let storage: AtomicInt64

    init(_ initialValue: Int64 = 0) {
        guard let storage = atomic_int64_create(initialValue) else {
            fatalError("unable to allocate atomic storage")
        }
        self.storage = storage
    }

    deinit { atomic_int64_destroy(storage) }

    @inline(__always) var pointer: AtomicInt64 { storage }
}

@inline(__always) private func atomicLoad(_ value: AtomicInt64Box) -> Int64 {
    atomic_int64_load(value.pointer)
}

@inline(__always) private func atomicStore(_ value: AtomicInt64Box, _ newValue: Int64) {
    atomic_int64_store(value.pointer, newValue)
}

@inline(__always) private func atomicExchange(_ value: AtomicInt64Box, _ newValue: Int64) -> Int64 {
    atomic_int64_exchange(value.pointer, newValue)
}

@inline(__always) private func atomicFetchAdd(_ value: AtomicInt64Box, _ delta: Int64) -> Int64 {
    atomic_int64_fetch_add(value.pointer, delta)
}

@inline(__always) private func atomicCompareExchange(_ value: AtomicInt64Box, _ expected: inout Int64, _ desired: Int64) -> Bool {
    atomic_int64_compare_exchange(value.pointer, &expected, desired)
}

/// Producer = Core Audio IOProc thread, consumer = AVAudioEngine render thread.
/// Indices are monotonic atomic counters. Each side owns its index and only reads
/// the other one atomically, so there is no lock, allocation, or blocking in either
/// realtime callback. One element is reserved to distinguish full from empty.
final class RingBuffer {
    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = AtomicInt64Box()
    private let readIndex = AtomicInt64Box()
    private let underrunCount = AtomicInt64Box()
    private let overflowCount = AtomicInt64Box()

    init(capacityFrames: Int, channels: Int) {
        capacity = max(2, capacityFrames * max(channels, 1) + 1)
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    func write(_ source: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        let write = atomicLoad(writeIndex)
        let read = atomicLoad(readIndex)
        let free = max(0, capacity - 1 - Int(write - read))
        let toWrite = min(count, free)
        if toWrite < count { _ = atomicFetchAdd(overflowCount, Int64(count - toWrite)) }
        guard toWrite > 0 else { return }

        var remaining = toWrite
        var offset = 0
        var cursor = write
        while remaining > 0 {
            let index = Int(cursor % Int64(capacity))
            let chunk = min(remaining, capacity - index)
            storage.advanced(by: index).update(from: source.advanced(by: offset), count: chunk)
            cursor += Int64(chunk)
            offset += chunk
            remaining -= chunk
        }
        atomicStore(writeIndex, cursor)
    }

    func read(_ destination: UnsafeMutablePointer<Float>, count: Int, recordUnderrun: Bool = true) -> Int {
        guard count > 0 else { return 0 }
        let read = atomicLoad(readIndex)
        let write = atomicLoad(writeIndex)
        let available = max(0, Int(write - read))
        let toRead = min(count, available)
        if recordUnderrun, toRead < count {
            _ = atomicFetchAdd(underrunCount, Int64(count - toRead))
        }
        guard toRead > 0 else { return 0 }

        var remaining = toRead
        var offset = 0
        var cursor = read
        while remaining > 0 {
            let index = Int(cursor % Int64(capacity))
            let chunk = min(remaining, capacity - index)
            destination.advanced(by: offset).update(from: storage.advanced(by: index), count: chunk)
            cursor += Int64(chunk)
            offset += chunk
            remaining -= chunk
        }
        atomicStore(readIndex, cursor)
        return toRead
    }

    /// Drops all queued samples without touching the realtime producer/consumer path.
    /// The main thread uses this at song/lifecycle boundaries.
    func clear() {
        let write = atomicLoad(writeIndex)
        atomicStore(readIndex, write)
        atomicStore(underrunCount, 0)
        atomicStore(overflowCount, 0)
    }

    func takeUnderrunCount() -> Int { Int(atomicExchange(underrunCount, 0)) }
    func takeOverflowCount() -> Int { Int(atomicExchange(overflowCount, 0)) }
}

// MARK: - Realtime globals (touched from the Core Audio IO thread)

private nonisolated(unsafe) var rtRing: RingBuffer?
private nonisolated(unsafe) var rtAnalysisRing: RingBuffer?
private nonisolated(unsafe) var rtChannels: Int = 2
private nonisolated(unsafe) var rtScratch: UnsafeMutablePointer<Float>?
private nonisolated(unsafe) var rtScratchCapacity = 0
private nonisolated(unsafe) var rtMonoScratch: UnsafeMutablePointer<Float>?
private nonisolated(unsafe) var rtMonoScratchCapacity = 0
private nonisolated(unsafe) let rtCallbackGeneration = AtomicInt64Box()
private nonisolated(unsafe) let rtAnalysisCaptureEnabled = AtomicInt64Box(1)

/// Meter writes use CAS on the bit representation of Float values. take() exchanges
/// each field with zero, giving the main thread a complete interval snapshot without
/// clearing a value that the audio thread has just added.
private final class RealtimeMeter {
    private let framesCaptured = AtomicInt64Box()
    private let framesRendered = AtomicInt64Box()
    private let energyBits = AtomicInt64Box()
    private let energyCount = AtomicInt64Box()
    private let peakBits = AtomicInt64Box()
    private let outEnergyBits = AtomicInt64Box()
    private let outCount = AtomicInt64Box()
    private let outPeakBits = AtomicInt64Box()
    private let outClipCount = AtomicInt64Box()
    private let outFrames = AtomicInt64Box()

    @inline(__always) private func addFloat(_ field: AtomicInt64Box, _ value: Float) {
        while true {
            let oldBits = atomicLoad(field)
            let old = Float(bitPattern: UInt32(truncatingIfNeeded: oldBits))
            var expected = oldBits
            let newBits = Int64(Int32(bitPattern: (old + value).bitPattern))
            if atomicCompareExchange(field, &expected, newBits) { return }
        }
    }

    @inline(__always) private func maxFloat(_ field: AtomicInt64Box, _ value: Float) {
        while true {
            let oldBits = atomicLoad(field)
            let old = Float(bitPattern: UInt32(truncatingIfNeeded: oldBits))
            if value <= old { return }
            var expected = oldBits
            if atomicCompareExchange(field, &expected, Int64(Int32(bitPattern: value.bitPattern))) { return }
        }
    }

    func reset() {
        atomicStore(framesCaptured, 0); atomicStore(framesRendered, 0)
        atomicStore(energyBits, 0); atomicStore(energyCount, 0); atomicStore(peakBits, 0)
        atomicStore(outEnergyBits, 0); atomicStore(outCount, 0); atomicStore(outPeakBits, 0)
        atomicStore(outClipCount, 0); atomicStore(outFrames, 0)
    }

    func addInput(frames: Int, energy: Float, count: Int, peak: Float) {
        _ = atomicFetchAdd(framesCaptured, Int64(frames))
        addFloat(energyBits, energy); _ = atomicFetchAdd(energyCount, Int64(count)); maxFloat(peakBits, peak)
    }
    func addRendered(frames: Int) { _ = atomicFetchAdd(framesRendered, Int64(frames)) }
    func addOutput(frames: Int, energy: Float, count: Int, peak: Float, clips: Int) {
        _ = atomicFetchAdd(outFrames, Int64(frames)); addFloat(outEnergyBits, energy)
        _ = atomicFetchAdd(outCount, Int64(count)); maxFloat(outPeakBits, peak)
        _ = atomicFetchAdd(outClipCount, Int64(clips))
    }

    func take() -> (frames: Int, rendered: Int, energy: Float, count: Int, peak: Float,
                   outFrames: Int, outEnergy: Float, outCount: Int, outPeak: Float, clips: Int) {
        func takeFloat(_ field: AtomicInt64Box) -> Float {
            Float(bitPattern: UInt32(truncatingIfNeeded: atomicExchange(field, 0)))
        }
        return (Int(atomicExchange(framesCaptured, 0)), Int(atomicExchange(framesRendered, 0)),
                takeFloat(energyBits), Int(atomicExchange(energyCount, 0)), takeFloat(peakBits),
                Int(atomicExchange(outFrames, 0)), takeFloat(outEnergyBits), Int(atomicExchange(outCount, 0)),
                takeFloat(outPeakBits), Int(atomicExchange(outClipCount, 0)))
    }
}

private nonisolated(unsafe) let rtMeter = RealtimeMeter()

// Mono ring for the per-song spectral analysis (fed by the IOProc, drained by the main loop)

/// Downmix one interleaved stereo block to mono and append it to the analysis ring.
private func feedAnalysis(_ samples: UnsafePointer<Float>, count: Int, channels: Int, ring analysisRing: RingBuffer, generation: Int64) {
    guard atomicLoad(rtAnalysisCaptureEnabled) != 0 else { return }
    guard atomicLoad(rtCallbackGeneration) == generation else { return }
    guard channels > 0 else { return }
    let frames = count / channels
    guard frames > 0 else { return }
    guard frames <= rtMonoScratchCapacity, let mono = rtMonoScratch else {
        return
    }
    let scale = 1 / Float(channels)
    for frame in 0..<frames {
        var sum: Float = 0
        let base = frame * channels
        for channel in 0..<channels { sum += samples[base + channel] }
        mono[frame] = sum * scale
    }
    guard atomicLoad(rtCallbackGeneration) == generation else { return }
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
    ring: RingBuffer,
    generation: Int64,
    _: UnsafeMutablePointer<ObjCBool>,
    _: UnsafePointer<AudioTimeStamp>,
    frameCount: AVAudioFrameCount,
    audioBufferList: UnsafeMutablePointer<AudioBufferList>
) -> OSStatus {
    let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
    if atomicLoad(rtCallbackGeneration) != generation {
        for buffer in buffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        return noErr
    }
    let frames = Int(frameCount)
    let channels = max(rtChannels, 1)

    guard frames > 0 else {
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
    guard let scratch = rtScratch, rtScratchCapacity >= needed else {
        for buffer in buffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        return noErr
    }

    let got = ring.read(scratch, count: needed)
    if got < needed {
        scratch.advanced(by: got).initialize(repeating: 0, count: needed - got)
    }
    rtMeter.addRendered(frames: frames)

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
    private(set) var outputUID = ""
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
    /// Baseline added on top of preset + correction for the detected output profile.
    private var deviceBaselineGains = [Float](repeating: 0, count: EQPreset.bandFrequencies.count)
    var isRamping: Bool { ramp != nil }

    // MARK: Start / stop

    func start() throws {
        guard !isRunning else { return }

        let generation = atomicLoad(rtCallbackGeneration) + 1
        atomicStore(rtCallbackGeneration, generation)
        var didStart = false
        defer { if !didStart { teardown() } }

        // 1. Output device
        let outputDevice = try defaultOutputDeviceID()
        outputDeviceID = outputDevice
        outputName = try deviceStringProperty(outputDevice, kAudioDevicePropertyDeviceNameCFString, "device name")
        let outputUID = try deviceStringProperty(outputDevice, kAudioDevicePropertyDeviceUID, "device UID")
        self.outputUID = outputUID
        // Output-device profile → baseline EQ. Built-in speakers stay neutral because
        // Apple already tunes that hardware. Headphones use the configured headphone curve.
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

        // Preallocate callback scratch buffers before the realtime callbacks can run.
        // The callbacks never need to allocate or grow these buffers in normal operation.
        let renderScratchCapacity = max(262_144, Int(sampleRate) * channelCount)
        if rtScratch == nil {
            rtScratch = .allocate(capacity: renderScratchCapacity)
            rtScratch?.initialize(repeating: 0, count: renderScratchCapacity)
            rtScratchCapacity = renderScratchCapacity
        }
        let analysisScratchCapacity = max(65_536, Int(sampleRate))
        if rtMonoScratch == nil {
            rtMonoScratch = .allocate(capacity: analysisScratchCapacity)
            rtMonoScratch?.initialize(repeating: 0, count: analysisScratchCapacity)
            rtMonoScratchCapacity = analysisScratchCapacity
        }
        rtMeter.reset()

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

            // Capture the ring strongly in the render closure. This keeps the old ring alive
        // until the engine releases its render block during teardown/restart.
        let sourceRing = newRing
        let source = AVAudioSourceNode(format: format, renderBlock: { flags, timestamp, frames, buffers in
            _ = sourceRing
            return sourceRenderBlock(ring: sourceRing, generation: generation, flags, timestamp, frameCount: frames, audioBufferList: buffers)
        })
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

        rtMeter.reset()

        avEngine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            let channelCount = Int(buffer.format.channelCount)
            let frames = Int(buffer.frameLength)
            var sum: Float = 0
            var peak: Float = 0
            var clip = 0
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
            rtMeter.addOutput(frames: frames, energy: sum, count: frames * channelCount, peak: peak, clips: clip)
        }

        try avEngine.start()
        engine = avEngine

        // 7. IOProc on the aggregate device: drain the tapped audio into the ring, write silence back.
        let ioRing = newRing
        let ioAnalysisRing = newAnalysisRing
        let ioGeneration = generation
        let ioBlock: AudioDeviceIOBlock = { _, inputData, _, outputData, _ in
            guard atomicLoad(rtCallbackGeneration) == ioGeneration else { return }
            let ring = ioRing
            let inputList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            let channels = max(rtChannels, 1)
            for index in 0..<inputList.count {
                guard let data = inputList[index].mData else { continue }
                let count = Int(inputList[index].mDataByteSize) / MemoryLayout<Float>.size
                guard count > 0 else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                ring.write(samples, count: count)
                if index == 0 { feedAnalysis(samples, count: count, channels: channels, ring: ioAnalysisRing, generation: ioGeneration) }

                var sum: Float = 0
                var peak: Float = 0
                for i in 0..<count {
                    let value = samples[i]
                    sum += value * value
                    peak = max(peak, abs(value))
                }
                rtMeter.addInput(frames: count / channels, energy: sum, count: count, peak: peak)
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
        // Invalidate callbacks before teardown. A late IOProc/render callback can then
        // return without touching rings or scratch buffers from the old generation.
        let nextGeneration = atomicLoad(rtCallbackGeneration) + 1
        atomicStore(rtCallbackGeneration, nextGeneration)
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
        // Keep preallocated callback scratch alive across restart. A late render callback
        // must never observe a freed scratch pointer. The process exits with these buffers.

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

    /// Enables or disables analysis capture on the realtime IO callback.
    /// Disabling it also drops queued analysis samples on the control thread.
    func setAnalysisCaptureEnabled(_ enabled: Bool) {
        atomicStore(rtAnalysisCaptureEnabled, enabled ? 1 : 0)
        if !enabled { analysisRing?.clear() }
    }

    /// Drops captured analysis audio at a song or lifecycle boundary.
    /// This runs on the control thread. The ring itself remains lock-free for callbacks.
    func clearAnalysis() {
        analysisRing?.clear()
    }

    /// Drains the mono analysis ring — everything captured since the last call (up to 4 s).
    func takeAnalysisAudio() -> [Float] {
        guard let ring = analysisRing else { return [] }
        let maxFrames = Int(sampleRate * 4)
        var buffer = [Float](repeating: 0, count: maxFrames)
        let got = buffer.withUnsafeMutableBufferPointer { pointer -> Int in
            guard let base = pointer.baseAddress else { return 0 }
            // Draining a bounded analysis queue is not a realtime underrun. Only the
            // audio render consumer should contribute to the input underrun counter.
            return ring.read(base, count: maxFrames, recordUnderrun: false)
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

        // Built-in speakers and the 3.5 mm jack can share one AudioObjectID while
        // changing data source. Re-read UID, name and profile so the baseline and
        // menu label cannot remain stale after that switch.
        let currentUID: String
        let currentName: String
        do {
            currentUID = try deviceStringProperty(current, kAudioDevicePropertyDeviceUID, "device UID")
            currentName = try deviceStringProperty(current, kAudioDevicePropertyDeviceNameCFString, "device name")
        } catch {
            return true
        }
        if currentUID != outputUID { return true }
        let currentProfile = OutputDeviceProfile.detect(deviceID: current, uid: currentUID, name: currentName)
        if currentProfile.rawValue != outputProfileName { return true }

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
        let underrunCount: Int
        let overflowCount: Int
        let analysisOverflowCount: Int
    }

    func takeMeter() -> Meter {
        let snapshot = rtMeter.take()
        let frames = snapshot.frames
        let rendered = snapshot.rendered
        let energy = snapshot.energy
        let count = snapshot.count
        let peak = snapshot.peak
        let outFrames = snapshot.outFrames
        let outEnergy = snapshot.outEnergy
        let outCount = snapshot.outCount
        let outPeak = snapshot.outPeak
        let clip = snapshot.clips
        let inputUnderruns = ring?.takeUnderrunCount() ?? 0
        let inputOverflows = ring?.takeOverflowCount() ?? 0
        let analysisOverflows = analysisRing?.takeOverflowCount() ?? 0

        let rms: Float = count > 0 ? sqrt(energy / Float(count)) : 0
        let rmsDB: Float = rms > 1e-7 ? 20 * log10(rms) : -120
        let peakDB: Float = peak > 1e-7 ? 20 * log10(peak) : -120
        let outRMS: Float = outCount > 0 ? sqrt(outEnergy / Float(outCount)) : 0
        let outRMSDB: Float = outRMS > 1e-7 ? 20 * log10(outRMS) : -120
        let outPeakDB: Float = outPeak > 1e-7 ? 20 * log10(outPeak) : -120
        return Meter(
            frames: frames, renderedFrames: rendered, rmsDBFS: rmsDB, peakDBFS: peakDB,
            outFrames: outFrames, outRMSDBFS: outRMSDB, outPeakDBFS: outPeakDB, clipCount: clip,
            underrunCount: inputUnderruns, overflowCount: inputOverflows,
            analysisOverflowCount: analysisOverflows
        )
    }
}
