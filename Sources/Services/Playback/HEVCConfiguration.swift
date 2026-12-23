/// The decoder configuration ("hvcC") of an HEVC file.
enum HEVCConfiguration {
    /// The configuration without the parameter sets of the layers above the
    /// picture, such as its alpha. nil if there are none, or on another format.
    static func withoutUpperLayers(_ configuration: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
        let headerSize = 23
        guard configuration.count >= headerSize, configuration[0] == 1 else { return nil }
        /// A big-endian 16-bit number.
        func number(at index: Int) -> Int? {
            index + 1 < configuration.count ? Int(configuration[index]) << 8 | Int(configuration[index + 1]) : nil
        }

        var result = Array(configuration[..<headerSize])
        var position = headerSize
        var arrayCount: UInt8 = 0
        // One array for each type of NAL unit: the type, how many, and then
        // the length and bytes of each.
        for _ in 0..<configuration[headerSize - 1] {
            guard let unitCount = number(at: position + 1) else { return nil }
            var kept: [UInt8] = []
            var keptCount = 0
            let type = configuration[position]
            position += 3
            for _ in 0..<unitCount {
                guard let length = number(at: position), let header = number(at: position + 2),
                      position + 2 + length <= configuration.count else { return nil }
                if header >> 3 & 0x3F == 0 {
                    kept += configuration[position..<position + 2 + length]
                    keptCount += 1
                }
                position += 2 + length
            }
            guard keptCount > 0 else { continue }
            result += [type, UInt8(keptCount >> 8), UInt8(keptCount & 0xFF)] + kept
            arrayCount += 1
        }
        result[headerSize - 1] = arrayCount
        return result.count < position ? result : nil
    }
}
