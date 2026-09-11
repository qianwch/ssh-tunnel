import XCTest
@testable import SSHTunnel

final class AskpassTests: XCTestCase {
    let id = UUID(uuidString: "DEADBEEF-0000-4000-8000-000000000002")!

    func testNoEnvVarReturnsFalse() {
        let handled = Askpass.runIfNeeded(env: [:], args: ["/app"]) { _ in
            XCTFail("should not look up the password")
            return nil
        }
        XCTAssertFalse(handled)
    }

    func testInvalidUUIDReturnsFalse() {
        let handled = Askpass.runIfNeeded(
            env: ["SSHTUNNEL_ASKPASS_ID": "not-a-uuid"],
            args: ["/app"]
        ) { _ in nil }
        XCTAssertFalse(handled)
    }

    func testValidIDWithSecretReturnsTrueAndLooksUpByID() {
        var queried: UUID?
        let handled = Askpass.runIfNeeded(
            env: ["SSHTUNNEL_ASKPASS_ID": id.uuidString],
            args: ["/app", "Enter passphrase for key:"]
        ) { queried = $0; return "s3cret" }
        XCTAssertTrue(handled)
        XCTAssertEqual(queried, id)
    }

    func testYesNoPromptReturnsTrueWithoutSecretLookup() {
        let handled = Askpass.runIfNeeded(
            env: ["SSHTUNNEL_ASKPASS_ID": id.uuidString],
            args: ["/app", "Are you sure you want to continue connecting (yes/no/[fingerprint])?"]
        ) { _ in
            XCTFail("a yes/no prompt should not look up the password")
            return nil
        }
        XCTAssertTrue(handled)
    }

    func testMissingSecretStillReturnsTrue() {
        let handled = Askpass.runIfNeeded(
            env: ["SSHTUNNEL_ASKPASS_ID": id.uuidString],
            args: ["/app", "password:"]
        ) { _ in nil }
        XCTAssertTrue(handled)
    }
}
