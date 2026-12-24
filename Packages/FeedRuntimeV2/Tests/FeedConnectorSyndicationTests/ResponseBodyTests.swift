import FeedConnectorSyndication
import Foundation
import XCTest

final class ResponseBodyTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BlockURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    private func request(_ path: String) throws -> URLRequest {
        URLRequest(url: try XCTUnwrap(URL(string: "https://blocks.test/\(path)")))
    }

    func testABodyThatFitsIsReturnedWholeAndInOrder() async throws {
        let body = try await session.body(for: request("whole"), upTo: 1_000_000)
        XCTAssertEqual(body.data, BlockURLProtocol.blocks.reduce(Data(), +))
        XCTAssertEqual((body.response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(body.isCut)
    }

    func testABodyIsCutAtTheCeiling() async throws {
        let body = try await session.body(for: request("whole"), upTo: 2_500)
        XCTAssertEqual(body.data, BlockURLProtocol.blocks.reduce(Data(), +).prefix(2_500))
        XCTAssertTrue(body.isCut)
    }

    /// One that never ends is only stopped by the ceiling.
    func testTheCeilingEndsABodyThatNeverDoes() async throws {
        let body = try await session.body(for: request("endless"), upTo: 2_500)
        XCTAssertEqual(body.data.count, 2_500)
        XCTAssertTrue(body.isCut)
    }

    func testAnUnwantedResponseIsReturnedWithoutItsBody() async throws {
        let body = try await session.body(for: request("endless"), upTo: 1_000_000, if: { _ in false })
        XCTAssertTrue(body.data.isEmpty)
        XCTAssertEqual((body.response as? HTTPURLResponse)?.statusCode, 200)
    }

    func testReadingStopsAsSoonAsEnoughArrived() async throws {
        let body = try await session.body(for: request("endless"), upTo: 1_000_000, until: { $0.count >= 1_000 })
        XCTAssertGreaterThanOrEqual(body.data.count, 1_000)
        XCTAssertLessThan(body.data.count, 1_000_000)
        XCTAssertFalse(body.isCut)
    }

    func testAFailedTransferThrows() async throws {
        do {
            _ = try await session.body(for: request("broken"), upTo: 1_000_000)
            XCTFail("a transfer that broke is not a body")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
    }

    func testCancellingTheReaderEndsTheTransfer() async throws {
        let (session, request) = (session!, try request("endless"))
        let reading = Task { try await session.body(for: request, upTo: .max) }
        try await Task.sleep(for: .milliseconds(50))
        reading.cancel()
        do {
            _ = try await reading.value
            XCTFail("a cancelled transfer is not a body")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
    }

    /// The session's own delegate still decides what the reading does not: here, that no redirect is followed.
    func testTheSessionsDelegateStillRefusesRedirects() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BlockURLProtocol.self]
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        let body = try await session.body(for: request("moved"), upTo: 1_000)
        XCTAssertEqual((body.response as? HTTPURLResponse)?.statusCode, 302)
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

private final class BlockURLProtocol: URLProtocol, @unchecked Sendable {
    static let blocks = (0..<4).map { Data(repeating: UInt8($0), count: 1_000) }
    private let lock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status = url.path == "/moved" ? 302 : 200
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://blocks.test/whole"]
        )!
        if status == 302 {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "https://blocks.test/whole")!),
                                redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        switch url.path {
        case "/endless": sendForever()
        case "/broken":
            client?.urlProtocol(self, didLoad: Self.blocks[0])
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        default:
            Self.blocks.forEach { client?.urlProtocol(self, didLoad: $0) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func sendForever() {
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1)) { [self] in
            lock.lock()
            let isStopped = isStopped
            lock.unlock()
            guard !isStopped else { return }
            client?.urlProtocol(self, didLoad: Self.blocks[0])
            sendForever()
        }
    }

    override func stopLoading() {
        lock.lock()
        isStopped = true
        lock.unlock()
    }
}
