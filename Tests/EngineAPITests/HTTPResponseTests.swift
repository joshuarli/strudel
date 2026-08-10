import Darwin
import Foundation
import EngineAPI
import Testing

@testable import EngineAPI

@Test
func chunkedBodyReaderNormalizesAnEmptyInitialSlice() throws {
    var descriptors = [Int32](repeating: 0, count: 2)
    let pipeResult = unsafe descriptors.withUnsafeMutableBufferPointer { buffer in
        pipe(buffer.baseAddress!)
    }
    #expect(pipeResult == 0)
    defer {
        _ = close(descriptors[0])
        _ = close(descriptors[1])
    }

    let nextChunk = Data("0\r\n\r\n".utf8)
    let written = nextChunk.withUnsafeBytes { bytes in
        write(descriptors[1], bytes.baseAddress, bytes.count)
    }
    #expect(written == nextChunk.count)

    let originalBuffer = Data("already-consumed-header".utf8)
    let emptyInitialBuffer = originalBuffer[originalBuffer.endIndex...]
    var reader = HTTPServer.SocketBodyReader(
        descriptor: descriptors[0],
        buffered: emptyInitialBuffer
    )
    #expect(try reader.readLine() == Data("0".utf8))
}

@Test(arguments: [(201, "Created"), (204, "No Content"), (403, "Forbidden"), (409, "Conflict")])
func httpResponseSerializesStandardDockerLifecycleStatusPhrases(status: Int, phrase: String) {
    let response = HTTPResponse(statusCode: status)
    let header = String(decoding: response.serialized(), as: UTF8.self).split(separator: "\r\n", maxSplits: 1).first
    #expect(header == "HTTP/1.1 \(status) \(phrase)")
}
