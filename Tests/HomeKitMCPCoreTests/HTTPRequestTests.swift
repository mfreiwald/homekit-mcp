@testable import HomeKitMCPCore
import XCTest

final class HTTPRequestTests: XCTestCase {
    private func parsed(_ raw: String) throws -> HTTPRequest {
        guard case .complete(let request) = HTTPRequest.parse(Data(raw.utf8)) else {
            throw ToolError("not complete")
        }
        return request
    }

    func testWaitsForTheWholeBody() throws {
        let head = "POST /mcp?x=1 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\n"
        guard case .incomplete = HTTPRequest.parse(Data((head + "ab").utf8)) else { return XCTFail("expected incomplete") }
        let request = try parsed(head + "abcd")
        XCTAssertEqual(request.path, "/mcp")
        XCTAssertEqual(request.body, Data("abcd".utf8))
    }

    func testChunkedEncodingIsInvalid() {
        let raw = "POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
        guard case .invalid = HTTPRequest.parse(Data(raw.utf8)) else { return XCTFail("expected invalid") }
    }

    func testLoopbackHostsAreAccepted() throws {
        for host in ["127.0.0.1:3040", "localhost", "[::1]:3040"] {
            XCTAssertNil(try parsed("GET /mcp HTTP/1.1\r\nHost: \(host)\r\n\r\n").rejectionReason, host)
        }
    }

    func testForeignHostAndAnyOriginAreRejected() throws {
        for host in ["homekit.example.com", "127.0.0.1.example.com", "192.0.2.1:3040"] {
            XCTAssertNotNil(try parsed("GET /mcp HTTP/1.1\r\nHost: \(host)\r\n\r\n").rejectionReason, host)
        }
        let withOrigin = "POST /mcp HTTP/1.1\r\nHost: localhost\r\nOrigin: http://localhost\r\n\r\n"
        XCTAssertNotNil(try parsed(withOrigin).rejectionReason)
    }
}
