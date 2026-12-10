import Foundation
import Testing

@testable import Kura

struct EditingTests {
    private let client = KuraClient(baseURL: URL(string: "http://127.0.0.1:7878")!)
    private let hash = String(repeating: "ab", count: 32)

    @Test func aSlashInATagStaysInOneSegment() {
        #expect(client.editURL(["images", hash, "tags", "a/b"]).absoluteString
            == "http://127.0.0.1:7878/images/\(hash)/tags/a%2Fb")
    }

    @Test func aSegmentIsEncodedExactlyOnce() {
        let url = client.editURL(["images", hash, "tags", "100%"])
        #expect(url.absoluteString.hasSuffix("/tags/100%25"))
        #expect(url.path(percentEncoded: false).hasSuffix("/tags/100%"))
    }
}
