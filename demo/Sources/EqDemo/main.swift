import CoreAudio
import Darwin
import Foundation

// MARK: - CLI

let helpText = """
TrackTone — 最小链路：Core Audio process tap (muted) → AVAudioUnitEQ → 输出，按当前歌曲流派切 preset

用法: TrackTone [选项]
  没有参数启动（或 --menubar）→ 菜单栏 app 模式；带下面选项 → 命令行模式

  --seconds N        运行 N 秒后自动退出（默认 0 = 一直跑到 Ctrl-C）
  --preset NAME      强制某个 preset，不自动跟随歌曲
                     （flat / pop / rock / edm / hiphop / jazz / classical / rnb / vocal /
                       dance / acoustic / piano / latin / speech
                       或中文：平直 / 流行 / 摇滚 / 电子 / 嘻哈 / 爵士 / 古典 / 节奏布鲁斯 /
                       人声 / 舞曲 / 原声 / 钢琴 / 拉丁 / 诵读）
  --ramp-ms N        preset 切换的平滑时间，毫秒（默认 250）
  --poll N           now-playing 轮询间隔，秒（默认 0.5）
  --cycle N          每 N 秒轮换一个 preset（演示平滑 ramp，不跟随歌曲）
  --no-analysis      关闭「按这首歌」的频谱修正
  --observe-analysis 只记录频谱分析结果、不应用修正（校准用）
  --target-slope X   频谱目标曲线改用斜率 dB/oct（不填 = 用实测目标曲线）
  --analysis-csv P   每 2 s 的分析结果写到 CSV（校准用）
  --no-lookup        关闭 MusicBrainz / iTunes 流派查询
  --restart-after N  第 N 秒时强制重启一次链路（测试设备切换/重启路径）
  --menubar          菜单栏 app 模式
  --eq-window        菜单栏模式下启动时直接打开「手动 EQ」窗口（测试用）
  --lookup A T       只做流派查询：艺人 A、歌名 T，然后退出
  --selftest-analyzer  只跑频谱分析器自检，然后退出
  --selftest-ring      只跑 RingBuffer 并发边界自检，然后退出
  --selftest-overrides 只跑 preset 记忆（overrides）自检，然后退出
  --selftest-settings  只跑开关持久化（settings）自检，然后退出
  --selftest-response  离线测真实 EQ 链频响 + 响度（AVAudioEngine manual rendering），然后退出
  --selftest-click     离线测 preset 硬切 vs ramp 的样本跳变（爆音），然后退出
  --selftest-genre-map genre/标题 → preset 映射自检，然后退出
  --log PATH         把日志同时写到文件
  -h, --help         显示帮助
"""

func parseOptions(_ arguments: [String]) -> Options {
    var options = Options()
    var index = 0
    while index < arguments.count {
        switch arguments[index] {
        case "--seconds":
            index += 1
            if index < arguments.count { options.seconds = Double(arguments[index]) ?? 0 }
        case "--preset":
            index += 1
            if index < arguments.count { options.preset = arguments[index] }
        case "--ramp-ms":
            index += 1
            if index < arguments.count { options.rampSeconds = (Double(arguments[index]) ?? 250) / 1000.0 }
        case "--poll":
            index += 1
            if index < arguments.count { options.pollSeconds = Double(arguments[index]) ?? 0.5 }
        case "--cycle":
            index += 1
            if index < arguments.count { options.cycleSeconds = Double(arguments[index]) ?? 0 }
        case "--no-analysis":
            options.analysisOn = false
        case "--observe-analysis":
            options.observeAnalysis = true
        case "--target-slope":
            index += 1
            if index < arguments.count { options.targetSlope = Float(arguments[index]) }
        case "--analysis-csv":
            index += 1
            if index < arguments.count { options.analysisCSV = arguments[index] }
        case "--no-lookup":
            options.lookupOn = false
        case "--restart-after":
            index += 1
            if index < arguments.count { options.restartAfter = Double(arguments[index]) ?? 0 }
        case "--menubar":
            options.menubar = true
        case "--eq-window":
            options.openEQWindow = true
        case "--eq-window-test":
            options.openEQWindow = true
            options.eqWindowTest = true
        case "--selftest-analyzer":
            options.selftestAnalyzer = true
        case "--selftest-ring":
            options.selftestRing = true
        case "--selftest-overrides":
            options.selftestOverrides = true
        case "--selftest-settings":
            options.selftestSettings = true
        case "--selftest-response":
            options.selftestResponse = true
        case "--selftest-click":
            options.selftestClick = true
        case "--selftest-genre-map":
            options.selftestGenreMap = true
        case "--lookup":
            index += 1
            if index < arguments.count { options.lookupArtist = arguments[index] }
            index += 1
            if index < arguments.count { options.lookupTitle = arguments[index] }
        case "--log":
            index += 1
            if index < arguments.count { options.logPath = arguments[index] }
        case "-h", "--help":
            options.showHelp = true
        default:
            break
        }
        index += 1
    }
    return options
}

// MARK: - Analyzer self-test

func runAnalyzerSelfTest() {
    let sampleRate = 48000.0
    let n = SpectralAnalyzer.fftSize

    var rng = SystemRandomNumberGenerator()
    let white = (0..<n).map { _ in Float.random(in: -0.5...0.5, using: &rng) }
    if let r = SpectralAnalyzer.analyze(samples: white, sampleRate: sampleRate) {
        print("white noise levels: " + r.bandLevelsDB.map { String(format: "%+.1f", $0) }.joined(separator: " "))
        print("white noise dev   : " + r.deviationDB.map { String(format: "%+.1f", $0) }.joined(separator: " "))
        print("white noise corr  : " + r.correctionDB.map { String(format: "%+.1f", $0) }.joined(separator: " "))
    } else {
        print("white noise: analyze returned nil (UNEXPECTED)")
    }

    let sine = (0..<n).map { Float(sin(2 * Double.pi * 1000 * Double($0) / sampleRate)) }
    if let r = SpectralAnalyzer.analyze(samples: sine, sampleRate: sampleRate) {
        print("1 kHz sine levels : " + r.bandLevelsDB.map { String(format: "%+.1f", $0) }.joined(separator: " "))
    } else {
        print("1 kHz sine: analyze returned nil (UNEXPECTED)")
    }

    let silence = [Float](repeating: 0, count: n)
    print("silence → \(SpectralAnalyzer.analyze(samples: silence, sampleRate: sampleRate) == nil ? "nil (ok)" : "UNEXPECTED result")")
}

func runRingSelfTest() {
    let ring = RingBuffer(capacityFrames: 4, channels: 1)
    let first: [Float] = [1, 2, 3]
    first.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: $0.count) }

    var prefix = [Float](repeating: 0, count: 2)
    let prefixCount = prefix.withUnsafeMutableBufferPointer {
        ring.read($0.baseAddress!, count: $0.count)
    }

    let wrapped: [Float] = [4, 5, 6]
    wrapped.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: $0.count) }
    var result = [Float](repeating: 0, count: 4)
    let resultCount = result.withUnsafeMutableBufferPointer {
        ring.read($0.baseAddress!, count: $0.count)
    }

    let overflowInput: [Float] = [7, 8, 9, 10, 11]
    overflowInput.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: $0.count) }
    let overflows = ring.takeOverflowCount()
    var drain = [Float](repeating: 0, count: 4)
    _ = drain.withUnsafeMutableBufferPointer { ring.read($0.baseAddress!, count: $0.count) }
    var missing = [Float](repeating: 0, count: 2)
    let missingCount = missing.withUnsafeMutableBufferPointer {
        ring.read($0.baseAddress!, count: $0.count)
    }
    let underruns = ring.takeUnderrunCount()

    let wrappedOK = prefixCount == 2 && prefix == [1, 2]
        && resultCount == 4 && result == [3, 4, 5, 6]
    let countersOK = overflows == 1 && missingCount == 0 && underruns == 2
    let ok = wrappedOK && countersOK
    print("ring wrapped=\(wrappedOK) overflow=\(overflows) underrun=\(underruns)")
    print(ok ? "selftest-ring OK" : "selftest-ring FAIL")
    exit(ok ? 0 : 1)
}

func runOverridesSelfTest() {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("eqdemo-overrides-selftest-\(getpid()).json")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let info = NowPlayingInfo(source: "test", title: "晴天", artist: "周杰伦", genre: nil)
    let store = OverrideStore(fileURL: tmp)
    let before = store.preset(for: info)
    store.remember(preset: "classical", for: info)
    let afterRemember = store.preset(for: info)
    let reloaded = OverrideStore(fileURL: tmp)
    let afterReload = reloaded.preset(for: info)
    reloaded.forget(info)
    let afterForget = OverrideStore(fileURL: tmp).preset(for: info)

    // artist-level memory
    store.rememberArtist(preset: "jazz", for: info)
    let artistAfter = OverrideStore(fileURL: tmp).artistPreset(for: info)
    reloaded.forgetArtist(info)
    let artistAfterForget = OverrideStore(fileURL: tmp).artistPreset(for: info)

    print("before=\(before ?? "nil") afterRemember=\(afterRemember ?? "nil") afterReload=\(afterReload ?? "nil") afterForget=\(afterForget ?? "nil")")
    print("artistAfter=\(artistAfter ?? "nil") artistAfterForget=\(artistAfterForget ?? "nil")")

    // backward compat: old file without "artists"
    try? "{\"tracks\":{\"a|b\":\"pop\"}}".write(to: tmp, atomically: true, encoding: .utf8)
    let legacy = OverrideStore(fileURL: tmp)
    let legacyOK = legacy.store.tracks["a|b"] == "pop" && legacy.store.artists.isEmpty

    let ok = before == nil && afterRemember == "classical" && afterReload == "classical" && afterForget == nil
        && artistAfter == "jazz" && artistAfterForget == nil && legacyOK
    print(ok ? "selftest-overrides OK" : "selftest-overrides FAIL")
    exit(ok ? 0 : 1)
}

// MARK: - Single-instance guard

private var trackToneLockFDs: [Int32] = []

private func acquireSingleInstanceLock() -> Bool {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let newDirectory = support.appendingPathComponent("TrackTone", isDirectory: true)
    let legacyDirectory = support.appendingPathComponent("EqDemo", isDirectory: true)
    try? FileManager.default.createDirectory(at: newDirectory, withIntermediateDirectories: true)

    // Hold both names so an older EqDemo instance and a new TrackTone instance
    // cannot run together during the migration window.
    let paths = [
        newDirectory.appendingPathComponent("TrackTone.lock").path,
        legacyDirectory.appendingPathComponent("EqDemo.lock").path
    ]
    var descriptors: [Int32] = []
    for path in paths {
        let fd = open(path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            descriptors.forEach { flock($0, LOCK_UN); close($0) }
            return false
        }
        descriptors.append(fd)
    }
    trackToneLockFDs = descriptors
    return true
}

private func releaseSingleInstanceLock() {
    trackToneLockFDs.forEach { flock($0, LOCK_UN); close($0) }
    trackToneLockFDs.removeAll()
}

// MARK: - Main

let arguments = Array(CommandLine.arguments.dropFirst())
let options = parseOptions(arguments)

if options.showHelp {
    print(helpText)
    exit(0)
}

if options.selftestAnalyzer {
    runAnalyzerSelfTest()
    exit(0)
}

if options.selftestRing {
    runRingSelfTest()
}

if options.selftestOverrides {
    runOverridesSelfTest()
}

if options.selftestSettings {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("eqdemo-settings-selftest-\(getpid()).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = SettingsStore(fileURL: tmp)
    let defaultsOK = store.settings.autoFollow == true && store.settings.analysisOn == true && store.settings.manualGains == nil
    store.update(SettingsStore.Settings(autoFollow: false, analysisOn: true))
    let reloaded = SettingsStore(fileURL: tmp)
    let reloadedOK = reloaded.settings.autoFollow == false && reloaded.settings.analysisOn == true && reloaded.settings.manualGains == nil
    // manual EQ curve + preamp round trip
    let manual: [Float] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
    store.update(SettingsStore.Settings(autoFollow: false, analysisOn: false, manualGains: manual, manualPreamp: -3))
    let reloadedManual = SettingsStore(fileURL: tmp)
    let manualOK = reloadedManual.settings.manualGains == manual && reloadedManual.settings.manualPreamp == -3
    print("defaultsOK=\(defaultsOK) reloadedOK=\(reloadedOK) manualOK=\(manualOK)")
    let ok = defaultsOK && reloadedOK && manualOK
    print(ok ? "selftest-settings OK" : "selftest-settings FAIL")
    exit(ok ? 0 : 1)
}

if options.selftestResponse {
    exit(ResponseSelfTest.run() ? 0 : 1)
}

if options.selftestClick {
    exit(ClickSelfTest.run() ? 0 : 1)
}

if options.selftestGenreMap {
    runGenreMapSelfTest()
}

func runGenreMapSelfTest() {
    var ok = true
    func check(_ genre: String?, _ title: String, _ expect: String) {
        let (preset, _) = Presets.forGenre(genre, title: title)
        let pass = preset.name == expect
        ok = ok && pass
        print("  genre=\(genre ?? "nil") title=\"\(title)\" → \(preset.name)\(pass ? " OK" : " (expected \(expect))")")
    }
    check("Instrumental", "晴天 (钢琴版)", "piano")
    check("Instrumental", "something", "acoustic")
    check("Pop", "", "pop")
    check("Mandopop", "", "pop")
    check("摇滚", "", "rock")
    check("Classical", "", "classical")
    check("钢琴曲", "", "piano")
    check("Pop", "吉他独奏", "acoustic")
    check("Pop", "小提琴协奏曲", "classical")
    check("Pop", "某某 (Remix)", "edm")
    check("Pop", "夏日纯音乐", "acoustic")
    check("Soundtrack", "", "classical")
    check("原声带", "", "classical")
    check(nil, "", "flat")
    check("Xyzzy", "", "flat")
    print(ok ? "selftest-genre-map OK" : "selftest-genre-map FAIL")
    exit(ok ? 0 : 1)
}

if let artist = options.lookupArtist, let title = options.lookupTitle {
    print("lookup: \(artist) – \(title)")
    let started = Date()
    if let result = GenreLookup.lookup(artist: artist, title: title) {
        let mapped = Presets.forGenre(result.genre)
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        print("→ \(result.provider) | genre: \(result.genre) | \(result.detail) | \(seconds)s")
        print("→ preset: \(mapped.preset.name) (matched=\(mapped.matched))")
        exit(0)
    } else {
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        print("→ no genre found (MusicBrainz + iTunes) after \(seconds)s")
        exit(1)
    }
}

if let logPath = options.logPath {
    FileManager.default.createFile(atPath: logPath, contents: nil)
    logHandle = FileHandle(forWritingAtPath: logPath)
}

// No args at all (e.g. double-clicked in Finder) or --menubar → menu-bar app.
let menubarMode = options.menubar || arguments.isEmpty || arguments.contains { $0.hasPrefix("-psn_") }

if !acquireSingleInstanceLock() {
    fputs("TrackTone is already running\n", stderr)
    exit(2)
}
defer { releaseSingleInstanceLock() }

log("TrackTone starting — tap (muted) → AVAudioUnitEQ → output · \(menubarMode ? "menubar" : "cli") mode")

var stopRequested = false

let runtime = Runtime(options: options)
do {
    try runtime.start()
} catch {
    log("ERROR: could not start audio chain: \(error)")
    exit(1)
}
defer { runtime.stop() }

if menubarMode {
    runMenuBarApp(runtime)   // installs its own signal sources (NSApplication.run() doesn't watch stopRequested)
} else {
    signal(SIGINT) { _ in stopRequested = true }
    signal(SIGTERM) { _ in stopRequested = true }
    while !stopRequested && !runtime.shouldExit {
        runtime.step()
        usleep(16_000)
    }
}

runtime.stop()
log("TrackTone stopped — tap destroyed, system audio restored")
