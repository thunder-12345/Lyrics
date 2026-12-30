import XCTest
@testable import Lyrics

final class DiagnosticLogTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testEntriesSurviveANewInstanceAndCanBeCleared() {
        let first = DiagnosticLog(directory: directory)
        first.append("one")
        first.append("two\nlines")
        XCTAssertTrue(first.contents().contains("one"))

        let second = DiagnosticLog(directory: directory)
        XCTAssertEqual(second.contents().split(separator: "\n").count, 2)

        second.clear()
        XCTAssertEqual(second.contents(), "")
    }

    func testOldEntriesAreDroppedOnceTheLimitIsReached() {
        let log = DiagnosticLog(directory: directory, maxBytes: 1000)
        for i in 0..<100 { log.append("entry-\(i).") }

        let contents = log.contents()
        XCTAssertLessThanOrEqual(contents.utf8.count, 1000)
        XCTAssertTrue(contents.contains("entry-99."))
        XCTAssertFalse(contents.contains("entry-0."))
    }
}
