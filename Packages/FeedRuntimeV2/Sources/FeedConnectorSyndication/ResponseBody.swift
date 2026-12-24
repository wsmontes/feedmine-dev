import Foundation

/// What a request brought back, read up to a ceiling.
public struct ResponseBody: Sendable {
    public let data: Data
    public let response: URLResponse
    /// Whether there was more than the ceiling allowed.
    public let isCut: Bool
}

extension URLSession {
    /// Reads a response in the blocks the network delivers, and ends the transfer at the ceiling.
    ///
    /// `bytes(for:)` can stop there too, but it hands over one byte at a time: a page of pictures kept the
    /// processor busy for seconds with nothing but that.
    ///
    /// - Parameters:
    ///   - wanted: asked once, with the headers: a response that is not wanted comes back without its body.
    ///   - isEnough: asked after each block, for a reader who needs only the start.
    public func body(
        for request: URLRequest,
        upTo ceiling: Int,
        until isEnough: @escaping @Sendable (Data) -> Bool = { _ in false },
        if wanted: @escaping @Sendable (URLResponse) -> Bool = { _ in true }
    ) async throws -> ResponseBody {
        try Task.checkCancellation()
        let task = dataTask(with: request)
        let reader = BodyReader(ceiling: ceiling, isEnough: isEnough, wanted: wanted)
        task.delegate = reader
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.start(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

private final class BodyReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let ceiling: Int
    private let isEnough: @Sendable (Data) -> Bool
    private let wanted: @Sendable (URLResponse) -> Bool
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var continuation: CheckedContinuation<ResponseBody, any Error>?
    /// Guarded by `lock`.
    private var data = Data()

    init(ceiling: Int, isEnough: @escaping @Sendable (Data) -> Bool, wanted: @escaping @Sendable (URLResponse) -> Bool) {
        self.ceiling = ceiling
        self.isEnough = isEnough
        self.wanted = wanted
    }

    func start(_ continuation: CheckedContinuation<ResponseBody, any Error>) {
        lock.withLock { self.continuation = continuation }
    }

    /// Answers once: what a transfer already answered for still delivers is nobody's.
    private func finish(_ result: Result<ResponseBody, any Error>) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard wanted(response) else {
            finish(.success(ResponseBody(data: Data(), response: response, isCut: false)))
            return completionHandler(.cancel)
        }
        let expected = response.expectedContentLength
        if expected > 0 { lock.withLock { data.reserveCapacity(Int(min(expected, Int64(ceiling)))) } }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive block: Data) {
        let (read, isCut) = lock.withLock {
            let room = ceiling - data.count
            data.append(block.prefix(room))
            return (data, block.count > room)
        }
        guard isCut || isEnough(read), let response = dataTask.response else { return }
        finish(.success(ResponseBody(data: read, response: response, isCut: isCut)))
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { return finish(.failure(error)) }
        guard let response = task.response else { return finish(.failure(URLError(.badServerResponse))) }
        finish(.success(ResponseBody(data: lock.withLock { data }, response: response, isCut: false)))
    }
}
