import Foundation

/// Streaming baseline JPEG encoder for 8-bit gray. The scanner only sends gray as
/// raw lines; encoding on the fly lets the page reach macOS while it is scanned.
final class GrayJPEGEncoder {
    private(set) var output = [UInt8]()
    private let width: Int, height: Int
    private var rows = 0                 // rows accepted, including padding
    private var strip: [UInt8]           // 8 rows
    private var previousDC = 0
    private var bits: UInt64 = 0, bitCount = 0
    private let divisors: [Float]        // natural order

    private static let zigzag = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63]
    private static let luminance = [
        16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, 14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99]
    private static let dcCounts: [UInt8] = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0]
    private static let dcValues: [UInt8] = Array(0...11)
    private static let acCounts: [UInt8] = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D]
    private static let acValues: [UInt8] = [
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08,
        0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0, 0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
        0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6,
        0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
        0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8, 0xF9, 0xFA]
    private static let dcCodes = codes(dcCounts, dcValues), acCodes = codes(acCounts, acValues)

    /// dct[u * 8 + x]
    private static let dct: [Float] = (0..<64).map { i in
        let u = Double(i / 8), x = Double(i % 8)
        return Float((u == 0 ? sqrt(0.125) : 0.5) * cos((2 * x + 1) * u * .pi / 16))
    }

    private static func codes(_ counts: [UInt8], _ values: [UInt8]) -> [(code: UInt64, length: Int)] {
        var table = [(code: UInt64, length: Int)](repeating: (0, 0), count: 256)
        var code: UInt64 = 0, k = 0
        for (i, n) in counts.enumerated() {
            for _ in 0..<n { table[Int(values[k])] = (code, i + 1); code += 1; k += 1 }
            code <<= 1
        }
        return table
    }

    init(width: Int, height: Int, dpi: Int, quality: Int = 92) {
        self.width = width
        self.height = height
        strip = [UInt8](repeating: 255, count: width * 8)
        let scale = quality < 50 ? 5000 / quality : 200 - quality * 2
        let table = Self.luminance.map { min(255, max(1, ($0 * scale + 50) / 100)) }
        divisors = table.map { 1 / Float($0) }

        func be(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
        output += [0xFF, 0xD8, 0xFF, 0xE0, 0, 16] + Array("JFIF\0".utf8) + [1, 2, 1] + be(dpi) + be(dpi) + [0, 0]
        output += [0xFF, 0xDB, 0, 67, 0] + Self.zigzag.map { UInt8(table[$0]) }
        output += [0xFF, 0xC0, 0, 11, 8] + be(height) + be(width) + [1, 1, 0x11, 0]
        output += [0xFF, 0xC4] + be(19 + Self.dcValues.count) + [0x00] + Self.dcCounts + Self.dcValues
        output += [0xFF, 0xC4] + be(19 + Self.acValues.count) + [0x10] + Self.acCounts + Self.acValues
        output += [0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0]
    }

    func drain() -> ArraySlice<UInt8> {
        defer { output.removeAll(keepingCapacity: true) }
        return output[...]
    }

    func append(line: ArraySlice<UInt8>) {
        guard rows < height else { return }
        let start = (rows % 8) * width
        let n = min(width, line.count)
        strip.replaceSubrange(start..<(start + n), with: line.prefix(n))
        for i in (start + n)..<(start + width) { strip[i] = 255 }
        rows += 1
        if rows % 8 == 0 { encodeStrip() }
    }

    /// The header has already promised `height` rows. Either pads a short page with white, or
    /// states the real height in a DNL segment, as the scanner does for color feeder pages.
    func finish(pad: Bool) {
        let white = [UInt8](repeating: 255, count: width)
        while rows < (pad ? height : 1) { append(line: white[...]) }
        if rows % 8 != 0 {
            let last = Array(strip[((rows - 1) % 8 * width)..<((rows - 1) % 8 * width + width)])
            for r in (rows % 8)..<8 { strip.replaceSubrange((r * width)..<(r * width + width), with: last) }
            encodeStrip()
        }
        if bitCount > 0 { put(0x7F, 7) }
        if rows < height { output += [0xFF, 0xDC, 0, 4, UInt8(rows >> 8), UInt8(rows & 255)] }
        output += [0xFF, 0xD9]
    }

    private func encodeStrip() {
        var block = [Float](repeating: 0, count: 64), temp = block
        var q = [Int](repeating: 0, count: 64)
        for bx in stride(from: 0, to: width, by: 8) {
            for y in 0..<8 { for x in 0..<8 {
                block[y * 8 + x] = Float(strip[y * width + min(bx + x, width - 1)]) - 128
            } }
            Self.dct.withUnsafeBufferPointer { c in
                for y in 0..<8 { for u in 0..<8 {
                    var s: Float = 0
                    for x in 0..<8 { s += block[y * 8 + x] * c[u * 8 + x] }
                    temp[y * 8 + u] = s
                } }
                for u in 0..<8 { for v in 0..<8 {
                    var s: Float = 0
                    for y in 0..<8 { s += temp[y * 8 + u] * c[v * 8 + y] }
                    let n = v * 8 + u
                    q[n] = Int((s * divisors[n]).rounded())
                } }
            }
            encode(q)
        }
    }

    private func encode(_ q: [Int]) {
        func magnitude(_ v: Int) -> (bits: UInt64, size: Int) {
            let size = Int.bitWidth - abs(v).leadingZeroBitCount
            return (UInt64(v < 0 ? v + (1 << size) - 1 : v), size)
        }
        let dc = magnitude(q[0] - previousDC)
        previousDC = q[0]
        put(Self.dcCodes[dc.size]); put(dc.bits, dc.size)
        var run = 0
        for k in 1..<64 {
            let v = q[Self.zigzag[k]]
            if v == 0 { run += 1; continue }
            while run > 15 { put(Self.acCodes[0xF0]); run -= 16 }
            let m = magnitude(v)
            put(Self.acCodes[run << 4 | m.size]); put(m.bits, m.size)
            run = 0
        }
        if run > 0 { put(Self.acCodes[0]) }
    }

    private func put(_ c: (code: UInt64, length: Int)) { put(c.code, c.length) }

    private func put(_ value: UInt64, _ count: Int) {
        bits = bits << UInt64(count) | value
        bitCount += count
        while bitCount >= 8 {
            let byte = UInt8(truncatingIfNeeded: bits >> UInt64(bitCount - 8))
            output.append(byte)
            if byte == 0xFF { output.append(0) }
            bitCount -= 8
        }
    }
}
