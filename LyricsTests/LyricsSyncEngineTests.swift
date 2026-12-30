import XCTest
@testable import Lyrics

@MainActor
final class LyricsSyncEngineTests: XCTestCase {
    private static let displayModeKey = "com.jayant.lyrics.displayMode"
    private static let syncOffsetKey = "com.jayant.lyrics.syncOffset"

    private var tempDir: URL!
    private var engine: LyricsSyncEngine!

    private final class Counter {
        var value = 0
    }

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: Self.syncOffsetKey)
        UserDefaults.standard.removeObject(forKey: Self.displayModeKey)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        URLProtocolStub.requestHandler = { _ in (404, Data()) }
        let session = URLProtocolStub.makeSession()
        engine = LyricsSyncEngine(
            lrclib: LRCLIBClient(session: session),
            lyricsOvh: LyricsOvhClient(session: session),
            localizationCache: LyricsLocalizationCache(directory: tempDir),
            translator: GeminiTranslationClient(session: session, apiKeyProvider: { "test-key" })
        )
    }

    override func tearDown() {
        engine.stop()
        engine = nil
        URLProtocolStub.requestHandler = nil
        URLProtocolStub.lastRequest = nil
        URLProtocolStub.lastRequestBody = nil
        UserDefaults.standard.removeObject(forKey: Self.displayModeKey)
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        UserDefaults.standard.removeObject(forKey: Self.syncOffsetKey)
        super.tearDown()
    }

    private func track(
        _ name: String = "Song",
        artist: String = "Artist",
        elapsed: Double = 0,
        playingSince: Date = Date(),
        duration: Double? = 200,
        exact: Bool? = nil
    ) -> TrackMatch {
        TrackMatch(
            trackName: name,
            artistName: artist,
            elapsedSeconds: elapsed,
            matchedAt: playingSince,
            durationSeconds: duration,
            positionIsExact: exact
        )
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func syncedLyricsJSON() -> Data {
        let json = """
        {"trackName":"Song","artistName":"Artist","plainLyrics":null,"syncedLyrics":\
        "[00:01.00]I got the first line right here\\n[00:10.00]And the second line is coming now"}
        """
        return Data(json.utf8)
    }

    // MARK: - New track / same track

    func testNewTrackSetsMatchAndPlayingStatus() {
        let fetched = track("Hello", artist: "Adele")

        engine.handleFetchedTrack(fetched)

        XCTAssertEqual(engine.currentMatch, fetched)
        XCTAssertFalse(engine.isPaused)
        XCTAssertTrue(engine.statusText.contains("Hello"))
        XCTAssertTrue(engine.statusText.contains("Adele"))
    }

    func testSameTrackWhilePlayingKeepsExistingAnchor() {
        let first = track(elapsed: 30)
        engine.handleFetchedTrack(first)

        engine.handleFetchedTrack(track(elapsed: 99))

        XCTAssertEqual(engine.currentMatch, first, "A repeat fetch of the playing track must not reset position tracking")
    }

    func testDifferentTrackReplacesMatchAndClearsOldLines() async {
        URLProtocolStub.requestHandler = { _ in (200, self.syncedLyricsJSON()) }
        engine.handleFetchedTrack(track("One", elapsed: 5))
        await waitUntil { !engine.currentLine.isEmpty }
        XCTAssertFalse(engine.currentLine.isEmpty)

        let second = track("Two", elapsed: 0)
        engine.handleFetchedTrack(second)

        XCTAssertEqual(engine.currentMatch, second)
        XCTAssertEqual(engine.currentLine, "", "The previous song's line must not linger under the new title")
        XCTAssertEqual(engine.nextLine, "")
    }

    // MARK: - Pause / resume

    func testNilFetchMarksPaused() {
        engine.handleFetchedTrack(track())

        engine.handleFetchedTrack(nil)

        XCTAssertTrue(engine.isPaused)
        XCTAssertTrue(engine.statusText.contains("Nothing playing"))
    }

    func testResumeReanchorsFromFrozenPositionNotTheUnreliableFreshReading() {
        engine.handleFetchedTrack(track(elapsed: 100, playingSince: Date().addingTimeInterval(-5)))
        engine.handleFetchedTrack(nil)

        // MediaRemote reads elapsedTime as 0 right at the resume boundary.
        engine.handleFetchedTrack(track(elapsed: 0))

        let resumed = engine.currentMatch
        XCTAssertFalse(engine.isPaused)
        XCTAssertNotNil(resumed)
        XCTAssertEqual(resumed?.elapsedSeconds ?? 0, 105, accuracy: 1.0)
        XCTAssertEqual(resumed?.currentPlaybackPosition() ?? 0, 105, accuracy: 1.0)
    }

    func testResumeOfSameTrackDoesNotRefetchLyrics() async {
        let requests = Counter()
        URLProtocolStub.requestHandler = { _ in
            requests.value += 1
            return (200, self.syncedLyricsJSON())
        }
        engine.handleFetchedTrack(track(elapsed: 5))
        await waitUntil { !engine.currentLine.isEmpty }
        let requestsAfterFirstFetch = requests.value
        XCTAssertGreaterThan(requestsAfterFirstFetch, 0)

        engine.handleFetchedTrack(nil)
        engine.handleFetchedTrack(track(elapsed: 0))
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(requests.value, requestsAfterFirstFetch)
    }

    func testPausedPositionIsFrozenSoLongPausesDoNotAdvanceIt() {
        engine.handleFetchedTrack(track(elapsed: 50, playingSince: Date()))
        engine.handleFetchedTrack(nil)

        engine.handleFetchedTrack(track(elapsed: 0))

        // Position was ~50 when paused; resume counts forward from there,
        // regardless of how much wall-clock time the pause lasted.
        XCTAssertEqual(engine.currentMatch?.elapsedSeconds ?? 0, 50, accuracy: 1.0)
    }

    // MARK: - Exact positions from the relay

    func testNewerExactPositionCorrectsAPlayingTrack() {
        let start = Date().addingTimeInterval(-20)
        engine.handleFetchedTrack(track(elapsed: 0, playingSince: start, exact: true))

        let afterSeek = track(elapsed: 90, playingSince: Date(), exact: true)
        engine.handleFetchedTrack(afterSeek)

        XCTAssertEqual(engine.currentMatch, afterSeek)
    }

    func testOlderExactPositionIsIgnored() {
        let current = track(elapsed: 90, playingSince: Date(), exact: true)
        engine.handleFetchedTrack(current)

        engine.handleFetchedTrack(track(elapsed: 0, playingSince: Date().addingTimeInterval(-20), exact: true))

        XCTAssertEqual(engine.currentMatch, current)
    }

    func testResumeUsesExactPositionInsteadOfTheLateFrozenOne() {
        // The pause is only confirmed ~5s late, so the frozen position is
        // ahead of where the song really stopped.
        engine.handleFetchedTrack(track(elapsed: 100, playingSince: Date().addingTimeInterval(-6), exact: true))
        engine.handleFetchedTrack(nil)

        engine.handleFetchedTrack(track(elapsed: 100, playingSince: Date(), exact: true))

        XCTAssertFalse(engine.isPaused)
        XCTAssertEqual(engine.currentMatch?.currentPlaybackPosition() ?? 0, 100, accuracy: 0.5)
    }

    func testSyncOffsetShiftsLyricsAndPersists() async {
        URLProtocolStub.requestHandler = { _ in (200, self.syncedLyricsJSON()) }
        engine.handleFetchedTrack(track(elapsed: 5))
        await waitUntil { !engine.currentLine.isEmpty }
        XCTAssertEqual(engine.currentLine, "I got the first line right here")

        engine.syncOffset = 5

        XCTAssertEqual(engine.currentLine, "And the second line is coming now")
        XCTAssertEqual(LyricsSyncEngine().syncOffset, 5)
    }

    // MARK: - Burst polling

    func testBurstPollingDoesNotStartPastTheEndOrWithZeroDuration() {
        engine.handleFetchedTrack(track("Overrun", elapsed: 210, duration: 200))
        engine.tick()
        XCTAssertFalse(engine.isBurstPolling)

        engine.handleFetchedTrack(track("Unknown length", elapsed: 3, duration: 0))
        engine.tick()
        XCTAssertFalse(engine.isBurstPolling)
    }

    func testBurstPollingStartsWhenTrackIsAlmostOver() {
        engine.handleFetchedTrack(track(elapsed: 199.5, duration: 200))

        engine.tick()

        XCTAssertTrue(engine.isBurstPolling)
        engine.stop()
    }

    func testBurstPollingDoesNotStartMidTrack() {
        engine.handleFetchedTrack(track(elapsed: 10, duration: 200))

        engine.tick()

        XCTAssertFalse(engine.isBurstPolling)
    }

    func testBurstPollingDoesNotStartWithoutDuration() {
        engine.handleFetchedTrack(track(elapsed: 199.5, duration: nil))

        engine.tick()

        XCTAssertFalse(engine.isBurstPolling)
    }

    func testBurstPollingDoesNotStartWhilePaused() {
        engine.handleFetchedTrack(track(elapsed: 199.5, duration: 200))
        engine.handleFetchedTrack(nil)

        engine.tick()

        XCTAssertFalse(engine.isBurstPolling)
    }

    func testBurstPollingStopsWhenANewTrackArrives() {
        engine.handleFetchedTrack(track("Ending", elapsed: 199.5, duration: 200))
        engine.tick()
        XCTAssertTrue(engine.isBurstPolling)

        engine.handleFetchedTrack(track("Next", elapsed: 0, duration: 200))

        XCTAssertFalse(engine.isBurstPolling)
        engine.stop()
    }

    // MARK: - Lyrics fetch and fallback

    func testShowsSyncedLinesForTheCurrentPosition() async {
        URLProtocolStub.requestHandler = { _ in (200, self.syncedLyricsJSON()) }

        engine.handleFetchedTrack(track(elapsed: 5))
        await waitUntil { !engine.currentLine.isEmpty }

        XCTAssertEqual(engine.currentLine, "I got the first line right here")
        XCTAssertEqual(engine.nextLine, "And the second line is coming now")
    }

    func testTickAdvancesToTheLaterLineAsTimePasses() async {
        URLProtocolStub.requestHandler = { _ in (200, self.syncedLyricsJSON()) }

        engine.handleFetchedTrack(track(elapsed: 12))
        await waitUntil { !engine.currentLine.isEmpty }
        engine.tick()

        XCTAssertEqual(engine.currentLine, "And the second line is coming now")
    }

    func testFallsBackToPlainLyricsWhenLRCLIBHasNothing() async {
        URLProtocolStub.requestHandler = { request in
            if request.url?.host == "api.lyrics.ovh" {
                return (200, Data(#"{"lyrics":"plain words only"}"#.utf8))
            }
            return (404, Data())
        }

        engine.handleFetchedTrack(track(elapsed: 5))
        await waitUntil { !engine.currentLine.isEmpty }

        XCTAssertEqual(engine.currentLine, "plain words only")
        XCTAssertEqual(engine.nextLine, "(unsynced lyrics)")
    }

    func testReportsNoLyricsWhenEveryProviderFails() async {
        URLProtocolStub.requestHandler = { _ in (404, Data()) }

        engine.handleFetchedTrack(track("Obscure", elapsed: 5))
        await waitUntil { engine.statusText.contains("no lyrics found") }

        XCTAssertTrue(engine.statusText.contains("no lyrics found"))
        XCTAssertEqual(engine.currentLine, "")
    }
}
