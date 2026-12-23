import Foundation
import XCTest
@testable import FeedMedia

/// Many sites declare a thumbnail whose full picture is at a neighbouring address.
final class LargerPictureTests: XCTestCase {
    private func larger(_ address: String) -> [String] {
        LargerPicture.addresses(for: URL(string: address)!).map(\.absoluteString)
    }

    func testAVideosThumbnailComesInLargerSizes() {
        let sizes = ["maxresdefault", "hq720", "sddefault"].map { "https://i.ytimg.com/vi/dQw4w9WgXcQ/\($0).jpg" }
        XCTAssertEqual(larger("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"), sizes)
        XCTAssertEqual(larger("https://i2.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"), sizes)
        XCTAssertEqual(larger("https://i.ytimg.com/vi/dQw4w9WgXcQ/maxresdefault.jpg"), [], "already the largest")
    }

    func testAResizedUploadHasItsOriginal() {
        XCTAssertEqual(
            larger("https://a.test/wp-content/uploads/2026/12/Cells-262x187.png"),
            ["https://a.test/wp-content/uploads/2026/12/Cells.png"]
        )
        XCTAssertEqual(
            larger("https://a.test/wp-content/uploads/%E5%BE%AE-768x1024-1.jpg?x=1"),
            ["https://a.test/wp-content/uploads/%E5%BE%AE-1.jpg?x=1"]
        )
    }

    func testABloggerPictureIsAskedForAtCardSize() {
        XCTAssertEqual(
            larger("https://blogger.googleusercontent.com/img/b/R29v/AVv/s320/photo.jpg"),
            ["https://blogger.googleusercontent.com/img/b/R29v/AVv/s1600/photo.jpg"]
        )
        XCTAssertEqual(
            larger("https://1.bp.blogspot.com/-a/b/c/d/w400-h300/photo.jpg"),
            ["https://1.bp.blogspot.com/-a/b/c/d/s1600/photo.jpg"]
        )
    }

    func testASizeInTheQueryIsLeftOut() {
        XCTAssertEqual(
            larger("https://a.test/i/20261222.jpg?altura=100&v=2"), ["https://a.test/i/20261222.jpg?v=2"]
        )
        XCTAssertEqual(larger("https://a.test/i/1.jpg?w=300&h=200"), ["https://a.test/i/1.jpg"])
    }

    /// A signed address answers only as it was written, and an ordinary one has nothing to change.
    func testOtherAddressesAreLeftAlone() {
        XCTAssertEqual(larger("https://a.test/photo.jpg"), [])
        XCTAssertEqual(larger("https://a.test/photo.jpg?w=300&s=0a1b2c3d4e5f"), [])
        XCTAssertEqual(larger("https://a.test/photo.jpg?width=300&Signature=abc"), [])
        XCTAssertEqual(larger("https://a.test/show-2026x01.jpg"), [])
    }
}
