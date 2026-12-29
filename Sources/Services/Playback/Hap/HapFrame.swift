import Foundation

/// What a packet of HAP video holds: one or two compressed textures, each in chunks that can be
/// decompressed at once. https://github.com/Vidvox/hap/blob/master/documentation/HapVideoDRAFT.md
struct HapFrame {
    /// The low half of a section's type.
    enum TextureFormat: UInt8 {
        case alphaBC4 = 0x1
        case rgbBC1 = 0xB
        case rgbaBC7 = 0xC
        case rgbaBC3 = 0xE
        /// Hap Q: scaled YCoCg.
        case ycocgBC3 = 0xF

        /// Of a block of 4 x 4 pixels.
        var bytesPerBlock: Int { self == .rgbBC1 || self == .alphaBC4 ? 8 : 16 }
    }

    struct Chunk: Equatable {
        /// Where it is in the packet.
        let source: Range<Int>
        let isSnappy: Bool
    }

    struct Texture {
        let format: TextureFormat
        let chunks: [Chunk]
    }

    let textures: [Texture]

    /// Nil when it is damaged, or of a kind that is not known here (Hap HDR).
    init?(_ packet: UnsafeRawBufferPointer) {
        guard let frame = Section(in: packet, at: 0, end: packet.count) else { return nil }
        guard frame.type == 0x0D else {
            guard let texture = Self.texture(frame, in: packet) else { return nil }
            textures = [texture]
            return
        }
        // Several textures of one picture: Hap Q Alpha.
        var textures: [Texture] = []
        for section in Section.all(in: packet, range: frame.content) ?? [] {
            guard let texture = Self.texture(section, in: packet) else { return nil }
            textures.append(texture)
        }
        guard (1...2).contains(textures.count) else { return nil }
        self.textures = textures
    }

    private struct Section {
        let type: UInt8
        let content: Range<Int>

        init?(in packet: UnsafeRawBufferPointer, at start: Int, end: Int) {
            guard end - start >= 4 else { return nil }
            type = packet[start + 3]
            var size = Int(packet[start]) | Int(packet[start + 1]) << 8 | Int(packet[start + 2]) << 16
            var header = 4
            if size == 0 {
                guard end - start >= 8 else { return nil }
                size = HapFrame.uint32(in: packet, at: start + 4)
                header = 8
            }
            guard size <= end - start - header else { return nil }
            content = start + header..<start + header + size
        }

        static func all(in packet: UnsafeRawBufferPointer, range: Range<Int>) -> [Section]? {
            var sections: [Section] = []
            var start = range.lowerBound
            while start < range.upperBound {
                guard let section = Section(in: packet, at: start, end: range.upperBound) else { return nil }
                sections.append(section)
                start = section.content.upperBound
            }
            return sections
        }
    }

    private static func uint32(in packet: UnsafeRawBufferPointer, at offset: Int) -> Int {
        Int(UInt32(littleEndian: packet.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }

    private static func texture(_ section: Section, in packet: UnsafeRawBufferPointer) -> Texture? {
        guard let format = TextureFormat(rawValue: section.type & 0x0F) else { return nil }
        switch section.type >> 4 {
        case 0xA: return Texture(format: format, chunks: [Chunk(source: section.content, isSnappy: false)])
        case 0xB: return Texture(format: format, chunks: [Chunk(source: section.content, isSnappy: true)])
        case 0xC: return chunks(section, in: packet).map { Texture(format: format, chunks: $0) }
        default: return nil
        }
    }

    /// Tables of how each chunk is compressed, how long it is and, if they are not in a row, where it
    /// is come first, then the chunks.
    private static func chunks(_ section: Section, in packet: UnsafeRawBufferPointer) -> [Chunk]? {
        guard let instructions = Section(in: packet, at: section.content.lowerBound, end: section.content.upperBound),
              instructions.type == 0x01,
              let tables = Section.all(in: packet, range: instructions.content),
              let compressors = tables.first(where: { $0.type == 0x02 })?.content,
              let sizes = tables.first(where: { $0.type == 0x03 })?.content,
              !compressors.isEmpty, sizes.count == compressors.count * 4 else { return nil }
        let offsets = tables.first { $0.type == 0x04 }?.content
        if let offsets, offsets.count != sizes.count { return nil }

        let data = instructions.content.upperBound..<section.content.upperBound
        var chunks: [Chunk] = []
        var next = 0
        for index in 0..<compressors.count {
            let size = uint32(in: packet, at: sizes.lowerBound + index * 4)
            let offset = offsets.map { uint32(in: packet, at: $0.lowerBound + index * 4) } ?? next
            let compressor = packet[compressors.lowerBound + index]
            guard offset + size <= data.count, compressor == 0x0A || compressor == 0x0B else { return nil }
            let start = data.lowerBound + offset
            chunks.append(Chunk(source: start..<start + size, isSnappy: compressor == 0x0B))
            next = offset + size
        }
        return chunks
    }
}
