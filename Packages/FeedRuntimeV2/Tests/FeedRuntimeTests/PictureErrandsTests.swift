import FeedDomain
import FeedRuntime
import XCTest

final class PictureErrandsTests: XCTestCase {
    /// Pictures that arrive when they are let through.
    private actor Pictures {
        private(set) var started: [Int64] = []
        private(set) var most = 0
        private var running = 0
        private var held: [Int64: CheckedContinuation<Void, Never>] = [:]
        private let quick: Set<Int64>

        init(quick: Set<Int64> = []) { self.quick = quick }

        func read(_ id: OriginRevisionID) async -> PictureFacts? {
            started.append(id.rawValue)
            running += 1
            most = max(most, running)
            if !quick.contains(id.rawValue) { await withCheckedContinuation { held[id.rawValue] = $0 } }
            running -= 1
            return PictureFacts(width: Int(id.rawValue), height: 10)
        }

        func release(_ ids: ClosedRange<Int64>) {
            for id in ids { held.removeValue(forKey: id)?.resume() }
        }
    }

    private func ids(_ range: ClosedRange<Int64>) throws -> [OriginRevisionID] { try range.map { try OriginRevisionID($0) } }

    func testWhatIsReadyComesInTimeAndTheRestGoesOn() async throws {
        let pictures = Pictures(quick: [1, 3]), errands = PictureErrands(together: 3)
        let started = ContinuousClock.now
        let found = await errands.read(try ids(1...8), until: started + .milliseconds(150)) { await pictures.read($0) }
        let waited = ContinuousClock.now - started
        XCTAssertGreaterThan(waited, .milliseconds(140))
        XCTAssertLessThan(waited, .milliseconds(600))
        XCTAssertEqual(Set(found.keys.map(\.rawValue)), [1, 3])
        var asked = await pictures.started
        XCTAssertEqual(asked, [1, 2, 3, 4, 5], "the nearest first, three at a time")

        // The next page asks for some that are on their way, and no longer for the last ones.
        let next = Task { [ids = try ids(4...6)] in
            await errands.read(ids, until: .now + .seconds(20)) { await pictures.read($0) }
        }
        try await Task.sleep(for: .milliseconds(50))
        for _ in 0..<5 {
            await pictures.release(1...8)
            try await Task.sleep(for: .milliseconds(20))
        }
        let rest = await next.value
        XCTAssertEqual(Set(rest.keys.map(\.rawValue)), [4, 5, 6])
        asked = await pictures.started
        XCTAssertEqual(asked, [1, 2, 3, 4, 5, 6], "none twice")
        let most = await pictures.most
        XCTAssertEqual(most, 3)
    }

    func testItEndsAsSoonAsAllAreHereOrNobodyWaits() async throws {
        let errands = PictureErrands(together: 2)
        let quick = Pictures(quick: Set(1...5))
        let started = ContinuousClock.now
        let found = await errands.read(try ids(1...5), until: started + .seconds(20)) { await quick.read($0) }
        XCTAssertEqual(found.count, 5)
        let slow = Pictures()
        let work = Task { [ids = try ids(6...7)] in
            await errands.read(ids, until: .now + .seconds(20)) { await slow.read($0) }
        }
        try await Task.sleep(for: .milliseconds(30))
        work.cancel()
        let none = await work.value
        XCTAssertTrue(none.isEmpty)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        await slow.release(6...7)
    }

    /// The cards of a page get their own pictures, and an opening wants no others before it.
    func testWhatSomebodyElseGetsIsNotAskedFor() async throws {
        let pictures = Pictures(), errands = PictureErrands(together: 2)
        await errands.start(try ids(1...8)) { await pictures.read($0) }
        try await Task.sleep(for: .milliseconds(50))
        await errands.leave(try ids(1...4))
        await pictures.release(1...8)
        try await Task.sleep(for: .milliseconds(50))
        var started = await pictures.started
        XCTAssertEqual(started, [1, 2, 5, 6])
        await errands.leaveAll()
        await pictures.release(1...8)
        try await Task.sleep(for: .milliseconds(50))
        started = await pictures.started
        XCTAssertEqual(started, [1, 2, 5, 6])
    }
}
