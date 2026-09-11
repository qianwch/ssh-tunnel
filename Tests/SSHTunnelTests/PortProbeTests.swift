import Darwin
import XCTest
@testable import SSHTunnel

final class PortProbeTests: XCTestCase {
    /// Opens a listening socket on an ephemeral port on 127.0.0.1 and returns (fd, port)
    private func makeListeningSocket() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // let the kernel pick an ephemeral port
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        XCTAssertEqual(listen(fd, 1), 0)
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return (fd, UInt16(bigEndian: actual.sin_port))
    }

    func testFreePortReturnsFalse() throws {
        // Let the kernel allocate an ephemeral port, then close it immediately to get a port that is very likely free
        let (fd, port) = try makeListeningSocket()
        close(fd)
        XCTAssertFalse(PortProbe.isListening(port: port))
    }

    func testListeningPortReturnsTrue() throws {
        let (fd, port) = try makeListeningSocket()
        defer { close(fd) }
        XCTAssertTrue(PortProbe.isListening(port: port))
    }
}
