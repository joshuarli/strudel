import Foundation

public struct DockerLogFrame: Sendable, Equatable {
    public enum Stream: UInt8, Sendable {
        case stdin = 0
        case stdout = 1
        case stderr = 2
    }

    public let stream: Stream
    public let payload: Data

    public init(stream: Stream, payload: Data) {
        self.stream = stream
        self.payload = payload
    }

    public func encoded() -> Data {
        var result = Data([stream.rawValue, 0, 0, 0])
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
        result.append(payload)
        return result
    }
}
