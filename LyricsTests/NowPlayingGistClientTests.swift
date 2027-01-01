import XCTest
@testable import Lyrics

final class NowPlayingGistClientTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.requestHandler = nil
        URLProtocolStub.lastRequest = nil
        URLProtocolStub.lastRequestBody = nil
        super.tearDown()
    }

    private func makeClient() -> NowPlayingGistClient {
        NowPlayingGistClient(session: URLProtocolStub.makeSession()) { key in "test-\(key)" }
    }

    /// Wraps relay JSON the way the GitHub API returns a gist.
    private func gist(file: String = "nowplaying.json", _ content: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["files": [file: ["content": content]]])
    }

    func testReturnsTheTrackPublishedByTheRelay() async throws {
        let body = try gist(#"{"track":"Song","artist":"Artist","elapsedSeconds":12.5,"updatedAt":"2026-05-01T10:00:00Z","duration":200,"positionIsExact":true}"#)
        URLProtocolStub.requestHandler = { _ in (200, body) }

        let match = try await makeClient().fetchCurrentTrack()

        XCTAssertEqual(match?.trackName, "Song")
        XCTAssertEqual(match?.elapsedSeconds, 12.5)
        XCTAssertEqual(match?.positionIsExact, true)
    }

    func testReturnsNilWhenTheRelayReportsNothingPlaying() async throws {
        let body = try gist(#"{"track":"","artist":"","elapsedSeconds":0,"updatedAt":"2026-05-01T10:00:00Z","duration":null}"#)
        URLProtocolStub.requestHandler = { _ in (200, body) }

        let match = try await makeClient().fetchCurrentTrack()

        XCTAssertNil(match)
    }

    func testSendsTheTokenAndBypassesCaches() async throws {
        let body = try gist(#"{"track":"","artist":"","elapsedSeconds":0,"updatedAt":"2026-05-01T10:00:00Z"}"#)
        URLProtocolStub.requestHandler = { _ in (200, body) }

        _ = try await makeClient().fetchCurrentTrack()

        let request = try XCTUnwrap(URLProtocolStub.lastRequest)
        XCTAssertEqual(request.url?.path, "/gists/test-NowPlayingGistID")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token test-GitHubToken")
        XCTAssertEqual(request.url?.query?.hasPrefix("_="), true)
    }

    func testRejectsFailedResponsesAndGistsWithoutTheFile() async throws {
        let wrongFile = try gist(file: "other.json", "{}")
        for (status, body) in [(401, Data()), (500, Data()), (200, wrongFile)] {
            URLProtocolStub.requestHandler = { _ in (status, body) }
            do {
                _ = try await makeClient().fetchCurrentTrack()
                XCTFail("Expected an error for status \(status)")
            } catch is NowPlayingGistError {
                // expected
            }
        }
    }
}
