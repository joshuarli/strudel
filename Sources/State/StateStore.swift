import EngineModel
import Foundation

public actor StateStore {
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func save<Value: Encodable & Sendable>(_ value: Value, named name: String) throws {
        let directory = rootURL.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(name).appendingPathExtension("json")
        let temporary = destination.appendingPathExtension("tmp")
        let data = try JSONEncoder().encode(value)
        try data.write(to: temporary, options: .atomic)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: destination)
        }
    }

    public func load<Value: Decodable & Sendable>(_ type: Value.Type, named name: String) throws -> Value {
        let destination = rootURL
            .appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent(name)
            .appendingPathExtension("json")
        return try JSONDecoder().decode(Value.self, from: Data(contentsOf: destination))
    }
}
