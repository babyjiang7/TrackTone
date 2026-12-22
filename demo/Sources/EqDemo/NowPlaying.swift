import AppKit
import Foundation

struct NowPlayingInfo {
    let source: String
    let title: String
    let artist: String
    let genre: String?

    /// Dedup key (ignore genre differences on the same track).
    var identity: String { "\(source)|\(artist.lowercased())|\(title.lowercased())" }
    var display: String { artist.isEmpty ? title : "\(artist) – \(title)" }
}

/// Who is playing what.
///
/// Primary: the MediaRemote per-client bridge (tools/np_bridge/np_bridge.dylib, loaded inside
/// /usr/bin/perl via DynaLoader — the private MediaRemote APIs don't answer plain processes).
/// It covers every player that registers with the system: Music, Spotify, browsers (WebKit),
/// Podcasts, 网易云 / QQ音乐 … and picks the client that reports "playing".
///
/// Fallback (bridge missing or returned nothing): the old AppleScript probe for Music/Spotify.
/// Genre only exists on Music — fetched through AppleScript and merged in.
enum NowPlayingProbe {
    static func current() -> NowPlayingInfo? {
        if let info = viaMediaRemote() { return info }
        return viaAppleScript()
    }

    // MARK: MediaRemote bridge

    private static let bridgeScript = "use DynaLoader; DynaLoader::dl_load_file($ARGV[0], 0) or die $!;"

    private static func bridgePath() -> String? {
        if let env = ProcessInfo.processInfo.environment["EQDEMO_NP_BRIDGE"], !env.isEmpty { return env }
        if let url = Bundle.main.resourceURL?.appendingPathComponent("np_bridge.dylib"),
           FileManager.default.fileExists(atPath: url.path) {
            return url.path
        }
        return nil
    }

    private static func viaMediaRemote() -> NowPlayingInfo? {
        guard let path = bridgePath() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", bridgeScript, path]
        var env = ProcessInfo.processInfo.environment
        env["NP_BRIDGE"] = "1"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }

        // First client that reports playing and has a title.
        let playing = rows.filter {
            ($0["playing"] as? Bool) == true && !(($0["title"] as? String) ?? "").isEmpty
        }
        guard let row = playing.first,
              let title = row["title"] as? String else { return nil }
        // Videos / podcasts often have no artist at all.
        let artist = (row["artist"] as? String) ?? ""

        let bundleID = row["bundleIdentifier"] as? String ?? ""
        let source = sourceName(for: bundleID, pid: row["processIdentifier"] as? Int)

        // MediaRemote carries no genre. For Apple Music the AppleScript probe gives us the
        // genre (and doubles as a title/artist cross-check); others go MusicBrainz/iTunes.
        var genre: String? = nil
        if bundleID == "com.apple.Music", let apple = probeMusic(),
           apple.title == title, apple.artist == artist {
            genre = apple.genre
        }
        return NowPlayingInfo(source: source, title: title, artist: artist, genre: genre)
    }

    private static func sourceName(for bundleID: String, pid: Int?) -> String {
        switch bundleID {
        case "com.apple.Music": return "Music"
        case "com.spotify.client": return "Spotify"
        case "com.apple.Safari": return "Safari"
        case "com.apple.WebKit.GPU": return "WebKit"
        case "com.google.Chrome": return "Chrome"
        case "com.apple.Podcasts": return "Podcasts"
        case "com.netease.163music": return "网易云音乐"
        case "com.tencent.QQMusicMac", "com.tencent.QQMusic": return "QQ音乐"
        default:
            // Unknown player → its localized app name (e.g. QuickTime Player), else the bundle id.
            if let pid = pid,
               let app = NSRunningApplication(processIdentifier: pid_t(pid)),
               let name = app.localizedName, !name.isEmpty {
                return name
            }
            return bundleID.isEmpty ? "Now Playing" : bundleID
        }
    }

    // MARK: AppleScript fallback

    private static func viaAppleScript() -> NowPlayingInfo? {
        if isRunning("com.apple.Music"), let info = probeMusic() { return info }
        if isRunning("com.spotify.client"), let info = probeSpotify() { return info }
        return nil
    }

    private static func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    private static func osascript(_ source: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func probeMusic() -> NowPlayingInfo? {
        let script = """
        with timeout of 2 seconds
            tell application id "com.apple.Music"
                if player state is playing then
                    return (name of current track) & (ASCII character 9) & (artist of current track) & (ASCII character 9) & (genre of current track)
                end if
            end tell
        end timeout
        """
        guard let out = osascript(script) else { return nil }
        let parts = out.components(separatedBy: "\t")
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        let genre = parts.count > 2 && !parts[2].isEmpty ? parts[2] : nil
        return NowPlayingInfo(source: "Music", title: parts[0], artist: parts[1], genre: genre)
    }

    private static func probeSpotify() -> NowPlayingInfo? {
        let script = """
        with timeout of 2 seconds
            tell application id "com.spotify.client"
                if player state is playing then
                    return (name of current track) & (ASCII character 9) & (artist of current track)
                end if
            end tell
        end timeout
        """
        guard let out = osascript(script) else { return nil }
        let parts = out.components(separatedBy: "\t")
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return NowPlayingInfo(source: "Spotify", title: parts[0], artist: parts[1], genre: nil)
    }
}
