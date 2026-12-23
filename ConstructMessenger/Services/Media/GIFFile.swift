//
//  GIFFile.swift
//  Construct Messenger
//
//  A GIF read block by block. Two things need more than ImageIO gives: sending one with its
//  frames and without its metadata — re-encoding keeps one frame, and copying keeps the comments
//  and XMP — and knowing how long each frame stays.
//
//  Format: https://www.w3.org/Graphics/GIF/spec-gif89a.txt
//

import Foundation

struct GIFFile: Sendable {
    /// The picture and nothing else: every block that draws or times a frame, byte for byte, and
    /// the loop count. Comments, plain-text blocks, other applications' data (XMP among them) and
    /// anything after the end of the file are left out.
    let bytes: Data
    let width: Int
    let height: Int
    /// Seconds each frame stays, in order. One entry for a still GIF.
    let delays: [TimeInterval]

    var isAnimated: Bool { delays.count > 1 }

    /// Browsers show a delay of 0 or 1 hundredths as a tenth of a second; files are made for that.
    static let shortestDelay = 2
    static let delayForShorter: TimeInterval = 0.1

    static func hasSignature(_ data: Data) -> Bool {
        data.starts(with: Array("GIF89a".utf8)) || data.starts(with: Array("GIF87a".utf8))
    }

    /// Nil when it is not a GIF, or one that ends inside a block. A file whose end marker is
    /// missing is common and is completed.
    init?(_ data: Data) {
        guard Self.hasSignature(data) else { return nil }
        var reader = Reader(data: data)
        var out = Data(capacity: data.count)
        var delays: [TimeInterval] = []
        /// The control block belongs to the next picture only.
        var pendingDelay = 0

        guard let head = reader.take(13) else { return nil }
        out.append(head)
        let header = [UInt8](head)
        width = Int(header[6]) | Int(header[7]) << 8
        height = Int(header[8]) | Int(header[9]) << 8
        if let size = Self.colorTableSize(header[10]) {
            guard let table = reader.take(size) else { return nil }
            out.append(table)
        }

        blocks: while let marker = reader.byte() {
            switch marker {
            case 0x3B:
                break blocks
            case 0x2C:
                guard let descriptor = reader.take(9) else { return nil }
                out.append(0x2C)
                out.append(descriptor)
                if let size = Self.colorTableSize([UInt8](descriptor)[8]) {
                    guard let table = reader.take(size) else { return nil }
                    out.append(table)
                }
                guard let codeSize = reader.take(1), let pixels = reader.subBlocks() else { return nil }
                out.append(codeSize)
                out.append(pixels)
                delays.append(pendingDelay < Self.shortestDelay ? Self.delayForShorter : Double(pendingDelay) / 100)
                pendingDelay = 0
            case 0x21:
                guard let label = reader.byte(), let body = reader.subBlocks() else { return nil }
                let content = [UInt8](body)
                if label == 0xF9, content.count == 6, content[0] == 4 {
                    pendingDelay = Int(content[2]) | Int(content[3]) << 8
                    out.append(contentsOf: [0x21, 0xF9])
                    out.append(body)
                } else if label == 0xFF, let loop = Self.loopCount(content) {
                    out.append(contentsOf: [0x21, 0xFF, 11])
                    out.append(contentsOf: Array("NETSCAPE2.0".utf8))
                    out.append(contentsOf: [3, 1, loop.0, loop.1, 0])
                }
            default:
                return nil
            }
        }
        guard !delays.isEmpty else { return nil }
        out.append(0x3B)
        bytes = out
        self.delays = delays
    }

    private static func colorTableSize(_ packed: UInt8) -> Int? {
        packed & 0x80 == 0 ? nil : 3 << (Int(packed & 0x07) + 1)
    }

    /// The two loop bytes of the application block that carries them, whichever name it goes by.
    private static func loopCount(_ content: [UInt8]) -> (UInt8, UInt8)? {
        guard content.count >= 16, content[0] == 11, content[12] == 3, content[13] == 1 else { return nil }
        let name = Array(content[1...11])
        guard name == Array("NETSCAPE2.0".utf8) || name == Array("ANIMEXTS1.0".utf8) else { return nil }
        return (content[14], content[15])
    }

    private struct Reader {
        let data: Data
        private var offset: Int

        init(data: Data) {
            self.data = data
            offset = data.startIndex
        }

        mutating func byte() -> UInt8? {
            guard offset < data.endIndex else { return nil }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func take(_ count: Int) -> Data? {
            guard data.endIndex - offset >= count else { return nil }
            defer { offset += count }
            return data[offset..<offset + count]
        }

        /// A run of length-prefixed blocks with its closing zero, as it stands in the file.
        mutating func subBlocks() -> Data? {
            let start = offset
            while let length = byte() {
                if length == 0 { return data[start..<offset] }
                guard take(Int(length)) != nil else { return nil }
            }
            return nil
        }
    }
}
