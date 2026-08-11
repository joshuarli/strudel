import Compression
import Foundation

/// Minimal, traversal-safe tar extraction for Docker build contexts.
///
/// This replaces the former Apple archive-framework call at the Engine
/// boundary. Build contexts accept only regular files and directories: links,
/// absolute paths, empty path components, and `.`/`..` components are rejected
/// before any output path is formed. The context directory is freshly created
/// by `DockerEngine`, so no attacker-controlled symlink can already exist
/// below the extraction root.
enum BuildContextArchive {
    static func extract(_ archive: URL, to root: URL) throws -> [String] {
        let data = try decompressedArchiveData(
            Data(contentsOf: archive, options: [.mappedIfSafe])
        )
        var offset = 0
        var rejected: [String] = []
        var paxPath: String?
        let fileManager = FileManager.default

        while offset < data.count {
            guard data.count - offset >= 512 else {
                throw DockerEngineError.invalidBuildContext(["truncated tar header"])
            }
            // `Data.SubSequence` retains source indices. Use a fresh header so
            // the fixed tar-field offsets remain zero-based after member one.
            let header = Data(data[offset..<(offset + 512)])
            offset += 512
            if header.allSatisfy({ $0 == 0 }) {
                break
            }

            let size = try octal(header[124..<136], field: "size")
            guard size >= 0, size <= data.count - offset else {
                throw DockerEngineError.invalidBuildContext(["invalid tar member size"])
            }
            let bodyEnd = offset + size
            let body = Data(data[offset..<bodyEnd])
            let blockSize = ((size + 511) / 512) * 512
            guard blockSize <= data.count - offset else {
                throw DockerEngineError.invalidBuildContext(["truncated tar member"])
            }
            offset += blockSize

            let type = header[156]
            let name = string(header[0..<100])
            let prefix = string(header[345..<500])
            let headerPath = prefix.isEmpty ? name : prefix + "/" + name
            switch type {
            case 120: // POSIX extended header
                paxPath = try parsePAXPath(body)
            case 0, 48: // regular file / GNU regular file
                let path = paxPath ?? headerPath
                paxPath = nil
                guard isSafeRelativePath(path) else {
                    rejected.append(path)
                    continue
                }
                let destination = root.appendingPathComponent(path, isDirectory: false)
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try body.write(to: destination, options: .atomic)
                let mode = try octal(header[100..<108], field: "mode") & 0o777
                try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: destination.path)
            case 5: // directory
                let path = paxPath ?? headerPath
                paxPath = nil
                guard isSafeRelativePath(path) else {
                    rejected.append(path)
                    continue
                }
                try fileManager.createDirectory(
                    at: root.appendingPathComponent(path, isDirectory: true),
                    withIntermediateDirectories: true
                )
            case 103, 76, 49, 50, 51, 52, 53, 55: // links and global metadata
                paxPath = nil
                rejected.append(headerPath)
            default:
                paxPath = nil
                rejected.append(headerPath.isEmpty ? "unsupported tar member" : headerPath)
            }
        }
        return rejected
    }

    /// Docker Compose sends a gzip-wrapped build context. The low-level
    /// Compression decoder intentionally consumes raw DEFLATE, so this parser
    /// validates and removes only the RFC 1952 wrapper before decoding. It is
    /// not an archive framework and it does not form any filesystem paths.
    static func decompressedArchiveData(_ data: Data) throws -> Data {
        guard data.starts(with: [0x1f, 0x8b]) else { return data }
        let gzip = try gzipPayload(in: data)
        let expectedSize = gzip.uncompressedSize
        let maximumArchiveSize = 1_073_741_824 // 1 GiB
        guard expectedSize <= UInt32(maximumArchiveSize) else {
            throw DockerEngineError.invalidBuildContext(["gzip context exceeds 1 GiB"])
        }
        let capacity = max(1_024, Int(expectedSize))
        var output = [UInt8](repeating: 0, count: capacity)
        let decodedCount = unsafe gzip.deflate.withUnsafeBytes { source in
            unsafe output.withUnsafeMutableBytes { destination in
                unsafe compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!,
                    destination.count,
                    source.bindMemory(to: UInt8.self).baseAddress!,
                    source.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard UInt32(truncatingIfNeeded: decodedCount) == expectedSize else {
            throw DockerEngineError.invalidBuildContext(["invalid gzip context"])
        }
        return Data(output.prefix(decodedCount))
    }

    private static func octal(_ bytes: Data.SubSequence, field: String) throws -> Int {
        let raw = string(bytes).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let value = Int(raw, radix: 8) else {
            throw DockerEngineError.invalidBuildContext(["invalid tar \(field)"])
        }
        return value
    }

    private static func string(_ bytes: Data.SubSequence) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && !path.hasPrefix("/") &&
            path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { $0 != "." && $0 != ".." && !$0.isEmpty }
    }

    private static func parsePAXPath(_ data: Data) throws -> String? {
        var cursor = data.startIndex
        while cursor < data.endIndex {
            guard let newline = data[cursor...].firstIndex(of: 0x0A) else {
                throw DockerEngineError.invalidBuildContext(["malformed PAX header"])
            }
            let record = String(decoding: data[cursor..<newline], as: UTF8.self)
            cursor = data.index(after: newline)
            guard let separator = record.firstIndex(of: " "),
                  let equals = record.firstIndex(of: "=") else {
                continue
            }
            let declaredLength = record[..<separator]
            guard Int(declaredLength) != nil else {
                throw DockerEngineError.invalidBuildContext(["malformed PAX record length"])
            }
            if record[record.index(after: separator)..<equals] == "path" {
                return String(record[record.index(after: equals)...])
            }
        }
        return nil
    }

    private static func gzipPayload(in data: Data) throws -> (deflate: Data, uncompressedSize: UInt32) {
        guard data.count >= 18, data[2] == 8, data[3] & 0b1110_0000 == 0 else {
            throw DockerEngineError.invalidBuildContext(["invalid gzip context"])
        }
        var offset = 10
        let flags = data[3]
        if flags & 0b0000_0100 != 0 {
            guard offset + 2 <= data.count else {
                throw DockerEngineError.invalidBuildContext(["invalid gzip context"])
            }
            let length = Int(data[offset]) | Int(data[offset + 1]) << 8
            offset += 2 + length
        }
        for flag: UInt8 in [0b0000_1000, 0b0001_0000] {
            if flags & flag != 0 {
                while offset < data.count, data[offset] != 0 { offset += 1 }
                offset += 1
            }
        }
        if flags & 0b0000_0010 != 0 { offset += 2 }
        guard offset <= data.count - 8 else {
            throw DockerEngineError.invalidBuildContext(["invalid gzip context"])
        }
        let trailerOffset = data.count - 4
        let uncompressedSize = UInt32(data[trailerOffset])
            | UInt32(data[trailerOffset + 1]) << 8
            | UInt32(data[trailerOffset + 2]) << 16
            | UInt32(data[trailerOffset + 3]) << 24
        return (Data(data[offset..<(data.count - 8)]), uncompressedSize)
    }
}
