import Foundation

private enum TrackToneSupportPaths {
    static let appSupport: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    static let newDirectory = appSupport.appendingPathComponent("TrackTone", isDirectory: true)
    static let legacyDirectory = appSupport.appendingPathComponent("EqDemo", isDirectory: true)

    static func newURL(fileName: String) -> URL {
        newDirectory.appendingPathComponent(fileName)
    }

    static func legacyURL(fileName: String) -> URL {
        legacyDirectory.appendingPathComponent(fileName)
    }

    static func migrate(_ data: Data, fileName: String) {
        try? FileManager.default.createDirectory(at: newDirectory, withIntermediateDirectories: true)
        try? data.write(to: newURL(fileName: fileName), options: .atomic)
    }
}

/// Remembers a preset the user picked for a track (feedback loop): next time that track
/// plays, auto-follow uses the remembered preset instead of guessing from the genre.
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

    convenience init() {
        let newURL = TrackToneSupportPaths.newURL(fileName: "overrides.json")
        if !FileManager.default.fileExists(atPath: newURL.path),
           let data = try? Data(contentsOf: TrackToneSupportPaths.legacyURL(fileName: "overrides.json")),
           (try? JSONDecoder().decode(Store.self, from: data)) != nil {
            TrackToneSupportPaths.migrate(data, fileName: "overrides.json")
        }
        self.init(fileURL: newURL)
    }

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

    static func artistKey(_ artist: String) -> String { artist.lowercased() }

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

/// Persisted menu-bar toggles and manual EQ curve.
final class SettingsStore {
    struct Settings: Codable {
        // Safe defaults keep the built-in speakers close to their tuned system output.
        // Users can enable automatic follow and spectral correction from the menu.
        var autoFollow: Bool = false
        var analysisOn: Bool = false
        var manualGains: [Float]? = nil
        var manualPreamp: Float? = nil
    }

    private(set) var settings = Settings()
    private let fileURL: URL

    convenience init() {
        let newURL = TrackToneSupportPaths.newURL(fileName: "settings.json")
        if !FileManager.default.fileExists(atPath: newURL.path),
           let data = try? Data(contentsOf: TrackToneSupportPaths.legacyURL(fileName: "settings.json")) {
            TrackToneSupportPaths.migrate(data, fileName: "settings.json")
        }
        self.init(fileURL: newURL)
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
