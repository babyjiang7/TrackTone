import Foundation

/// Remembers a preset the user picked for a track (feedback loop): next time that track
/// plays, auto-follow uses the remembered preset instead of guessing from the genre.
///
/// Stored at ~/Library/Application Support/EqDemo/overrides.json:
///   { "tracks": { "<artist>|<title>": "classical", ... } }
final class OverrideStore {
    struct Store: Codable {
        var tracks: [String: String] = [:]
        var artists: [String: String] = [:]

        enum CodingKeys: String, CodingKey { case tracks, artists }

        init() {}

        /// decodeIfPresent so older files without "artists" still load.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tracks = try container.decodeIfPresent([String: String].self, forKey: .tracks) ?? [:]
            artists = try container.decodeIfPresent([String: String].self, forKey: .artists) ?? [:]
        }
    }

    private(set) var store = Store()
    private let fileURL: URL

    /// Default location in Application Support.
    convenience init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        self.init(fileURL: support
            .appendingPathComponent("EqDemo", isDirectory: true)
            .appendingPathComponent("overrides.json"))
    }

    /// Explicit file (tests).
    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    static func trackKey(artist: String, title: String) -> String {
        "\(artist.lowercased())|\(title.lowercased())"
    }

    func preset(for info: NowPlayingInfo) -> String? {
        store.tracks[Self.trackKey(artist: info.artist, title: info.title)]
    }

    func remember(preset: String, for info: NowPlayingInfo) {
        store.tracks[Self.trackKey(artist: info.artist, title: info.title)] = preset
        save()
    }

    func forget(_ info: NowPlayingInfo) {
        store.tracks.removeValue(forKey: Self.trackKey(artist: info.artist, title: info.title))
        save()
    }

    // MARK: Artist-level memory ("这位歌手都用 …")

    static func artistKey(_ artist: String) -> String {
        artist.lowercased()
    }

    func artistPreset(for info: NowPlayingInfo) -> String? {
        store.artists[Self.artistKey(info.artist)]
    }

    func rememberArtist(preset: String, for info: NowPlayingInfo) {
        store.artists[Self.artistKey(info.artist)] = preset
        save()
    }

    func forgetArtist(_ info: NowPlayingInfo) {
        store.artists.removeValue(forKey: Self.artistKey(info.artist))
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(Store.self, from: data) else { return }
        store = decoded
    }

    private func save() {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(store) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Persisted menu-bar toggles (autoFollow / analysisOn) so a restart keeps them.
/// Stored next to overrides.json: ~/Library/Application Support/EqDemo/settings.json
final class SettingsStore {
    struct Settings: Codable {
        var autoFollow: Bool = true
        var analysisOn: Bool = true
        /// Manual EQ from the slider window (band gains + preamp); nil = not in manual mode.
        var manualGains: [Float]? = nil
        var manualPreamp: Float? = nil
    }

    private(set) var settings = Settings()
    private let fileURL: URL

    convenience init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        self.init(fileURL: support
            .appendingPathComponent("EqDemo", isDirectory: true)
            .appendingPathComponent("settings.json"))
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            settings = decoded
        }
    }

    func update(_ newSettings: Settings) {
        settings = newSettings
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(newSettings) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
