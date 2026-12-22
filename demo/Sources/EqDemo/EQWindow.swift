import AppKit

/// 10-slider manual EQ window. Dragging a slider switches the chain to a temporary
/// "manual" preset (auto-follow + spectral correction get switched off so the values stick)
/// and applies the gains with a short ramp.
final class EQWindowController: NSObject {
    private let runtime: Runtime
    private var window: NSWindow?
    private var sliders: [NSSlider] = []
    private var valueLabels: [NSTextField] = []
    private var preampSlider: NSSlider?
    private var preampLabel: NSTextField?

    init(runtime: Runtime) {
        self.runtime = runtime
        super.init()
    }

    func show() {
        if window == nil { build() }
        syncSliders()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func build() {
        let freqs = EQPreset.bandFrequencies
        let content = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])

        let header = NSTextField(labelWithString: "拖动即生效 —— 切到「手动」预设，自动跟随和按歌修正会关掉")
        header.font = .systemFont(ofSize: 12)
        header.textColor = .secondaryLabelColor
        stack.addArrangedSubview(header)

        // Preamp row (before the 10 bands)
        let preampRow = NSStackView()
        preampRow.orientation = .horizontal
        preampRow.spacing = 12
        preampRow.alignment = .centerY
        let preampName = NSTextField(labelWithString: "前级")
        preampName.alignment = .right
        preampName.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        preampName.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let pre = NSSlider(value: 0, minValue: -12, maxValue: 6, target: self, action: #selector(preampChanged(_:)))
        pre.isContinuous = true
        pre.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let preValue = NSTextField(labelWithString: "+0.0 dB")
        preValue.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        preValue.alignment = .right
        preValue.widthAnchor.constraint(equalToConstant: 66).isActive = true
        preampRow.addArrangedSubview(preampName)
        preampRow.addArrangedSubview(pre)
        preampRow.addArrangedSubview(preValue)
        stack.addArrangedSubview(preampRow)
        preampSlider = pre
        preampLabel = preValue

        for (i, f) in freqs.enumerated() {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 12
            row.alignment = .centerY

            let name = NSTextField(labelWithString: f >= 1000 ? String(format: "%.0f kHz", f / 1000) : String(format: "%.0f Hz", f))
            name.alignment = .right
            name.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            name.widthAnchor.constraint(equalToConstant: 64).isActive = true

            let slider = NSSlider(value: 0, minValue: -12, maxValue: 12, target: self, action: #selector(sliderChanged(_:)))
            slider.isContinuous = true
            slider.tag = i
            slider.widthAnchor.constraint(equalToConstant: 260).isActive = true

            let value = NSTextField(labelWithString: "+0.0 dB")
            value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            value.alignment = .right
            value.widthAnchor.constraint(equalToConstant: 66).isActive = true

            row.addArrangedSubview(name)
            row.addArrangedSubview(slider)
            row.addArrangedSubview(value)
            stack.addArrangedSubview(row)
            sliders.append(slider)
            valueLabels.append(value)
        }

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 10
        buttons.addArrangedSubview(NSButton(title: "全部归零", target: self, action: #selector(resetToZero)))
        buttons.addArrangedSubview(NSButton(title: "关闭", target: self, action: #selector(closeWindow)))
        stack.addArrangedSubview(buttons)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 470),
                           styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "手动 EQ"
        win.contentView = content
        win.setContentSize(NSSize(width: 470, height: 500))
        win.center()
        win.isReleasedWhenClosed = false
        window = win
    }

    /// Fill the sliders from what is currently applied (preset + correction).
    func syncSliders() {
        let current = runtime.chain.currentBandGains
        for (i, slider) in sliders.enumerated() where i < current.count {
            slider.doubleValue = Double(current[i])
            updateLabel(i)
        }
        if let pre = preampSlider {
            pre.doubleValue = Double(runtime.chain.currentPreampValue)
            updatePreampLabel()
        }
    }

    private func updateLabel(_ i: Int) {
        valueLabels[i].stringValue = String(format: "%+.1f dB", sliders[i].doubleValue)
    }

    private func updatePreampLabel() {
        preampLabel?.stringValue = String(format: "%+.1f dB", preampSlider?.doubleValue ?? 0)
    }

    private func applyFromSliders() {
        let gains = sliders.map { Float($0.doubleValue) }
        let pre = Float(preampSlider?.doubleValue ?? 0)
        runtime.applyManualGains(gains, preamp: pre)
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        updateLabel(sender.tag)
        applyFromSliders()
    }

    @objc private func preampChanged(_ sender: NSSlider) {
        updatePreampLabel()
        applyFromSliders()
    }

    @objc private func resetToZero() {
        for (i, slider) in sliders.enumerated() {
            slider.doubleValue = 0
            updateLabel(i)
        }
        preampSlider?.doubleValue = 0
        updatePreampLabel()
        applyFromSliders()
    }

    @objc private func closeWindow() {
        window?.orderOut(nil)
    }

    /// Test hook (--eq-window-test): what dragging one slider would do — same code path
    /// as a real drag (sets the slider value, updates its label, fires the action).
    func simulateDrag(band: Int, value: Double, preamp: Double? = nil) {
        guard band < sliders.count else { return }
        sliders[band].doubleValue = value
        updateLabel(band)
        if let preamp, let pre = preampSlider {
            pre.doubleValue = preamp
            updatePreampLabel()
        }
        sliderChanged(sliders[band])
    }
}
