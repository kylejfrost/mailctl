import Foundation
import ImageIO
import zlib

/// The HTML worker identifies the exact src attributes it canonicalized. Check
/// their containers before asking ImageIO to decode anything, then require a
/// complete single image of the same type and dimensions before calling Mail.
enum InlineDraftImages {
    private typealias Size = (width: Int, height: Int)
    private static let maxSide = 2048
    private static let maxDraftPixels = 8 * 1024 * 1024

    private static func bounded(_ size: Size) -> Bool {
        (1...maxSide).contains(size.width) && (1...maxSide).contains(size.height)
    }

    static func accepts(_ uris: [String]) -> Bool {
        guard uris.count <= 16 else { return false }
        var bytesLeft = 512 * 1024
        var pixelsLeft = maxDraftPixels
        for uri in uris {
            bytesLeft -= uri.utf8.count
            let parts = uri.split(separator: ",", maxSplits: 1)
            guard bytesLeft >= 0, parts.count == 2,
                  let data = Data(base64Encoded: String(parts[1])), !data.isEmpty else { return false }
            let bytes = [UInt8](data)
            let type: String
            let declared: Size?
            switch parts[0].lowercased() {
            case "data:image/png;base64": (type, declared) = ("public.png", pngSize(bytes, pixelBudget: pixelsLeft))
            case "data:image/gif;base64": (type, declared) = ("com.compuserve.gif", gifSize(bytes))
            case "data:image/jpeg;base64": (type, declared) = ("public.jpeg", jpegSize(bytes))
            default: return false
            }
            guard let declared, bounded(declared) else { return false }
            pixelsLeft -= declared.width * declared.height
            guard pixelsLeft >= 0, isComplete(data, type: type, size: declared) else { return false }
        }
        return true
    }

    private static func isComplete(_ data: Data, type: String, size: Size) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == type, CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              properties[kCGImagePropertyPixelWidth as String] as? Int == size.width,
              properties[kCGImagePropertyPixelHeight as String] as? Int == size.height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                  kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary), image.width == size.width, image.height == size.height,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return false }
        return true
    }

    private static func be16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
    private static func le16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i + 1]) << 8 | Int(b[i]) }
    private static func be32(_ b: [UInt8], _ i: Int) -> Int { be16(b, i) << 16 | be16(b, i + 2) }

    private static func pngSize(_ b: [UInt8], pixelBudget: Int) -> Size? {
        guard b.count >= 33, b.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              be32(b, 8) == 13, b[12..<16].elementsEqual("IHDR".utf8) else { return nil }
        let size = (width: be32(b, 16), height: be32(b, 20))
        let depth = Int(b[24])
        let channels: Int
        switch b[25] {
        case 0 where [1, 2, 4, 8, 16].contains(depth): channels = 1
        case 2 where [8, 16].contains(depth): channels = 3
        case 3 where [1, 2, 4, 8].contains(depth): channels = 1
        case 4 where [8, 16].contains(depth): channels = 2
        case 6 where [8, 16].contains(depth): channels = 4
        default: return nil
        }
        guard bounded(size), size.width * size.height <= pixelBudget,
              b[26] == 0, b[27] == 0, b[28] <= 1 else { return nil }
        // Do not admit APNG, embedded thumbnails, or compressed metadata.
        let allowed: Set = ["IHDR", "PLTE", "IDAT", "IEND", "tRNS", "gAMA", "cHRM", "sRGB", "pHYs", "sBIT", "bKGD", "tIME", "tEXt", "cICP"]
        var i = 8
        var compressed: [UInt8] = []
        var sawPixels = false
        var endedPixels = false
        return b.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else { return nil }
            while b.count - i >= 12 {
                let length = be32(b, i)
                guard length <= b.count - i - 12 else { return nil }
                let end = i + 8 + length
                let name = String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self)
                guard allowed.contains(name), name != "IHDR" || i == 8,
                      crc32(0, base + i + 4, UInt32(4 + length)) == UInt(be32(b, end)) else { return nil }
                if name == "IEND" {
                    guard !compressed.isEmpty, length == 0, end + 4 == b.count,
                          validPNGScanlines(compressed, size: size, bitsPerPixel: depth * channels, interlaced: b[28] == 1)
                    else { return nil }
                    return size
                }
                if name == "IDAT" {
                    guard !endedPixels else { return nil }
                    compressed.append(contentsOf: b[(i + 8)..<end])
                    sawPixels = true
                } else if sawPixels {
                    endedPixels = true
                }
                i = end + 4
            }
            return nil
        }
    }

    private static func validPNGScanlines(_ compressed: [UInt8], size: Size, bitsPerPixel: Int, interlaced: Bool) -> Bool {
        // Each scanline begins with a filter byte. Adam7 encodes seven
        // independent passes; ignore passes that contain no pixels.
        let passes = interlaced ? [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
                                   (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)] : [(0, 0, 1, 1)]
        let rows = passes.compactMap { x, y, dx, dy -> (stride: Int, count: Int)? in
            guard x < size.width, y < size.height else { return nil }
            let width = (size.width - x + dx - 1) / dx
            return (1 + (width * bitsPerPixel + 7) / 8, (size.height - y + dy - 1) / dy)
        }
        let expected = rows.reduce(0) { $0 + $1.stride * $1.count }
        // ImageIO tolerates truncated or excessive PNG row data. Cap inflate
        // separately and require exactly the announced pixels and one stream.
        var inflated = [UInt8](repeating: 0, count: expected + 1)
        var outputLength = UInt(inflated.count)
        var inputLength = UInt(compressed.count)
        guard uncompress2(&inflated, &outputLength, compressed, &inputLength) == Z_OK,
              outputLength == expected, inputLength == compressed.count else { return false }
        var offset = 0
        for row in rows {
            for _ in 0..<row.count {
                guard inflated[offset] <= 4 else { return false }
                offset += row.stride
            }
        }
        return true
    }

    private static func gifSize(_ b: [UInt8]) -> Size? {
        guard b.count >= 14, b.starts(with: "GIF87a".utf8) || b.starts(with: "GIF89a".utf8) else { return nil }
        let size = (width: le16(b, 6), height: le16(b, 8))
        func tableSize(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        var i = 13 + tableSize(b[10])
        var frame = false
        while i < b.count {
            switch b[i] {
            case 0x3b: return frame && i == b.count - 1 ? size : nil // trailer
            case 0x2c: // image descriptor
                guard !frame, b.count - i >= 11 else { return nil }
                let width = le16(b, i + 5), height = le16(b, i + 7)
                guard width > 0, height > 0, le16(b, i + 1) + width <= size.width,
                      le16(b, i + 3) + height <= size.height else { return nil }
                i += 10 + tableSize(b[i + 9])
                guard i < b.count, (2...8).contains(b[i]) else { return nil }
                i += 1 // LZW code size; compressed data comes in sub-blocks.
                guard i < b.count, b[i] != 0 else { return nil }
                frame = true
            case 0x21: // Only graphic control and comments, no application or plain-text blocks.
                guard b.count - i >= 3 else { return nil }
                if b[i + 1] == 0xf9 {
                    guard b.count - i >= 8, b[i + 2] == 4, b[i + 7] == 0 else { return nil }
                    i += 8
                    continue
                }
                guard b[i + 1] == 0xfe else { return nil }
                i += 2
            default: return nil
            }
            while i < b.count, b[i] != 0 { i += 1 + Int(b[i]) }
            guard i < b.count else { return nil }
            i += 1 // end of sub-block chain
        }
        return nil
    }

    private static func jpegSize(_ b: [UInt8]) -> Size? {
        guard b.starts(with: [0xff, 0xd8, 0xff]) else { return nil }
        var i = 2
        var size: Size?
        var inScan = false
        var scans = 0
        while i < b.count {
            if inScan, b[i] != 0xff { i += 1; continue }
            guard b[i] == 0xff else { return nil }
            repeat { i += 1 } while i < b.count && b[i] == 0xff
            guard i < b.count else { return nil }
            let marker = b[i]
            i += 1
            if inScan, marker == 0 || (0xd0...0xd7).contains(marker) { continue } // stuffed byte/restart
            if marker == 0xd9 { return scans > 0 && i == b.count ? size : nil }
            guard b.count - i >= 2 else { return nil }
            let length = be16(b, i)
            guard length >= 2, length <= b.count - i else { return nil }
            inScan = marker == 0xda
            switch marker {
            case 0xc0...0xc2: // baseline, extended sequential or progressive frame
                guard size == nil, length >= 8, b[i + 2] == 8 else { return nil }
                let components = Int(b[i + 7])
                guard [1, 3, 4].contains(components), length == 8 + 3 * components else { return nil }
                size = (be16(b, i + 5), be16(b, i + 3))
            case 0xda:
                scans += 1
                guard size != nil, scans <= 16, length >= 6,
                      (1...4).contains(b[i + 2]), length == 6 + 2 * Int(b[i + 2]) else { return nil }
            case 0xc4, 0xdb, 0xdd, 0xfe: break // coding tables, restart interval, comment
            case 0xe0: // JFIF without an embedded thumbnail
                guard length == 16, b[(i + 2)..<(i + 7)].elementsEqual("JFIF\0".utf8), b[i + 14] == 0, b[i + 15] == 0 else { return nil }
            case 0xee: // Adobe color transform marker only
                guard length == 14, b[(i + 2)..<(i + 7)].elementsEqual("Adobe".utf8) else { return nil }
            default: return nil // includes additional images via MPF/Exif and uncommon JPEG encodings
            }
            i += length
        }
        return nil
    }
}
