import XCTest
@testable import SSHTunnel

final class StderrClassifierTests: XCTestCase {
    func testPermissionDenied() {
        XCTAssertEqual(
            StderrClassifier.classify("user@host: Permission denied (publickey,password)."),
            .authFailed
        )
    }

    func testTooManyAuthFailures() {
        XCTAssertEqual(
            StderrClassifier.classify("Received disconnect from 1.2.3.4: Too many authentication failures"),
            .authFailed
        )
    }

    func testAddressAlreadyInUse() {
        XCTAssertEqual(
            StderrClassifier.classify("bind [127.0.0.1]:1080: Address already in use"),
            .portInUse
        )
    }

    func testHostKeyChanged() {
        XCTAssertEqual(
            StderrClassifier.classify("""
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            """),
            .hostKeyChanged
        )
    }

    func testUnknownIsTransient() {
        XCTAssertEqual(StderrClassifier.classify("Connection timed out"), .transient)
        XCTAssertEqual(StderrClassifier.classify(""), .transient)
    }

    func testMixedMultilineAuthFailedBeatsNoise() {
        let tail = """
        Warning: Permanently added 'host1' (ED25519) to the list of known hosts.
        debug1: Connection established.
        user@host1: Permission denied (publickey).
        Connection closed by 1.2.3.4 port 22
        """
        XCTAssertEqual(StderrClassifier.classify(tail), .authFailed)
    }

    func testMixedMultilineHostKeyChangedBeatsNoise() {
        let tail = """
        Someone could be eavesdropping on you right now (man-in-the-middle attack)!
        @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
        Host key verification failed.
        Connection timed out
        """
        XCTAssertEqual(StderrClassifier.classify(tail), .hostKeyChanged)
    }
}
