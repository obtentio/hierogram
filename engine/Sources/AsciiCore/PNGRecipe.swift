import Foundation

/// Lossless recipe metadata in a PNG tEXt chunk, without decoding its pixels.
public enum PNGRecipe {
    private static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
    private static let keyword = Array("HierogramRecipe".utf8) + [0]

    private static let legacyKeyword = Array("GlyphPressRecipe".utf8) + [0]

    private static func crc(_ bytes: [UInt8]) -> UInt32 {
        var value = UInt32.max
        for byte in bytes {
            value ^= UInt32(byte)
            for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xEDB88320 : 0) }
        }
        return value ^ UInt32.max
    }

    private static func word(_ value: UInt32) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    }

    private static func chunks(_ bytes: [UInt8]) -> [Range<Int>]? {
        guard bytes.starts(with: signature) else { return nil }
        var offset = 8, ranges: [Range<Int>] = []
        while bytes.count - offset >= 12 {
            let length = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard length <= bytes.count - offset - 12 else { return nil }
            let end = offset + 12 + length
            ranges.append(offset..<end)
            if Array(bytes[(offset + 4)..<(offset + 8)]) == Array("IEND".utf8) {
                return length == 0 && end == bytes.count ? ranges : nil
            }
            offset = end
        }
        return nil
    }

    private static func isRecipe(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        let start = range.lowerBound
        return Array(bytes[(start + 4)..<(start + 8)]) == Array("tEXt".utf8)
            && [keyword, legacyKeyword].contains { bytes[(start + 8)..<(range.upperBound - 4)].starts(with: $0) }
    }

    public static func embed(json: Data, in png: Data) -> Data? {
        let bytes = Array(png)
        guard let ranges = chunks(bytes), json.count <= Int(UInt32.max) - keyword.count else { return nil }
        let payload = keyword + Array(json)
        let body = Array("tEXt".utf8) + payload
        let chunk = word(UInt32(payload.count)) + body + word(crc(body))
        var result = Data(signature)
        for range in ranges {
            if Array(bytes[(range.lowerBound + 4)..<(range.lowerBound + 8)]) == Array("IEND".utf8) {
                result.append(contentsOf: chunk)
            }
            if !isRecipe(bytes, range) { result.append(contentsOf: bytes[range]) }
        }
        return result
    }

    public static func extract(from png: Data) -> Data? {
        let bytes = Array(png)
        guard let ranges = chunks(bytes) else { return nil }
        for range in ranges where isRecipe(bytes, range) {
            let start = range.lowerBound, end = range.upperBound - 4
            let expected = bytes[end..<range.upperBound].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard crc(Array(bytes[(start + 4)..<end])) == expected else { return nil }
            let key = bytes[(start + 8)..<end].starts(with: keyword) ? keyword : legacyKeyword
            return Data(bytes[(start + 8 + key.count)..<end])
        }
        return nil
    }
}
