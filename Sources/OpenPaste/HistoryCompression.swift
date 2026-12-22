import Compression
import Foundation

enum HistoryCompression {
    static let minimumBytes = 256

    // Keep short or incompressible values in their original representation.
    static func pack(_ data: Data) -> Data? {
        guard data.count >= minimumBytes,
            let packed = try? (data as NSData).compressed(using: .lzfse) as Data,
            packed.count + 16 < data.count
        else { return nil }
        return packed
    }

    static func unpack(_ data: Data, limit: Int) throws -> Data {
        var input = data[...]
        let filter = try InputFilter<Data>(.decompress, using: .lzfse) { count in
            guard !input.isEmpty else { return nil }
            let chunk = input.prefix(count)
            input = input.dropFirst(chunk.count)
            return chunk
        }
        var result = Data()
        while let chunk = try filter.readData(ofLength: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= limit - result.count else { throw CocoaError(.fileReadCorruptFile) }
            result.append(chunk)
        }
        return result
    }

    static func unpackPaste(_ raw: Data) throws -> Data {
        // LZFSE blocks can start with bvxn, bvx2, bvx1 or bvx-.
        guard raw.starts(with: "bvx".utf8) else { return raw }
        return try unpack(raw, limit: 256 * 1024 * 1024)
    }

    static func writeText(_ text: String, to directory: URL, id: UUID) throws -> String {
        let data = Data(text.utf8)
        let packed = pack(data)
        let name = id.uuidString + (packed == nil ? ".txt" : ".txt.lzfse")
        try (packed ?? data).write(to: directory.appendingPathComponent(name), options: .atomic)
        return name
    }

    static func readText(_ url: URL) throws -> String {
        guard url.pathExtension == "lzfse" else {
            return try String(contentsOf: url, encoding: .utf8)
        }
        let bytes = try unpack(Data(contentsOf: url), limit: Int.max)
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return text
    }
}
