import Foundation

struct LRCLine: Equatable {
    let time: TimeInterval
    let text: String
}

struct LRCLyrics {
    let lines: [LRCLine]
    let plain: String?

    func currentLine(at position: TimeInterval) -> (current: LRCLine?, next: LRCLine?) {
        guard !lines.isEmpty else { return (nil, nil) }
        var currentIndex: Int?
        for (index, line) in lines.enumerated() {
            if line.time <= position {
                currentIndex = index
            } else {
                break
            }
        }
        guard let currentIndex else { return (nil, lines.first) }
        let next = currentIndex + 1 < lines.count ? lines[currentIndex + 1] : nil
        return (lines[currentIndex], next)
    }
}

enum LRCLIBError: Error {
    case notFound
    case invalidResponse
}

/// Free, no-key synced-lyrics lookup: https://lrclib.net/docs
final class LRCLIBClient {
    private let session: URLSession
    private var cache: [String: LRCLyrics] = [:]

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Pass the duration when known: LRCLIB often has several recordings of a
    /// song (radio edit, extended, live) whose line timings differ, and picks
    /// one within ~2s of it. If that has no timings, looks for the same song
    /// under a longer artist credit, then falls back to any recording.
    func fetchLyrics(trackName: String, artistName: String, duration: TimeInterval? = nil) async throws -> LRCLyrics {
        let durationSeconds = duration.flatMap { $0 > 0 ? Int($0.rounded()) : nil }
        let cacheKey = "\(artistName.lowercased())::\(trackName.lowercased())::\(durationSeconds ?? 0)"
        if let cached = cache[cacheKey] { return cached }

        let lyrics: LRCLyrics
        if let durationSeconds,
           let matched = try? await requestLyrics(trackName: trackName, artistName: artistName, duration: durationSeconds),
           !matched.lines.isEmpty {
            lyrics = matched
        } else if let duration, durationSeconds != nil,
                  let found = try? await searchSyncedLyrics(trackName: trackName, artistName: artistName, duration: duration) {
            lyrics = found
        } else {
            lyrics = try await requestLyrics(trackName: trackName, artistName: artistName, duration: nil)
        }
        cache[cacheKey] = lyrics
        return lyrics
    }

    private func requestLyrics(trackName: String, artistName: String, duration: Int?) async throws -> LRCLyrics {

        var components = URLComponents(string: "https://lrclib.net/api/get")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: trackName),
            URLQueryItem(name: "artist_name", value: artistName)
        ]
        if let duration {
            components.queryItems?.append(URLQueryItem(name: "duration", value: String(duration)))
        }

        guard let url = components.url else { throw LRCLIBError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("LyricsApp/1.0 (personal project)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LRCLIBError.invalidResponse }
        guard http.statusCode == 200 else { throw LRCLIBError.notFound }

        let decoded = try JSONDecoder().decode(LRCLIBResponse.self, from: data)
        return Self.parse(decoded)
    }

    /// Players often report one artist ("Pritam") where LRCLIB's timed entry
    /// credits several ("Irshad Kamil; Mohit Chauhan; Pritam"), which the
    /// exact lookup misses. Title, artist and length must all agree, since a
    /// wrong match would show another song's lyrics.
    private func searchSyncedLyrics(trackName: String, artistName: String, duration: TimeInterval) async throws -> LRCLyrics? {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [URLQueryItem(name: "q", value: "\(Self.baseTitle(trackName)) \(artistName)")]
        guard let url = components.url else { throw LRCLIBError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("LyricsApp/1.0 (personal project)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LRCLIBError.notFound }

        let title = Self.baseTitle(trackName)
        let artists = Self.artistNames(artistName)
        func lengthError(_ result: LRCLIBResponse) -> TimeInterval {
            abs((result.duration ?? .infinity) - duration)
        }
        return try JSONDecoder().decode([LRCLIBResponse].self, from: data)
            .filter { result in
                lengthError(result) <= 2
                    && Self.baseTitle(result.trackName ?? "") == title
                    && !artists.isDisjoint(with: Self.artistNames(result.artistName ?? ""))
            }
            .sorted { lengthError($0) < lengthError($1) }
            .lazy
            .map(Self.parse)
            .first { !$0.lines.isEmpty }
    }

    /// Lowercased title without a trailing `(From "...")`, `[...]` or ` - ...`.
    private static func baseTitle(_ title: String) -> String {
        let base = title.replacingOccurrences(of: #"\s*([\(\[]| - ).*$"#, with: "", options: .regularExpression)
        return (base.isEmpty ? title : base).lowercased().trimmingCharacters(in: .whitespaces)
    }

    private static func artistNames(_ credit: String) -> Set<String> {
        Set(credit.lowercased()
            .components(separatedBy: CharacterSet(charactersIn: ",;&"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
    }

    private static func parse(_ response: LRCLIBResponse) -> LRCLyrics {
        guard let synced = response.syncedLyrics, !synced.isEmpty else {
            return LRCLyrics(lines: [], plain: response.plainLyrics)
        }

        let lines: [LRCLine] = synced.split(separator: "\n").compactMap { rawLine in
            parseLRCLine(String(rawLine))
        }
        return LRCLyrics(lines: lines, plain: response.plainLyrics)
    }

    /// Parses a single "[mm:ss.xx]lyric text" line.
    private static func parseLRCLine(_ line: String) -> LRCLine? {
        guard line.hasPrefix("["), let closeIndex = line.firstIndex(of: "]") else { return nil }
        let timeString = line[line.index(after: line.startIndex)..<closeIndex]
        let text = String(line[line.index(after: closeIndex)...]).trimmingCharacters(in: .whitespaces)

        let parts = timeString.split(separator: ":")
        guard parts.count == 2,
              let minutes = Double(parts[0]),
              let seconds = Double(parts[1]) else { return nil }

        return LRCLine(time: minutes * 60 + seconds, text: text)
    }
}

private struct LRCLIBResponse: Codable {
    let trackName: String?
    let artistName: String?
    let duration: Double?
    let plainLyrics: String?
    let syncedLyrics: String?
}
