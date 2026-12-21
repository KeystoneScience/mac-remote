import Foundation

/// Reads the agent's `--frame` / Content-Length JPEG streams (webcam, and live view from older agents).
struct AsyncByteReader<Iterator: AsyncIteratorProtocol> where Iterator.Element == UInt8 {
    private var iterator: Iterator

    init(_ iterator: Iterator) {
        self.iterator = iterator
    }

    mutating private func nextByte() async throws -> UInt8? {
        try await iterator.next()
    }

    mutating private func readLine() async throws -> String? {
        var bytes = Data()
        while let byte = try await nextByte() {
            if byte == 10 {
                if bytes.last == 13 { bytes.removeLast() }
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(byte)
            if bytes.count > 4096 { return nil }
        }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    mutating private func readData(count: Int) async throws -> Data? {
        guard count > 0, count < 8_000_000 else { return nil }
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let byte = try await nextByte() else { return nil }
            data.append(byte)
        }
        return data
    }

    mutating func nextFrame() async throws -> Data? {
        while let line = try await readLine() {
            guard line == "--frame" else { continue }
            var length: Int?
            while let header = try await readLine(), !header.isEmpty {
                let parts = header.split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count == 2, parts[0].lowercased() == "content-length" {
                    length = Int(parts[1].trimmingCharacters(in: .whitespaces))
                }
            }
            guard let length, let frame = try await readData(count: length) else { return nil }
            _ = try await readLine()
            return frame
        }
        return nil
    }
}
