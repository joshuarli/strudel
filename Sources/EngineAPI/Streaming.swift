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
        precondition(payload.count <= Int(UInt32.max), "Docker stream frames are limited to UInt32 payload lengths")
        var result = Data([stream.rawValue, 0, 0, 0])
        let length = UInt32(payload.count)
        result.append(UInt8((length >> 24) & 0xff))
        result.append(UInt8((length >> 16) & 0xff))
        result.append(UInt8((length >> 8) & 0xff))
        result.append(UInt8(length & 0xff))
        result.append(payload)
        return result
    }
}
