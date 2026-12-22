import AppKit
import Foundation
import ServiceManagement

/// Menu-bar shell around Runtime: the status item shows the active preset, the menu has
/// the manual preset list, the toggles, pause/EQ switch and Quit.
final class MenuBarController: NSObject, NSApplicationDelegate {
    private let runtime: Runtime
    private let eqWindow: EQWindowController
    private var statusItem: NSStatusItem?
    private var tickTimer: Timer?
    private var headerItem: NSMenuItem?
    private var deviceItem: NSMenuItem?
    private var autoItem: NSMenuItem?
    private var analysisItem: NSMenuItem?
    private var processItem: NSMenuItem?
    private var forgetItem: NSMenuItem?
    private var rememberArtistItem: NSMenuItem?
    private var forgetArtistItem: NSMenuItem?
    private var loginItem: NSMenuItem?
    private var presetItems: [String: NSMenuItem] = [:]
    private var lastStatusTitle = ""
    private let hotKeyManager = HotKeyManager()

    init(runtime: Runtime) {
        self.runtime = runtime
        self.eqWindow = EQWindowController(runtime: runtime)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item

        let menu = NSMenu()

        let header = NSMenuItem(title: "♪ —", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        headerItem = header

        let device = NSMenuItem(title: "输出：—", action: nil, keyEquivalent: "")
        device.isEnabled = false
        menu.addItem(device)
        deviceItem = device

        menu.addItem(.separator())

        let presetRoot = NSMenuItem(title: "手动 Preset", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for name in Presets.menuOrder {
            let presetItem = NSMenuItem(title: "\(Presets.displayName(name))（\(name)）", action: #selector(selectPreset(_:)), keyEquivalent: "")
            presetItem.target = self
            presetItem.representedObject = name
            submenu.addItem(presetItem)
            presetItems[name] = presetItem
        }
        presetRoot.submenu = submenu
        menu.addItem(presetRoot)

        let manualEQ = NSMenuItem(title: "手动 EQ…", action: #selector(openManualEQ), keyEquivalent: "")
        manualEQ.target = self
        menu.addItem(manualEQ)

        let forget = NSMenuItem(title: "忘记这首歌的 preset 记忆", action: #selector(forgetOverride), keyEquivalent: "")
        forget.target = self
        menu.addItem(forget)
        forgetItem = forget

        let rememberArtist = NSMenuItem(title: "记住：这位歌手都用当前 preset", action: #selector(rememberArtistPreset), keyEquivalent: "")
        rememberArtist.target = self
        menu.addItem(rememberArtist)
        rememberArtistItem = rememberArtist

        let forgetArtist = NSMenuItem(title: "忘记这位歌手的 preset 记忆", action: #selector(forgetArtistOverride), keyEquivalent: "")
        forgetArtist.target = self
        menu.addItem(forgetArtist)
        forgetArtistItem = forgetArtist

        let auto = NSMenuItem(title: "自动跟随歌曲", action: #selector(toggleAutoFollow), keyEquivalent: "")
        auto.target = self
        menu.addItem(auto)
        autoItem = auto

        let analysis = NSMenuItem(title: "按歌频谱修正", action: #selector(toggleAnalysis), keyEquivalent: "")
        analysis.target = self
        menu.addItem(analysis)
        analysisItem = analysis

        menu.addItem(.separator())

        let process = NSMenuItem(title: "暂停 EQ（恢复原声）", action: #selector(toggleProcessing), keyEquivalent: "")
        process.target = self
        menu.addItem(process)
        processItem = process

        let login = NSMenuItem(title: "开机自启", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        menu.addItem(login)
        loginItem = login

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 TrackTone", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu

        runtime.onUpdate = { [weak self] in
            self?.refresh()
        }
        refresh()

        let timer = Timer(timeInterval: 1.0 / 60.0, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer

        // Global hotkey: ⌥⌘E toggles original ↔ EQ (same action as the pause item)
        hotKeyManager.onHotKey = { [weak self] in
            guard let self else { return }
            self.runtime.setProcessing(!self.runtime.processingDesired)
        }
        let hotKeyOK = hotKeyManager.register()
        log("hotkey ⌥⌘E toggle original/EQ → \(hotKeyOK ? "registered" : "FAILED")")

        log("menubar ready (status item created)")

        if runtime.options.openEQWindow {
            eqWindow.show()
            if runtime.options.eqWindowTest {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    log("⌘ (test) 模拟拖动：band1 → +5.0 dB, preamp → −3.0 dB")
                    self?.eqWindow.simulateDrag(band: 0, value: 5, preamp: -3)
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        tickTimer?.invalidate()
        runtime.stop()
    }

    @objc private func tick() {
        runtime.step()
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        runtime.selectPreset(name)
    }

    @objc private func openManualEQ() {
        eqWindow.show()
    }

    @objc private func toggleAutoFollow() {
        runtime.setAutoFollow(!runtime.autoFollow)
    }

    @objc private func toggleAnalysis() {
        runtime.setAnalysisOn(!runtime.analysisOn)
    }

    @objc private func toggleProcessing() {
        runtime.setProcessing(!runtime.processingDesired)
    }

    @objc private func forgetOverride() {
        runtime.forgetCurrentOverride()
    }

    @objc private func rememberArtistPreset() {
        runtime.rememberArtistCurrentPreset()
    }

    @objc private func forgetArtistOverride() {
        runtime.forgetArtistOverride()
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                log("⌘ login item → off")
            } else {
                try service.register()
                log("⌘ login item → on")
            }
        } catch {
            log("⌘ login item toggle failed: \(error.localizedDescription)")
        }
        refresh()
    }

    @objc private func quit() {
        runtime.stop()
        NSApp.terminate(nil)
    }

    private func refresh() {
        let chain = runtime.chain

        let title = chain.isRunning ? "EQ · \(Presets.displayName(chain.activePresetName))" : "EQ off"
        if title != lastStatusTitle {
            lastStatusTitle = title
            statusItem?.button?.title = title
        }

        if let np = runtime.nowPlaying {
            if let remembered = runtime.currentOverrideName {
                headerItem?.title = "♪ \(np.display) · 记忆: \(Presets.displayName(remembered))"
            } else {
                headerItem?.title = "♪ \(np.display)"
            }
        } else {
            headerItem?.title = "♪ —"
        }

        let profileLabel = OutputDeviceProfile(rawValue: chain.outputProfileName)?.label ?? chain.outputProfileName
        deviceItem?.title = "输出：\(profileLabel)"

        if let remembered = runtime.currentOverrideName {
            forgetItem?.isEnabled = true
            forgetItem?.title = "忘记这首歌的 preset 记忆（\(Presets.displayName(remembered))）"
        } else {
            forgetItem?.isEnabled = false
            forgetItem?.title = "忘记这首歌的 preset 记忆"
        }

        rememberArtistItem?.isEnabled = runtime.nowPlaying != nil
        if let np = runtime.nowPlaying {
            rememberArtistItem?.title = "记住：\(np.artist) 都用「\(Presets.displayName(chain.activePresetName))」"
        } else {
            rememberArtistItem?.title = "记住：这位歌手都用当前 preset"
        }
        if let remembered = runtime.currentArtistOverrideName {
            forgetArtistItem?.isEnabled = true
            forgetArtistItem?.title = "忘记这位歌手的 preset 记忆（\(Presets.displayName(remembered))）"
        } else {
            forgetArtistItem?.isEnabled = false
            forgetArtistItem?.title = "忘记这位歌手的 preset 记忆"
        }

        autoItem?.state = runtime.autoFollow ? .on : .off
        analysisItem?.state = runtime.analysisOn ? .on : .off

        for (name, item) in presetItems {
            item.state = (name == chain.activePresetName) ? .on : .off
        }

        processItem?.title = runtime.processingDesired ? "暂停 EQ（恢复原声） ⌥⌘E" : "恢复 EQ 处理 ⌥⌘E"
        loginItem?.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
    }
}

/// Entry point for menu-bar mode — blocks in NSApplication.run() until Quit.
private var signalSources: [DispatchSourceSignal] = []

func runMenuBarApp(_ runtime: Runtime) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = MenuBarController(runtime: runtime)
    app.delegate = controller

    // NSApplication.run() never looks at the CLI's stopRequested flag — route SIGINT/SIGTERM
    // to a real terminate so `kill EqDemo` works in menu-bar mode too.
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    for sig in [SIGINT, SIGTERM] {
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            log("signal \(sig) → quit")
            runtime.stop()
            NSApp.terminate(nil)
        }
        source.resume()
        signalSources.append(source)
    }

    withExtendedLifetime(controller) {
        app.run()
    }
}
