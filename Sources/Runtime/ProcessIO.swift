import Foundation

public enum ProcessOutputStream: Sendable, Equatable {
    case stdout
    case stderr
}

public struct ProcessOutputChunk: Sendable, Equatable {
    public let stream: ProcessOutputStream
    public let data: Data
    public let timestamp: Date

    public init(stream: ProcessOutputStream, data: Data, timestamp: Date = Date()) {
        self.stream = stream
        self.data = data
        self.timestamp = timestamp
    }
}

public struct ProcessOutput: Sendable, Equatable {
    public let stdout: Data
    public let stderr: Data
    public let exitCode: Int32

    public init(stdout: Data = Data(), stderr: Data = Data(), exitCode: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
    }
}
