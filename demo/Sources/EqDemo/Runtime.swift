import CoreAudio
import Foundation

// MARK: - Options

struct Options {
    var seconds: Double = 0
    var preset: String? = nil
    var rampSeconds: Double = 0.25
    var pollSeconds: Double = 0.5
    var cycleSeconds: Double = 0
    var logPath: String? = nil
    var showHelp = false
    var analysisOn = true
    var lookupOn = true
    var observeAnalysis = false
    var targetSlope: Float? = nil
    var analysisCSV: String? = nil
    var restartAfter: Double = 0
    var selftestAnalyzer = false
    var selftestRing = false
    var selftestOverrides = false
    var selftestSettings = false
    var selftestResponse = false
    var selftestClick = false
    var selftestGenreMap = false
    var lookupArtist: String? = nil
    var lookupTitle: String? = nil
    var menubar = false
    var openEQWindow = false
    var eqWindowTest = false
}

// MARK: - Logging

func timestampString() -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm:ss"
    return formatter.string(from: Date())
}

var logHandle: FileHandle?

func log(_ message: String) {
    let line = "[\(timestampString())] \(message)"
    print(line)
    fflush(stdout)
    if let handle = logHandle, let data = (line + "\n").data(using: .utf8) {
        try? handle.write(contentsOf: data)
    }
}

// MARK: - Async genre lookup mailbox

/// Background lookup thread → main loop handoff (the main loop is a plain `while`, no run loop).
final class LookupMailbox {
    private let lock = NSLock()
    private var entries: [(token: Int, identity: String, result: GenreLookupResult?)] = []

    func post(token: Int, identity: String, result: GenreLookupResult?) {
        lock.lock()
        entries.append((token, identity, result))
        lock.unlock()
    }

    func take() -> [(token: Int, identity: String, result: GenreLookupResult?)] {
        lock.lock()
        let out = entries
        entries.removeAll()
        lock.unlock()
        return out
    }
}

// MARK: - Async now-playing probe mailbox

/// Background probe thread → main loop handoff. Keeps only the latest result
/// (a stale intermediate answer is never useful).
final class ProbeMailbox {
    private let lock = NSLock()
    private var hasValue = false
    private var latest: NowPlayingInfo??

    func post(_ info: NowPlayingInfo?) {
        lock.lock()
        latest = info
        hasValue = true
        lock.unlock()
    }

    /// nil = nothing new since last take; .some(nil) = probe says "nothing playing".
    func take() -> NowPlayingInfo?? {
        lock.lock()
        let out: NowPlayingInfo?? = hasValue ? latest : nil
        hasValue = false
        latest = nil
        lock.unlock()
        return out
    }
}

// MARK: - Runtime

/// All the demo logic, ticked from either the CLI loop or the menu-bar timer.
final class Runtime {
    let options: Options
    let chain = AudioChain()
    let overrides = OverrideStore()
    let settingsStore = SettingsStore()

    // user-togglable state
    var autoFollow: Bool
    var analysisOn: Bool
    var lookupOn: Bool
    /// User intent for the tap/EQ chain (false = "暂停 EQ，恢复原声"). The automatic
    /// restart-retry on device errors must NOT override this.
    private(set) var processingDesired = true

    private(set) var nowPlaying: NowPlayingInfo?
    private(set) var lookupStatus: String?
    private(set) var lastSpectral: SpectralResult?

    /// EMA-smoothed correction actually sent to the chain (nil = nothing applied yet).
    private var smoothedCorrection: [Float]?
    private var appliedCorrection: [Float]?

    /// Consecutive meter windows with an impossibly hot input (RMS > 0 dBFS) — runaway guard.
    private var runawayStreak = 0

    /// Manual EQ (10 sliders) switched the spectral analysis off; a preset pick re-enables it.
    private var manualTurnedOffAnalysis = false
    private var lastManualLog = Date.distantPast
    /// The persisted manual EQ curve (nil = not in manual mode) + its preamp.
    private(set) var manualGains: [Float]?
    private(set) var manualPreamp: Float = 0

    /// Remembered preset for the now-playing track (nil = none).
    var currentOverrideName: String? {
        guard let info = nowPlaying else { return nil }
        return overrides.preset(for: info)
    }

    /// Remembered preset for the now-playing artist (nil = none).
    var currentArtistOverrideName: String? {
        guard let info = nowPlaying else { return nil }
        return overrides.artistPreset(for: info)
    }

    /// Called whenever the observable state may have changed (menu bar refreshes from it).
    var onUpdate: (() -> Void)?

    private let mailbox = LookupMailbox()
    private let probeMailbox = ProbeMailbox()
    private var lookupToken = 0
    private var lookupIdentity = ""
    private var analysisWarmupUntil = Date.distantPast
    private var analysisWarmupFlushed = true
    private let analysisWarmupSeconds = 1.0
    private var lastPoll = Date.distantPast
    private var lastMeter = Date()
    private var lastAnalysisDate = Date()
    private var lastDeviceCheck = Date.distantPast
    private var lastIdentity = ""
    private var lastCycle = Date()
    private var lastRampTrace = Date.distantPast
    private var forcedRestartDone = false
    private var cycleIndex = 0
    private let cycleOrder = ["flat", "pop", "rock", "edm", "hiphop", "jazz", "classical", "rnb", "vocal"]
    private let startTime = Date()

    private var csvHandle: FileHandle?
    private var csvHeaderWritten = false

    init(options: Options) {
        self.options = options
        let saved = settingsStore.settings
        self.autoFollow = (options.preset == nil && options.cycleSeconds <= 0) ? saved.autoFollow : false
        self.analysisOn = options.analysisOn && saved.analysisOn
        self.lookupOn = options.lookupOn
        self.manualGains = saved.manualGains
        self.manualPreamp = saved.manualPreamp ?? 0
    }

    private func persistSettings() {
        settingsStore.update(SettingsStore.Settings(
            autoFollow: autoFollow,
            analysisOn: analysisOn,
            manualGains: manualGains,
            manualPreamp: manualGains == nil ? nil : manualPreamp))
    }

    /// EMA over the per-band correction (α = 0.3) so a noisy single analysis cannot swing the EQ.
    private func smoothCorrection(_ raw: [Float]) -> [Float] {
        if var smoothed = smoothedCorrection, smoothed.count == raw.count {
            for i in 0..<smoothed.count {
                smoothed[i] = 0.3 * raw[i] + 0.7 * smoothed[i]
            }
            smoothedCorrection = smoothed
        } else {
            smoothedCorrection = raw
        }
        return smoothedCorrection ?? raw
    }

    var shouldExit: Bool {
        options.seconds > 0 && Date().timeIntervalSince(startTime) >= options.seconds
    }

    // MARK: Lifecycle

    func start() throws {
        try chain.start()
        chain.setAnalysisCaptureEnabled(analysisOn)
        log("chain: \(chain.summary)")
        log(chain.tapFormatSummary)
        log("tap excludes own process object: \(chain.ownProcessObjectID) \(chain.ownProcessObjectID == kAudioObjectUnknown ? "(UNKNOWN — our own output would be re-tapped!)" : "(ok)")")
        log("initial switches: autoFollow=\(autoFollow) analysisOn=\(analysisOn)")
        if let forced = options.preset {
            if let preset = Presets.named(forced) {
                chain.setPreset(preset, rampSeconds: 0)
                log("forced preset \"\(preset.name)\" (no ramp)")
            } else {
                log("unknown preset \"\(forced)\"; available: \(Presets.all.keys.sorted().joined(separator: ", "))")
            }
        } else if let saved = manualGains, saved.count == EQPreset.bandFrequencies.count {
            // Restore the manual EQ curve from the previous session.
            chain.setPreset(EQPreset(name: "manual", gains: saved, preamp: manualPreamp), rampSeconds: 0)
            log("↺ restored 手动 EQ from settings: "
                + saved.map { String(format: "%+.1f", $0) }.joined(separator: " ")
                + String(format: " | preamp %+.1f", manualPreamp))
        }
        if let path = options.analysisCSV {
            FileManager.default.createFile(atPath: path, contents: nil)
            csvHandle = FileHandle(forWritingAtPath: path)
        }
        onUpdate?()
    }

    func stop() {
        persistSettings()   // make sure the last throttled manual-EQ change is on disk
        invalidateLookup()
        chain.setAnalysisCaptureEnabled(false)
        chain.clearAnalysis()
        chain.stop()
        onUpdate?()
    }

    private func invalidateLookup() {
        lookupToken &+= 1
        lookupIdentity = ""
        lookupStatus = nil
    }

    // MARK: Menu-bar controls

    func selectPreset(_ name: String) {
        guard let preset = Presets.named(name) else { return }
        // Leaving manual mode: re-enable the spectral correction the sliders had switched off,
        // and forget the saved manual curve (a restart should come back to the preset).
        if manualTurnedOffAnalysis {
            manualTurnedOffAnalysis = false
            setAnalysisOn(true)
        }
        if manualGains != nil {
            manualGains = nil
            manualPreamp = 0
            persistSettings()
        }
        chain.setPreset(preset, rampSeconds: options.rampSeconds)
        if let info = nowPlaying {
            // Feedback loop: remember this choice for the track; keep auto-follow as it was
            // so the *next* track still follows normally.
            overrides.remember(preset: name, for: info)
            log("⌘ manual preset → \"\(preset.name)\"（记住给「\(info.display)」）")
        } else {
            autoFollow = false
            log("⌘ manual preset → \"\(preset.name)\"（没在放歌 → auto follow off）")
        }
        onUpdate?()
    }

    /// Forget the remembered preset for the currently playing track.
    func forgetCurrentOverride() {
        guard let info = nowPlaying else { return }
        overrides.forget(info)
        log("⌘ 忘掉「\(info.display)」的 preset 记忆")
        onUpdate?()
    }

    /// "这位歌手以后都用当前这个 preset".
    func rememberArtistCurrentPreset() {
        guard let info = nowPlaying else { return }
        let name = chain.activePresetName
        overrides.rememberArtist(preset: name, for: info)
        log("⌘ 记住：\(info.artist) 以后都用「\(Presets.displayName(name))」")
        onUpdate?()
    }

    func forgetArtistOverride() {
        guard let info = nowPlaying else { return }
        overrides.forgetArtist(info)
        log("⌘ 忘掉 \(info.artist) 的 preset 记忆")
        onUpdate?()
    }

    func setAutoFollow(_ on: Bool) {
        autoFollow = on
        invalidateLookup()
        chain.clearAnalysis()
        smoothedCorrection = nil
        appliedCorrection = nil
        analysisWarmupUntil = Date().addingTimeInterval(analysisWarmupSeconds)
        if on {
            lastPoll = .distantPast
            lastIdentity = ""
        }
        log("⌘ auto follow = \(on)")
        persistSettings()
        onUpdate?()
    }

    func setAnalysisOn(_ on: Bool) {
        analysisOn = on
        chain.setAnalysisCaptureEnabled(on)
        chain.clearAnalysis()
        lastSpectral = nil
        smoothedCorrection = nil
        appliedCorrection = nil
        if !on {
            chain.setCorrection([Float](repeating: 0, count: EQPreset.bandFrequencies.count), rampSeconds: 0.4)
            analysisWarmupUntil = .distantFuture
            analysisWarmupFlushed = true
        } else {
            analysisWarmupUntil = Date().addingTimeInterval(analysisWarmupSeconds)
            analysisWarmupFlushed = false
            lastAnalysisDate = Date()
        }
        log("⌘ analysis = \(on)")
        persistSettings()
        onUpdate?()
    }

    /// Manual EQ from the 10-slider window: temporary "manual" preset, auto-follow and
    /// spectral correction switched off so the hand-tuned gains stick. Saved to
    /// settings.json (manualGains / manualPreamp) so a restart restores the same curve.
    func applyManualGains(_ gains: [Float], preamp: Float = 0) {
        guard gains.count == EQPreset.bandFrequencies.count else { return }
        if autoFollow { setAutoFollow(false) }
        if analysisOn {
            manualTurnedOffAnalysis = true
            setAnalysisOn(false)
        }
        let clamped = gains.map { max(-12, min(12, $0)) }
        let clampedPreamp = max(-12, min(6, preamp))
        manualGains = clamped
        manualPreamp = clampedPreamp
        chain.setPreset(EQPreset(name: "manual", gains: clamped, preamp: clampedPreamp), rampSeconds: 0.12)
        if Date().timeIntervalSince(lastManualLog) > 0.3 {
            lastManualLog = Date()
            log("⌘ 手动 EQ → " + clamped.map { String(format: "%+.1f", $0) }.joined(separator: " ")
                + String(format: " | preamp %+.1f", clampedPreamp))
            persistSettings()
        }
        onUpdate?()
    }

    func setProcessing(_ on: Bool) {
        processingDesired = on
        if on {
            if !chain.isRunning {
                do {
                    try chain.start()
                    log("⌘ processing on: \(chain.summary)")
                } catch {
                    log("⌘ processing on failed: \(error)")
                }
            }
        } else {
            chain.stop()
            log("⌘ processing off（原声）")
        }
        onUpdate?()
    }

    // MARK: One tick (~16 ms)

    /// A probe result arrived (nil = nothing playing) — same logic that used to run inline.
    private func handleNowPlaying(_ info: NowPlayingInfo?) {
        if let info = info {
            if info.identity != lastIdentity {
                lastIdentity = info.identity
                nowPlaying = info
                invalidateLookup()
                lookupIdentity = info.identity
                chain.clearAnalysis()
                smoothedCorrection = nil
                appliedCorrection = nil
                analysisWarmupUntil = Date().addingTimeInterval(analysisWarmupSeconds)
                analysisWarmupFlushed = false
                if autoFollow {
                    lookupStatus = nil
                    if let remembered = overrides.preset(for: info),
                       let preset = Presets.named(remembered) {
                        // Feedback loop: the user picked this preset for this track before.
                        chain.setPreset(preset, rampSeconds: options.rampSeconds)
                        log("♪ \(info.display)  → preset \"\(preset.name)\"（来自记忆）")
                    } else if let remembered = overrides.artistPreset(for: info),
                              let preset = Presets.named(remembered) {
                        chain.setPreset(preset, rampSeconds: options.rampSeconds)
                        log("♪ \(info.display)  → preset \"\(preset.name)\"（来自歌手记忆）")
                    } else {
                        let (preset, matched) = Presets.forGenre(info.genre, title: info.title)
                        chain.setPreset(preset, rampSeconds: options.rampSeconds)
                        let genreText = info.genre.map { "genre: \($0)" } ?? "genre: –"
                        let note = matched ? "" : "  (genre 未命中 → 默认 flat)"
                        log("♪ \(info.display)  [\(info.source), \(genreText)]  → preset \"\(preset.name)\"  (ramp \(Int(options.rampSeconds * 1000)) ms)\(note)")
                        if !matched, lookupOn {
                            let artist = info.artist
                            let title = info.title
                            let token = lookupToken
                            DispatchQueue.global(qos: .utility).async { [weak self] in
                                let result = GenreLookup.lookup(artist: artist, title: title)
                                self?.mailbox.post(token: token, identity: info.identity, result: result)
                            }
                            log("⇢ 本地流派未命中，后台查 MusicBrainz / iTunes…")
                        }
                    }
                } else {
                    log("♪ \(info.display)（手动模式，不切 preset）")
                }
                onUpdate?()
            }
        } else if !lastIdentity.isEmpty {
            lastIdentity = ""
            nowPlaying = nil
            invalidateLookup()
            chain.clearAnalysis()
            smoothedCorrection = nil
            appliedCorrection = nil
            analysisWarmupUntil = .distantFuture
            analysisWarmupFlushed = true
            log("♪ now-playing 结束（播放器停了或关了）")
            onUpdate?()
        }
    }

    func step() {
        chain.advanceRamp()
        let now = Date()

        // 1) digest finished background genre lookups
        for entry in mailbox.take() {
            guard entry.token == lookupToken, entry.identity == lookupIdentity,
                  let current = nowPlaying, current.identity == entry.identity else { continue }   // track/state changed meanwhile
            guard let result = entry.result else {
                lookupStatus = "无结果"
                log("⇢ genre lookup: no result (MusicBrainz + iTunes)")
                onUpdate?()
                continue
            }
            let mapped = Presets.forGenre(result.genre)
            chain.setPreset(mapped.preset, rampSeconds: options.rampSeconds)
            let matched = mapped.matched ? "" : "  (未命中 → 默认 flat)"
            lookupStatus = "\(result.genre) [\(result.provider)]"
            log("⇢ genre lookup: \(result.provider) → \"\(result.genre)\" (\(result.detail)) → preset \"\(mapped.preset.name)\"\(matched)")
            onUpdate?()
        }

        // 2) optional: cycle presets to demo the ramp
        if options.cycleSeconds > 0, now.timeIntervalSince(lastCycle) >= options.cycleSeconds {
            lastCycle = now
            let preset = Presets.named(cycleOrder[cycleIndex % cycleOrder.count])!
            cycleIndex += 1
            chain.setPreset(preset, rampSeconds: options.rampSeconds)
            lastIdentity = ""
            log("↻ cycle → preset \"\(preset.name)\"  (ramp \(Int(options.rampSeconds * 1000)) ms, band1 target \(preset.gains[0]) dB)")
        }

        // trace the ramp while it's in flight (~40 ms samples)
        if chain.isRamping, now.timeIntervalSince(lastRampTrace) >= 0.04 {
            lastRampTrace = now
            let gain = String(format: "%.2f", chain.currentFirstBandGain)
            log("[ramp] band1 gain = \(gain) dB")
        }

        // 3) now-playing poll (always for display; applies presets only when auto-following).
        //    The probe runs on a background queue — osascript can take hundreds of ms, and the
        //    main loop must never stall on it (that used to cause 1-3 s gaps in capture/meter).
        if let pending = probeMailbox.take() {
            handleNowPlaying(pending)
        }
        if now.timeIntervalSince(lastPoll) >= options.pollSeconds, options.cycleSeconds <= 0 {
            lastPoll = now
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let info = NowPlayingProbe.current()
                self?.probeMailbox.post(info)
            }
        }

        // 4) output device / sample-rate change → rebuild the chain against the new device
        if now.timeIntervalSince(lastDeviceCheck) >= 0.5 {
            lastDeviceCheck = now
            if !chain.isRunning {
                // Retry only if the chain is *supposed* to run — a user "暂停 EQ" must stick.
                if processingDesired {
                    if chain.restart() {
                        log("↻ chain restarted (retry): \(chain.summary)")
                        onUpdate?()
                    } else {
                        log("↻ restart retry failed: \(chain.lastError ?? "?")")
                    }
                }
            } else if chain.systemOutputChanged() {
                log("⚠︎ 系统默认输出设备 / 采样率变了 → 重建链路")
                if chain.restart() {
                    log("↻ restarted: \(chain.summary)")
                    log(chain.tapFormatSummary)
                    onUpdate?()
                } else {
                    log("↻ restart failed: \(chain.lastError ?? "?")")
                }
            }
        }

        // 5) forced restart test hook
        if options.restartAfter > 0, !forcedRestartDone, now.timeIntervalSince(startTime) >= options.restartAfter {
            forcedRestartDone = true
            log("↻ (test) forced restart")
            if chain.restart() {
                log("↻ restarted: \(chain.summary)")
                onUpdate?()
            } else {
                log("↻ restart failed: \(chain.lastError ?? "?")")
            }
        }

        // 6) per-song spectral analysis → gentle correction on top of the genre preset
        if analysisOn, now < analysisWarmupUntil {
            // Keep the new track's first transition mix out of the first analysis window.
        } else if analysisOn, !analysisWarmupFlushed {
            // Discard audio captured during the warmup, so it cannot enter the first window.
            chain.clearAnalysis()
            analysisWarmupFlushed = true
            lastAnalysisDate = now
        } else if analysisOn, now.timeIntervalSince(lastAnalysisDate) >= 2.0 {
            lastAnalysisDate = now
            let audio = chain.takeAnalysisAudio()
            if let result = SpectralAnalyzer.analyze(
                samples: audio,
                sampleRate: chain.sampleRate,
                targetSlope: options.targetSlope
            ) {
                lastSpectral = result
                let dev = result.deviationDB.map { String(format: "%+.1f", $0) }.joined(separator: " ")
                let raw = result.correctionDB.map { String(format: "%+.1f", $0) }.joined(separator: " ")
                let rms = String(format: "%.1f", result.rmsDBFS)
                if options.observeAnalysis {
                    log("[analysis·observe] RMS \(rms) dBFS | w\(result.windowCount) | dev[10] \(dev) | would-corr[10] \(raw)")
                } else {
                    let smoothed = smoothCorrection(result.correctionDB)
                    let previous = appliedCorrection ?? [Float](repeating: 0, count: smoothed.count)
                    let delta = zip(smoothed, previous).map { abs($0 - $1) }.max() ?? 0
                    let smoothText = smoothed.map { String(format: "%+.1f", $0) }.joined(separator: " ")
                    if appliedCorrection == nil || delta >= 0.5 {
                        chain.setCorrection(smoothed, rampSeconds: 0.8)
                        appliedCorrection = smoothed
                        log("[analysis] RMS \(rms) dBFS | w\(result.windowCount) | dev[10] \(dev) | raw[10] \(raw) | corr[10] \(smoothText)")
                    } else {
                        let d = String(format: "%.2f", delta)
                        log("[analysis] RMS \(rms) dBFS | w\(result.windowCount) | dev[10] \(dev) | skip (Δmax \(d) dB < 0.5)")
                    }
                }
                writeAnalysisCSV(result)
                onUpdate?()
            }
        }

        // 7) 1-second meter: proves audio is actually being captured and replayed
        if now.timeIntervalSince(lastMeter) >= 1.0 {
            lastMeter = now
            let meter = chain.takeMeter()
            let kFrames = String(format: "%.1f", Double(meter.frames) / 1000.0)
            let kRendered = String(format: "%.1f", Double(meter.renderedFrames) / 1000.0)
            let kOut = String(format: "%.1f", Double(meter.outFrames) / 1000.0)
            let rms = String(format: "%.1f", meter.rmsDBFS)
            let peak = String(format: "%.1f", meter.peakDBFS)
            let outRms = String(format: "%.1f", meter.outRMSDBFS)
            let outPeak = String(format: "%.1f", meter.outPeakDBFS)
            let gain = String(format: "%+.1f", chain.currentFirstBandGain)
            let corr = String(format: "%+.1f", chain.correctionFirstBand)
            log("[meter] 捕获 \(kFrames) | 渲染 \(kRendered) | 输出 \(kOut) kfr/s | in RMS \(rms) / 峰 \(peak) | out RMS \(outRms) / 峰 \(outPeak) dBFS | clip \(meter.clipCount) | underrun \(meter.underrunCount) | overflow \(meter.overflowCount) (analysis \(meter.analysisOverflowCount)) | preset: \(chain.activePresetName) | band1 gain: \(gain) dB (corr \(corr))")

            // Runaway guard: normal music never has an RMS above 0 dBFS. If it does for
            // two consecutive windows something is looping (e.g. feedback) → stop processing.
            if meter.rmsDBFS > 0 {
                runawayStreak += 1
            } else {
                runawayStreak = 0
            }
            if runawayStreak >= 2 {
                runawayStreak = 0
                log("⚠︎ 输入电平异常高（RMS \(rms) dBFS）—— 疑似反馈环，已自动暂停 EQ 处理")
                setProcessing(false)
            }
        }
    }

    // MARK: Analysis CSV (for calibration)

    private func writeAnalysisCSV(_ result: SpectralResult) {
        guard let handle = csvHandle else { return }
        if !csvHeaderWritten {
            csvHeaderWritten = true
            var cols = ["time", "artist", "title", "genre", "rms_dbfs"]
            cols += (0..<10).map { "rel\($0)" }
            cols += (0..<10).map { "dev\($0)" }
            cols += (0..<10).map { "corr\($0)" }
            if let data = (cols.joined(separator: ",") + "\n").data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
        }
        var fields: [String] = [
            ISO8601DateFormatter().string(from: Date()),
            csvEscape(nowPlaying?.artist ?? ""),
            csvEscape(nowPlaying?.title ?? ""),
            csvEscape(nowPlaying?.genre ?? ""),
            String(format: "%.1f", result.rmsDBFS),
        ]
        fields += result.bandLevelsDB.map { String(format: "%.2f", $0) }
        fields += result.deviationDB.map { String(format: "%.2f", $0) }
        fields += result.correctionDB.map { String(format: "%.2f", $0) }
        if let data = (fields.joined(separator: ",") + "\n").data(using: .utf8) {
            try? handle.write(contentsOf: data)
        }
    }

    private func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }
}
