import Foundation
import Testing

@testable import Kura

struct EditingTests {
    private let client = KuraClient(baseURL: URL(string: "http://127.0.0.1:7878")!)
    private let hash = String(repeating: "ab", count: 32)

    @Test func aSlashInATagStaysInOneSegment() {
        #expect(KuraClient.encode("a/b") == "a%2Fb")
        #expect(client.editURL(["images", hash, "tags", "a/b"]).absoluteString
            == "http://127.0.0.1:7878/images/\(hash)/tags/a%2Fb")
    }

    @Test func aSegmentIsEncodedExactlyOnce() {
        let url = client.editURL(["images", hash, "tags", "100%"])
        #expect(url.absoluteString.hasSuffix("/tags/100%25"))
        #expect(url.path(percentEncoded: false).hasSuffix("/tags/100%"))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: Data(json.utf8))
    }

    private func imageJSON(caption: String) -> String {
        """
        {"hash":"\(hash)","name":"cat","mime_type":"image/gif","created_at":"2026-01-01T00:00:00Z",
         "tags":["a"],"file_url":"/images/\(hash)/file","thumbnail_url":"/images/\(hash)/thumbnail",
         "caption":\(caption)}
        """
    }

    @Test func captionsDecodeWithTheirSource() throws {
        let ocr = try decode(
            KuraImage.self, imageJSON(caption: #"{"text":"when the moon","source":"ocr","engine":"vision:1"}"#))
        #expect(ocr.caption == KuraCaption(text: "when the moon", source: "ocr", engine: "vision:1"))
        let manual = try decode(KuraImage.self, imageJSON(caption: #"{"text":"","source":"manual","engine":null}"#))
        #expect(manual.caption?.isManual == true)
        #expect(manual.caption?.text == "")
        let noEngine = try decode(KuraImage.self, imageJSON(caption: #"{"text":"x","source":"manual"}"#))
        #expect(noEngine.caption?.engine == nil)
    }

    @Test func searchResponsesDecode() throws {
        let json = """
            {"seq":42,"images":3,"unread":1,"hits":[
              {"hash":"a"},
              {"hash":"b","snippet":{"leading_cut":true,"trailing_cut":false,"segments":[
                {"text":"when the ","matched":false},{"text":"moon","matched":true}]}}]}
            """
        let response = try decode(SearchResponse.self, json)
        #expect(response.seq == 42)
        #expect(response.images == 3)
        #expect(response.unread == 1)
        #expect(response.hits.map(\.hash) == ["a", "b"])
        #expect(response.hits[0].snippet == nil)
        let snippet = try #require(response.hits[1].snippet)
        #expect(snippet.leadingCut && !snippet.trailingCut)
        #expect(snippet.segments.last == Snippet.Segment(text: "moon", matched: true))
    }
}
