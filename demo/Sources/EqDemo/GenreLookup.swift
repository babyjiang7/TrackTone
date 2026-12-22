import Foundation

struct GenreLookupResult {
    let genre: String
    let provider: String
    let detail: String
}

/// Genre lookup for the current track when the player's own genre tag is missing or
/// doesn't map: MusicBrainz first (community genre votes, count-weighted), iTunes Search
/// as fallback (verified against the artist name).
enum GenreLookup {
    private static let userAgent = "EqDemo/0.1 (local demo; macOS)"

    static func lookup(artist: String, title: String) -> GenreLookupResult? {
        if let mb = musicBrainz(artist: artist, title: title) { return mb }
        if let it = iTunes(artist: artist, title: title) { return it }
        return nil
    }

    // MARK: - MusicBrainz

    private struct MBRecordingSearch: Decodable {
        struct Artist: Decodable { let id: String; let name: String }
        struct ArtistCredit: Decodable {
            let name: String?
            let artist: Artist?
        }
        struct ReleaseGroup: Decodable {
            let id: String
            let primaryType: String?
            let secondaryTypes: [String]?

            enum CodingKeys: String, CodingKey {
                case id
                case primaryType = "primary-type"
                case secondaryTypes = "secondary-types"
            }
        }
        struct Release: Decodable {
            let releaseGroup: ReleaseGroup?
            enum CodingKeys: String, CodingKey {
                case releaseGroup = "release-group"
            }
        }
        struct Recording: Decodable {
            let id: String
            let title: String
            let score: Int?
            let artistCredit: [ArtistCredit]?
            let releases: [Release]?

            enum CodingKeys: String, CodingKey {
                case id, title, score, releases
                case artistCredit = "artist-credit"
            }
        }
        let recordings: [Recording]?
    }

    private struct MBGenre: Decodable { let name: String; let count: Int? }
    private struct MBGenres: Decodable { let genres: [MBGenre]? }

    private static func musicBrainz(artist: String, title: String) -> GenreLookupResult? {
        guard let search = mbGet(
            path: "/recording",
            query: [
                URLQueryItem(name: "query", value: "artist:\"\(luceneEscaped(artist))\" AND recording:\"\(luceneEscaped(title))\""),
                URLQueryItem(name: "fmt", value: "json"),
                URLQueryItem(name: "limit", value: "8"),
            ],
            as: MBRecordingSearch.self
        ), let recordings = search.recordings, !recordings.isEmpty else {
            return nil
        }

        // Best recording whose credited artist matches ours
        var chosen: MBRecordingSearch.Recording?
        for recording in recordings {
            let credits = (recording.artistCredit ?? []).compactMap { $0.artist }
            if credits.contains(where: { namesRoughlyMatch($0.name, artist) }) {
                chosen = recording
                break
            }
        }
        guard let recording = chosen else { return nil }

        // 1) Album (release-group) genres first — they describe this record better than the artist's career
        for release in recording.releases ?? [] {
            guard let group = release.releaseGroup else { continue }
            guard let genres = fetchGenres(entity: "release-group", mbid: group.id), !genres.isEmpty else { continue }
            if let top = topGenre(genres) {
                return GenreLookupResult(genre: top.name, provider: "MusicBrainz release-group", detail: "\(group.primaryType ?? "?") · \(top.name) ×\(top.count ?? 0)")
            }
        }

        // 2) Artist genres
        if let artistID = recording.artistCredit?.compactMap({ $0.artist }).first?.id,
           let genres = fetchGenres(entity: "artist", mbid: artistID),
           let top = topGenre(genres) {
            return GenreLookupResult(genre: top.name, provider: "MusicBrainz artist", detail: "\(top.name) ×\(top.count ?? 0)")
        }
        return nil
    }

    private static func fetchGenres(entity: String, mbid: String) -> [MBGenre]? {
        mbGet(path: "/\(entity)/\(mbid)", query: [
            URLQueryItem(name: "inc", value: "genres"),
            URLQueryItem(name: "fmt", value: "json"),
        ], as: MBGenres.self)?.genres
    }

    private static func topGenre(_ genres: [MBGenre]) -> MBGenre? {
        genres.max { ($0.count ?? 0) < ($1.count ?? 0) }
    }

    private static func luceneEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func namesRoughlyMatch(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let y = b.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x == y || x.contains(y) || y.contains(x)
    }

    /// GET with MusicBrainz politeness: retry once on 503/429, never throws.
    private static func mbGet<T: Decodable>(path: String, query: [URLQueryItem], as type: T.Type) -> T? {
        var components = URLComponents(string: "https://musicbrainz.org/ws/2\(path)")
        components?.queryItems = query
        guard let url = components?.url else { return nil }
        for attempt in 0..<2 {
            switch httpGet(url, headers: ["User-Agent": userAgent]) {
            case .ok(let data):
                return try? JSONDecoder().decode(T.self, from: data)
            case .status(let code) where code == 503 || code == 429:
                if attempt == 0 { Thread.sleep(forTimeInterval: 1.5) }
            default:
                return nil
            }
        }
        return nil
    }

    // MARK: - iTunes

    private struct ITunesSearch: Decodable {
        struct Item: Decodable {
            let artistName: String?
            let trackName: String?
            let primaryGenreName: String?
        }
        let results: [Item]?
    }

    private static func iTunes(artist: String, title: String) -> GenreLookupResult? {
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: "\(artist) \(title)"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "25"),
        ]
        guard let url = components?.url else { return nil }
        guard case .ok(let data) = httpGet(url, headers: ["User-Agent": userAgent]),
              let search = try? JSONDecoder().decode(ITunesSearch.self, from: data),
              let items = search.results else { return nil }

        for item in items {
            guard let itemArtist = item.artistName, namesRoughlyMatch(itemArtist, artist) else { continue }
            guard let genre = item.primaryGenreName, !genre.isEmpty else { continue }
            return GenreLookupResult(
                genre: genre,
                provider: "iTunes Search",
                detail: "\(itemArtist) – \(item.trackName ?? "?")"
            )
        }
        return nil
    }

    // MARK: - HTTP

    private enum HTTPResult {
        case ok(Data)
        case status(Int)
        case failed
    }

    /// Synchronous GET (called from a background queue only).
    private static func httpGet(_ url: URL, headers: [String: String]) -> HTTPResult {
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = "GET"
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }

        let semaphore = DispatchSemaphore(value: 0)
        var result: HTTPResult = .failed
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let http = response as? HTTPURLResponse, let data {
                result = (200..<300).contains(http.statusCode) ? .ok(data) : .status(http.statusCode)
            }
            semaphore.signal()
        }.resume()
        semaphore.wait()
        return result
    }
}
