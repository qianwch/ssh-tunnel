import XCTest
@testable import SSHTunnel

final class BackoffTests: XCTestCase {
    func testExponentialSequenceWithCap() {
        XCTAssertEqual(Backoff.delay(attempt: 0), 1)
        XCTAssertEqual(Backoff.delay(attempt: 1), 2)
        XCTAssertEqual(Backoff.delay(attempt: 2), 4)
        XCTAssertEqual(Backoff.delay(attempt: 3), 8)
        XCTAssertEqual(Backoff.delay(attempt: 4), 16)
        XCTAssertEqual(Backoff.delay(attempt: 5), 32)
        XCTAssertEqual(Backoff.delay(attempt: 6), 60)
        XCTAssertEqual(Backoff.delay(attempt: 7), 60)
        XCTAssertEqual(Backoff.delay(attempt: 100), 60)
    }
}
