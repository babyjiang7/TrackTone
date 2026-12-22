import Foundation

/// 10-band graphic EQ preset.
/// Band order matches `EQPreset.bandFrequencies`:
/// 31.5, 63, 125, 250, 500, 1k, 2k, 4k, 8k, 16k Hz.
struct EQPreset {
    let name: String
    let gains: [Float]   // dB per band
    let preamp: Float    // dB global gain (negative = headroom)

    static let bandFrequencies: [Float] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
}

enum Presets {
    // v2 (2026-12-22): per-genre deltas seeded from **Apple Music's built-in EQ presets**
    // (read via AppleScript `EQ preset` band 1…10: 32/64/125/250/500/1k/2k/4k/8k/16k —
    // the same 10 bands we use). Transform: subtract the mean (shape only, no loudness
    // bias) then clamp to ±3 dB.
    // Source presets: 流行乐 → pop, 摇滚乐 → rock, 电子乐 → edm, 嘻哈音乐 → hiphop,
    // 爵士乐 → jazz, 古典 → classical, R&B → rnb, 增加声乐 → vocal. flat stays 0.
    // (Apple's numbers are taste presets, not measurements — but reproducible/citable.)
    static let all: [String: EQPreset] = {
        let zero: [Float] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        return [
            "flat":      EQPreset(name: "flat",      gains: zero, preamp: 0),
            "pop":       EQPreset(name: "pop",       gains: [-2.2, -1.7, -0.7, 1.3, 3.0, 3.0, 1.3, -0.7, -1.7, -2.2], preamp: 0),
            "rock":      EQPreset(name: "rock",      gains: [2.7, 1.7, 0.7, -0.8, -2.8, -3.0, -1.8, 0.2, 1.2, 2.2], preamp: 0),
            "edm":       EQPreset(name: "edm",       gains: [2.2, 1.8, -0.8, -2.0, -3.0, 0.2, -1.2, -0.8, 1.9, 2.8], preamp: 0),
            "hiphop":    EQPreset(name: "hiphop",    gains: [3.0, 2.5, -0.3, 1.2, -2.8, -2.8, -0.3, -2.3, 0.2, 1.2], preamp: 0),
            "jazz":      EQPreset(name: "jazz",      gains: [2.4, 1.4, -0.1, 0.6, -3.0, -3.0, -1.6, -0.1, 1.4, 2.1], preamp: 0),
            "classical": EQPreset(name: "classical", gains: [2.7, 1.7, 1.0, 0.5, -3.0, -3.0, -2.0, 0.2, 1.2, 1.7], preamp: 0),
            "rnb":       EQPreset(name: "rnb",       gains: [0.2, 3.0, 3.0, -1.1, -3.0, -3.0, -0.1, 0.2, 0.5, 1.3], preamp: 0),
            "vocal":     EQPreset(name: "vocal",     gains: [-1.9, -3.0, -3.0, 1.1, 3.0, 3.0, 2.5, 1.1, -0.5, -1.9], preamp: 0),
            // second batch from Apple's list: 舞曲 / 原声 / 钢琴曲 / 拉丁音乐 / 诵读音乐
            "dance":     EQPreset(name: "dance",     gains: [0.2, 3.0, 1.6, -3.0, -1.5, 0.3, 1.8, 1.1, 0.2, -3.0], preamp: 0),
            "acoustic":  EQPreset(name: "acoustic",  gains: [1.8, 1.7, 0.7, -2.2, -1.1, -1.5, 0.3, 0.9, 0.3, -1.1], preamp: 0),
            "piano":     EQPreset(name: "piano",     gains: [0.4, -0.6, -2.6, -0.1, 0.4, -1.1, 0.9, 1.9, 0.4, 0.9], preamp: 0),
            "latin":     EQPreset(name: "latin",     gains: [3.0, 1.9, -1.1, -1.1, -2.5, -2.5, -2.5, -1.1, 1.9, 3.0], preamp: 0),
            "speech":    EQPreset(name: "speech",    gains: [-3.0, -2.1, -1.6, -1.0, 1.8, 3.0, 3.0, 2.6, 0.9, -1.6], preamp: 0),
        ]
    }()

    /// Chinese labels for the menu / UI. Internal keys (used by overrides.json, logs, CLI) stay English.
    static let displayNames: [String: String] = [
        "flat": "平直",
        "pop": "流行",
        "rock": "摇滚",
        "edm": "电子",
        "hiphop": "嘻哈",
        "jazz": "爵士",
        "classical": "古典",
        "rnb": "节奏布鲁斯",
        "vocal": "人声",
        "dance": "舞曲",
        "acoustic": "原声",
        "piano": "钢琴",
        "latin": "拉丁",
        "speech": "诵读",
        // not in `all`: the temporary preset used by the manual EQ sliders
        "manual": "手动",
    ]

    static func displayName(_ key: String) -> String {
        displayNames[key] ?? key
    }

    /// Order of the manual-preset submenu.
    static let menuOrder: [String] = [
        "flat", "pop", "rock", "edm", "hiphop", "jazz", "classical", "rnb", "vocal",
        "dance", "acoustic", "piano", "latin", "speech",
    ]

    /// Accepts both the internal key (pop) and the Chinese label (流行).
    static func named(_ name: String) -> EQPreset? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let preset = all[trimmed.lowercased()] { return preset }
        if let key = displayNames.first(where: { $0.value == trimmed })?.key {
            return all[key]
        }
        return nil
    }

    /// Coarse genre → preset mapping (demo-grade).
    /// `matched == false` means nothing in the genre string hit → fall back to "flat" (平直,
    /// all-zero gains: don't colour what we can't identify).
    /// `title` is a secondary hint: Music files piano covers under genre "Instrumental",
    /// so "晴天 (钢琴版)" / "... Piano ..." should still land on the piano preset.
    static func forGenre(_ genre: String?, title: String = "") -> (preset: EQPreset, matched: Bool) {
        let t = title.lowercased()
        // Title keywords first: Music files piano / guitar covers under genre "Instrumental",
        // so read the title too (钢琴版 → piano, 吉他 → acoustic, …).
        let titleHints: [([String], String)] = [
            (["钢琴", "piano"], "piano"),
            (["吉他", "guitar", "unplugged"], "acoustic"),
            (["小提琴", "violin", "大提琴", "cello"], "classical"),
            (["remix", "混音"], "edm"),
            (["纯音乐", "器乐"], "acoustic"),
        ]
        for (keys, name) in titleHints where keys.contains(where: { t.contains($0) }) {
            return (all[name]!, true)
        }
        guard let raw = genre?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (all["flat"]!, false)
        }
        let g = raw.lowercased()

        // Localized genres from Apple Music, e.g. 国语流行 / 摇滚 / 说唱
        let chinese: [([String], String)] = [
            (["嘻哈", "说唱", "饶舌"], "hiphop"),
            (["摇滚", "金属", "朋克"], "rock"),
            (["舞曲"], "dance"),
            (["电子", "电音", "浩室", "铁克诺"], "edm"),
            (["爵士", "蓝调"], "jazz"),
            (["古典", "歌剧", "管弦"], "classical"),
            (["钢琴"], "piano"),
            (["拉丁"], "latin"),
            (["节奏布鲁斯", "灵魂乐"], "rnb"),
            (["人声", "播客", "有声书", "演讲"], "vocal"),
            (["诵读"], "speech"),
            (["原声带", "配乐"], "classical"),
            (["原声", "纯音乐", "器乐"], "acoustic"),
            (["流行", "国语", "华语", "粤语", "民谣", "乡村"], "pop"),
        ]
        for (keys, name) in chinese where keys.contains(where: { g.contains($0) }) {
            return (all[name]!, true)
        }

        // English genre names (Apple Music / MusicBrainz / iTunes)
        if g.contains("hip") || g.contains("rap") { return (all["hiphop"]!, true) }
        if g.contains("rock") || g.contains("metal") || g.contains("punk") { return (all["rock"]!, true) }
        if g.contains("dance") { return (all["dance"]!, true) }
        if g.contains("electro") || g.contains("edm") || g.contains("house")
            || g.contains("techno") || g.contains("trance") { return (all["edm"]!, true) }
        if g.contains("acoustic") { return (all["acoustic"]!, true) }
        if g.contains("instrumental") { return (all["acoustic"]!, true) }
        if g.contains("latin") { return (all["latin"]!, true) }
        if g.contains("piano") { return (all["piano"]!, true) }
        if g.contains("speech") || g.contains("spoken") { return (all["speech"]!, true) }
        if g.contains("jazz") || g.contains("blues") { return (all["jazz"]!, true) }
        if g.contains("classical") || g.contains("opera") || g.contains("orchestra") { return (all["classical"]!, true) }
        if g.contains("soundtrack") || g.contains("score") { return (all["classical"]!, true) }
        if g.contains("rnb") || g.contains("r&b") || g.contains("soul") { return (all["rnb"]!, true) }
        if g.contains("vocal") || g.contains("podcast") || g.contains("audiobook") || g.contains("speech") {
            return (all["vocal"]!, true)
        }
        if g.contains("pop") { return (all["pop"]!, true) }
        return (all["flat"]!, false)
    }
}
