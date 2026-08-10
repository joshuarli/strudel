import EngineAPI
import Testing

@Test(arguments: [(201, "Created"), (204, "No Content"), (403, "Forbidden"), (409, "Conflict")])
func httpResponseSerializesStandardDockerLifecycleStatusPhrases(status: Int, phrase: String) {
    let response = HTTPResponse(statusCode: status)
    let header = String(decoding: response.serialized(), as: UTF8.self).split(separator: "\r\n", maxSplits: 1).first
    #expect(header == "HTTP/1.1 \(status) \(phrase)")
}
