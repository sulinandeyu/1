#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
import Foundation
import CoreGraphics
import CoreImage
import Darwin
import os
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import Vision
import CoreVideo

struct ODDResult {
    let jpeg: Data
    let name: String
    let trace: String
    let record: Data
}

struct ODDRejection: LocalizedError {
    let record: Data
    var errorDescription: String? { "ODD 所有印样未通过复核，已保留原图" }
}

// PT020-PRINT. Capture bytes stay on the device. The same kernel is used for
// small contact prints, native-resolution inspection and the final tiled print.
struct ODDEngine {
    enum Edition: Sendable {
        case adaptive26, joint24
        // Explicit developer comparison only. A failed print never switches editions.
        static var current: Edition {
            ProcessInfo.processInfo.arguments.contains("-CompareJoint24") ? .joint24 : .adaptive26
        }
    }

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let extended = CGColorSpace(name: CGColorSpace.extendedSRGB)!
    private static let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false
    ])
    private static func fail(_ reason: String) -> PhotoProcessingError {
        .qualityValidationFailed("ODD · \(reason)")
    }
    private struct InvalidTrial: Error { let kind: String }

    // Known simultaneous scratch: Lab + seven float planes + masks, input
    // and output, plus a CI half-float tile. Recompute with the actual halo.
    private static func scratch(block: Int, halo: Int, width: Int, height: Int, paired: Bool = false) -> Int {
        let side = block + 2*halo
        let pixelCount = min(side,width)*min(side,height)
        // Both workers read the same immutable Float32 source. Their kernel
        // workspaces and their output only overlap at the inner seam.
        let extra = paired ? min(side,width)*min(2*halo,height)*(12+28+20+4) : 0
        return pixelCount*(12+28+20+16+4+8) + min(block,height)*width*4 + extra
    }
    private static func canAllocate(_ bytes: Int) -> Bool {
#if targetEnvironment(simulator)
        // Simulator has no iOS per-process Jetsam entitlement.
        return true
#else
        return bytes < Int(clamping: os_proc_available_memory())
#endif
    }
    private struct Entry: Decodable {
        let id: Int
        let key: String
        let title: String
        let film: String?
        let sha256: String?
    }

    struct Style {
        let id: Int
        let key: String
        let title: String
        let table: [Float]
        let signature: String
        var edition: Edition = .joint24

        func apply(_ rgba: [Float], width: Int, height: Int, x: Int, y: Int,
                   canvas: CGSize, parameters: [Float], rows: Range<Int>? = nil) throws -> [UInt8] {
            let slice = rows ?? 0..<height
            guard width > 0, height > 0, rgba.count == width * height * 4,
                  slice.lowerBound >= 0, slice.upperBound <= height, !slice.isEmpty
            else { throw ODDEngine.fail("输入尺寸错误") }
            var pixels = [UInt8](repeating: 0, count: slice.count * width * 4)
            let ok = rgba.withUnsafeBufferPointer { input -> Int32 in
                let src = input.baseAddress!.advanced(by: slice.lowerBound * width * 4)
                if edition == .adaptive26 {
                    guard parameters.count == Int(PT26_COUNT) else { return 0 }
                    return pt26_print(parameters, src, &pixels, Int32(width), Int32(slice.count),
                                      Int32(x), Int32(y + slice.lowerBound), Int32(canvas.width), Int32(canvas.height))
                }
                return odd_print(Int32(id), table, Int32(table.count), parameters, Int32(parameters.count),
                                 src, &pixels, Int32(width), Int32(slice.count), Int32(x), Int32(y + slice.lowerBound),
                                 Int32(canvas.width), Int32(canvas.height))
            }
            guard ok == 1 else { throw ODDEngine.fail("图层运算失败 \(key)") }
            return pixels
        }
    }

    static func styles() throws -> [Style] {
        guard let root = Bundle.main.url(forResource: "catalog", withExtension: "json",
                                         subdirectory: "ODDResources") else { throw fail("模板目录缺失") }
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: root))
        guard entries.count == 12 else { throw fail("模板数量错误") }
        return try entries.enumerated().map { i, row in
            guard row.id == i, odd_margin(Int32(i)) >= 0 else { throw fail("模板顺序错误") }
            var lut: [Float] = []
            if let film = row.film {
                let url = root.deletingLastPathComponent().appendingPathComponent(film + ".bin")
                let bytes = try Data(contentsOf: url)
                let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                guard digest == row.sha256, bytes.count == 33 * 33 * 33 * 12 else {
                    throw fail("无法验证 \(film)")
                }
                lut = [Float](repeating: 0, count: bytes.count / 4)
                _ = lut.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
            }
            return Style(id: i, key: row.key, title: row.title, table: lut, signature: row.sha256 ?? "—")
        }
    }

    private struct Raster {
        let w: Int, h: Int
        let data: Data
        func cgImage() throws -> CGImage {
            guard let provider = CGDataProvider(data: data as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: w * 4, space: ODDEngine.space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw ODDEngine.fail("无法构造 RGB 图像") }
            return image
        }
    }

    // CI coordinates increase upwards. Converting a cropped CGImage into a
    // float bitmap gives us top-first rows while retaining out-of-sRGB values.
    private struct Tile {
        let bytes: [Float]
        let rect: CGRect, canvas: CGSize
        init(_ source: CIImage, _ rect: CGRect) throws {
            self.rect = rect
            canvas = source.extent.size
            let w = Int(rect.width), h = Int(rect.height)
            let region = CGRect(x: rect.minX, y: source.extent.height - rect.maxY,
                                width: rect.width, height: rect.height)
            guard let image = ODDEngine.context.createCGImage(source, from: region, format: .RGBAh,
                                                               colorSpace: ODDEngine.extended)
            else { throw ODDEngine.fail("原图解码失败") }
            var rgba = [Float](repeating: 0, count: w * h * 4)
            try rgba.withUnsafeMutableBytes { buf in
                let info: CGBitmapInfo = [.floatComponents, .byteOrder32Little,
                                           CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)]
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 32,
                                          bytesPerRow: 16 * w, space: ODDEngine.extended, bitmapInfo: info.rawValue)
                else { throw ODDEngine.fail("浮点画布不可用") }
                ctx.setBlendMode(.copy)
                ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
            }
            bytes = rgba
        }
        // PT023-TILE. A subimage may still expose the parent row stride.
        // Never import its last (possibly partial) row as an IOSurface.
        // Draw the oriented source straight into owned, tightly packed
        // Float32 rows. Quartz clips to this tile before applying the CTM.
        init(decoded: CGImage, region: CGRect, extent: CGRect, transform: CGAffineTransform) throws {
            self.rect = CGRect(origin: .zero, size: region.size)
            self.canvas = region.size
            let width = Int(region.width), height = Int(region.height)
            var pixels = [Float](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                let flags: CGBitmapInfo = [.floatComponents, .byteOrder32Little,
                    CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)]
                guard let destination = CGContext(data: buffer.baseAddress, width: width, height: height,
                    bitsPerComponent: 32, bytesPerRow: 16*width, space: ODDEngine.extended,
                    bitmapInfo: flags.rawValue) else { throw ODDEngine.fail("分块浮点画布不可用") }
                destination.setBlendMode(.copy)
                destination.interpolationQuality = .none
                destination.translateBy(x: -region.minX, y: region.maxY-extent.height)
                destination.concatenate(transform)
                destination.draw(decoded, in: CGRect(x:0,y:0,width:decoded.width,height:decoded.height))
            }
            self.bytes = pixels
        }
        func printPixels(_ choice: Choice) throws -> [UInt8] {
            try choice.style.apply(bytes, width: Int(rect.width), height: Int(rect.height),
                                   x: Int(rect.minX), y: Int(rect.minY), canvas: canvas, parameters: choice.kernel)
        }
    }
    private struct Choice {
        let style: Style
        let kind: String
        let controls: [Float]
        var atlas: [Float] = []
        var kernel: [Float] { controls + atlas }
        var name: String { style.title + " " + kind }
        func halo(_ size: CGSize) -> Int {
            if style.edition == .adaptive26 {
                return Int(pt26_margin(controls, Int32(size.width), Int32(size.height)))
            }
            return Int(odd_margin(Int32(style.id))) + (controls[12] == 0 ? 0 : 18)
        }
    }

    // Instrument the actual decoder and tile kernel, including halo and global mask coordinates.
    static func verificationPixels(_ bytes: Data, style: Style, controls: [Float], block: Int,
                                   paired: Bool = false) throws -> Data {
        let frame = try Frame(bytes)
        let c = Choice(style: style, kind: "test", controls: controls)
        return try printArea(frame, frame.extent, c, block: block, paired: paired).data
    }
#if DEBUG
    static func verificationInput(_ bytes: Data, region: CGRect) throws -> [Float] {
        try Frame(bytes).tile(region).bytes
    }
#endif
    static func clearCaches() { context.clearCaches() }

    // PT022-MEM. A single ImageIO decode. Only the thumbnail goes through
    // a CI raster. Full resolution uses a tile-size Quartz destination.
    private final class Frame {
        let source: CGImageSource
        let orientation: Int32
        let extent: CGRect
        let dimensions: CGSize
        let depth: Int
        var full: CGImage?
        // Only immutable source patches, never candidate pixels. Retain the
        // latest subject / light / shadow trio during native verification.
        private var patches: [(CGRect, Tile)] = []
        private(set) var patchHits = 0
        private(set) var patchReads = 0

        func clearPatches() { patches.removeAll() }

        func patch(_ rect: CGRect) throws -> Tile {
            if ODDSessions.constrained { clearPatches(); return try tile(rect) }
            if let cached = patches.first(where: { $0.0 == rect }) {
                patchHits += 1
                return cached.1
            }
            patchReads += 1
            if patches.count == 3 { patches.removeFirst() }
            let value = try tile(rect)
            patches.append((rect, value))
            return value
        }

        init(_ bytes: Data, log: Bool = true) throws {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let src = CGImageSourceCreateWithData(bytes as CFData, options),
                  let type = CGImageSourceGetType(src) as String?,
                  let uti = UTType(type), uti.conforms(to: .image),
                  !uti.conforms(to: .rawImage),
                  let meta = CGImageSourceCopyPropertiesAtIndex(src, 0, options) as? [CFString: Any],
                  let w = meta[kCGImagePropertyPixelWidth] as? Int,
                  let h = meta[kCGImagePropertyPixelHeight] as? Int,
                  w > 0, h > 0, w <= 65500, h <= 65500, w*h <= Int(Int32.max)/4
            else { throw ODDEngine.fail("照片格式或尺寸不支持，请选择 HEIC、JPEG 或 PNG 的已显影照片") }
            let bytesPerPixel = (meta[kCGImagePropertyDepth] as? Int ?? 8) > 8 ? 8 : 4
            let maxHalo = (0..<12).map { Int(odd_margin(Int32($0))) }.max()! + 18
            let minimumScratch = ODDEngine.scratch(block: 256, halo: maxHalo, width: max(w,h), height: min(w,h))
            guard !log || ODDEngine.canAllocate(w*h*bytesPerPixel + minimumScratch) else {
                throw ODDEngine.fail("当前可用内存无法容纳原尺寸解码，请稍后再试")
            }
            source = src
            let value = (meta[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
            guard (1...8).contains(value) else { throw ODDEngine.fail("照片方向无效") }
            orientation = value
            dimensions = CGSize(width: w, height: h)
            depth = meta[kCGImagePropertyDepth] as? Int ?? 8
            extent = CGRect(x: 0, y: 0, width: value > 4 ? h : w, height: value > 4 ? w : h)
            if log {
                ODDSessions.mark("metadata", ["width": "\(w)", "height": "\(h)", "orientation": "\(value)",
                    "bytes": "\(bytes.count)", "type": type, "depth": "\(depth)",
                    "profile": meta[kCGImagePropertyProfileName] as? String ?? "unspecified",
                    "output": "SDR sRGB JPEG 0.98 upright"])
            }
        }

        func thumbnail() throws -> CIImage {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 448,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { throw ODDEngine.fail("无法读取照片预览") }
            let ratio = min(1, 224/max(extent.width, extent.height))
            let w = max(1,Int(extent.width*ratio)), h = max(1,Int(extent.height*ratio))
            let sx = CGFloat(w)/CGFloat(image.width), sy = CGFloat(h)/CGFloat(image.height)
            return CIImage(cgImage: image).clampedToExtent().applyingFilter("CILanczosScaleTransform",
                parameters: [kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx/sy])
                .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        }

        func decode() throws {
            try ODDSessions.check()
            if full != nil { return }
            ODDSessions.mark("imageio_decode")
            let opts = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: true] as CFDictionary
            guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, opts),
                  decoded.width == Int(dimensions.width), decoded.height == Int(dimensions.height),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
            else { throw ODDEngine.fail("无法完整解码原图") }
            full = decoded
            ODDSessions.mark("decoded", ["bitmap": "\(decoded.bytesPerRow)x\(decoded.height)",
                "decodedBPC": "\(decoded.bitsPerComponent)", "decodedSpace": decoded.colorSpace?.name as String? ?? "unknown"])
        }
        // Calculate the EXIF transform from bounds only. No source pixels
        // or full-size intermediate bitmap are required for this operation.
        private lazy var drawTransform: CGAffineTransform = {
            let bounds = CGRect(origin: .zero, size: dimensions)
            let plane = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: bounds)
            return plane.orientationTransform(forExifOrientation: orientation)
        }()

        func tile(_ upright: CGRect) throws -> Tile {
            try decode()
            guard let decoded = full, !upright.isEmpty, extent.contains(upright),
                  upright == upright.integral else { throw ODDEngine.fail("分块坐标无效") }
            return try Tile(decoded: decoded, region: upright, extent: extent, transform: drawTransform)
        }
    }

    // PT024-STRIPE. Exactly one worker owns each result slot. All workers
    // finish before the caller reads results or writes any row of the band.
    // Quartz, cancellation, and I/O stay on the serial session owner.
    private final class Stripe: @unchecked Sendable {
        let visible: Range<Int>
        let padded: Range<Int>
        var result: Result<[UInt8], Error>?

        init(_ visible: Range<Int>, height: Int, halo: Int) {
            self.visible = visible
            padded = max(0, visible.lowerBound - halo)..<min(height, visible.upperBound + halo)
        }
    }

    // Reuse a single band, including at the bottom edge. Never write through a
    // sparse mmap (out-of-disk SIGBUS). Each write can fail with a normal error.
    private static func bands(_ image: Frame, _ region: CGRect, _ choice: Choice,
                              block: Int, paired: Bool = false, consume: (Data) throws -> Void) throws {
        let w = Int(region.width), h = Int(region.height)
        let halo = choice.halo(image.extent.size)
        let pad = CGFloat(halo)
        let kernel = choice.kernel
        let canvas = image.extent.size
        let usePatchCache = region != image.extent && w <= 256 && h <= 256
        var band = Data(count: min(block,h)*w*4)
        for y in stride(from: 0, to: h, by: block) {
            let height = min(block, h-y)
            if band.count != w*height*4 { band.count = w*height*4 }
            try band.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                for x in stride(from: 0, to: w, by: block) {
                    try ODDSessions.check()
                    try autoreleasepool {
                        let core = CGRect(x: Int(region.minX)+x, y: Int(region.minY)+y,
                                          width: min(block,w-x), height: height)
                        let outer = core.insetBy(dx: -pad, dy: -pad).intersection(image.extent)
                        let tile = try usePatchCache ? image.patch(outer) : image.tile(outer)
                        let rows = Int(outer.height)
                        let left = Int(core.minX-outer.minX), top = Int(core.minY-outer.minY)
                        let split = paired && height > 2*halo && height >= 128 && !ODDSessions.constrained
                        let seam = top + height/2
                        let visible = split ? [top..<seam, seam..<(top+height)] : [top..<(top+height)]
                        let stripes = visible.map { Stripe($0, height: rows, halo: halo) }
                        let develop: @Sendable (Int) -> Void = { i in
                            let stripe = stripes[i]
                            stripe.result = Result {
                                try choice.style.apply(tile.bytes, width: Int(outer.width), height: rows,
                                    x: Int(outer.minX), y: Int(outer.minY), canvas: canvas,
                                    parameters: kernel, rows: stripe.padded)
                            }
                        }
                        if split { DispatchQueue.concurrentPerform(iterations: 2, execute: develop) }
                        else { develop(0) }
                        try ODDSessions.check()
                        for stripe in stripes {
                            guard let result = stripe.result else { throw fail("分块处理未完成") }
                            let pixels = try result.get()
                            pixels.withUnsafeBytes { src in
                                for row in stripe.visible {
                                    let offset = ((row-stripe.padded.lowerBound)*Int(outer.width)+left)*4
                                    target.baseAddress!.advanced(by: ((row-top)*w+x)*4).copyMemory(
                                        from: src.baseAddress!.advanced(by: offset), byteCount: Int(core.width)*4)
                                }
                            }
                        }
                    }
                }
            }
            try autoreleasepool { try consume(band) }
        }
    }

    private static func printArea(_ image: Frame, _ region: CGRect, _ choice: Choice, block: Int = 512,
                                  paired: Bool = false) throws -> Raster {
        var data = Data()
        try bands(image, region, choice, block: block, paired: paired) { data.append($0) }
        return Raster(w: Int(region.width), h: Int(region.height), data: data)
    }

    private static func fullJPEG(_ image: Frame, _ choice: Choice, output: URL? = nil) throws -> Data {
        image.clearPatches()
        let w = Int(image.extent.width), h = Int(image.extent.height)
        let halo = choice.halo(image.extent.size)
        let standard = scratch(block: 512,halo: halo,width: w,height: h)
        let block = ODDSessions.constrained || w > 8192 || !canAllocate(standard) ? 256 : 512
        let system = ProcessInfo.processInfo
        let paired = block == 512 && system.activeProcessorCount >= 2 &&
            (system.thermalState == .nominal || system.thermalState == .fair) &&
            canAllocate(scratch(block: block, halo: halo, width: w, height: h, paired: true))
        guard canAllocate(scratch(block: block,halo: halo,width: w,height: h)) else {
            throw fail("可用内存不足以完成原尺寸分块渲染，请稍后再试")
        }
        let fm = FileManager.default
        let raw = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".rgba")
        let jpg = output ?? fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        let attr: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        guard fm.createFile(atPath: raw.path, contents: nil, attributes: attr) else { throw fail("临时空间不足") }
        defer { if fm.fileExists(atPath: raw.path) { try? fm.removeItem(at: raw) } }
        let handle = try FileHandle(forWritingTo: raw)
        // Unlinked scratch file is reclaimed even when the process is killed.
        let reader = try FileHandle(forReadingFrom: raw)
        try fm.removeItem(at: raw)
        ODDSessions.mark("tiled_print", ["candidate": choice.kind, "block": "\(block)", "halo": "\(halo)",
            "maxLanes": paired ? "2" : "1", "patchHits": "\(image.patchHits)", "patchReads": "\(image.patchReads)",
            "buffer": "\(w)x\(min(block,h))x4", "diskBytes": "\(w*h*4)"])
        try bands(image, image.extent, choice, block: block, paired: paired) { try handle.write(contentsOf: $0) }
        try handle.close()
        try ODDSessions.check()
        ODDSessions.mark("encode_jpeg")
        guard fm.createFile(atPath: jpg.path, contents: nil, attributes: attr) else { throw fail("无法写入成片") }
        defer { if output == nil { try? fm.removeItem(at: jpg) } }
        try autoreleasepool {
            let length = w*h*4
            guard let p = mmap(nil, length, PROT_READ, MAP_PRIVATE, reader.fileDescriptor, 0), p != MAP_FAILED
            else { throw fail("无法映射分块结果") }
            guard let provider = CGDataProvider(dataInfo: nil, data: p, size: length, releaseData: { _, bytes, size in
                munmap(UnsafeMutableRawPointer(mutating: bytes), size)
            }) else { munmap(p, length); throw fail("无法建立只读像素源") }
            guard let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w*4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                  let writer = CGImageDestinationCreateWithURL(jpg as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw fail("JPEG 编码器不可用") }
            let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.98, kCGImagePropertyOrientation: 1]
            CGImageDestinationAddImage(writer, cg, options as CFDictionary)
            guard CGImageDestinationFinalize(writer) else { throw fail("JPEG 编码失败") }
        }
        try reader.close()
        let data = try Data(contentsOf: jpg, options: .alwaysMapped)
        ODDSessions.mark("encoded", ["jpegBytes": "\(data.count)"])
        return data
    }
    private static func sites(_ tile: Tile, canvas: CGSize, excluding focus: CGRect) -> [CGRect] {
        let w = Int(tile.rect.width), h = Int(tile.rect.height)
        guard w > 2, h > 2 else { return [] }
        let side = min(160, canvas.width, canvas.height)
        var rects = [focus]
        let data = tile.bytes
        for highlight in [true,false] {
            var maximum: Float = 0
            var point: CGPoint?
            for y in 1..<(h-1) {
                for x in 1..<(w-1) {
                    let i = 4*(y*w+x)
                    let hi = max(data[i], data[i+1], data[i+2])
                    let lo = min(data[i], data[i+1], data[i+2])
                    let edge = abs(data[i+1]-data[i-3]) + abs(data[i+1]-data[i-4*w+1])
                    let strength = highlight ? hi*hi*edge : (hi-lo)*(1+edge)
                    if strength <= maximum { continue }
                    let location = CGPoint(x: (CGFloat(x)+0.5)*canvas.width/CGFloat(w),
                                           y: (CGFloat(y)+0.5)*canvas.height/CGFloat(h))
                    if rects.contains(where: { $0.contains(location) }) { continue }
                    maximum = strength
                    point = location
                }
            }
            if let center = point {
                let x = min(max(0,center.x-side/2),canvas.width-side)
                let y = min(max(0,center.y-side/2),canvas.height-side)
                rects.append(CGRect(x: floor(x),y: floor(y),width: side,height: side))
            }
        }
        return Array(rects.dropFirst())
    }


    private typealias Record = [String: Any]
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func resource(_ name: String) throws -> Data {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "ODDResources")
        else { throw fail("缺少模板执行合同") }
        return try Data(contentsOf: url)
    }
    private static func measure(_ tile: Tile, _ bytes: [UInt8]?, _ box: [Float]) throws -> [Float] {
        try measureRGBA(tile.bytes, bytes, Int(tile.rect.width), Int(tile.rect.height), box)
    }
    static func measureRGBA(_ input: [Float], _ bytes: [UInt8]?, _ width: Int, _ height: Int,
                            _ box: [Float]) throws -> [Float] {
        guard width > 0, height > 0, width <= 4194304/height, input.count == width*height*4 else {
            throw fail("样片尺寸无效")
        }
        var values = [Float](repeating: 0, count: 96)
        let w = Int32(width), h = Int32(height)
        guard box.count == 4 else { throw fail("选区无效") }
        let ok: Int32
        if let bytes {
            guard bytes.count == input.count else { throw fail("样片大小不一致") }
            ok = odd_measure(input, bytes, w, h, box, &values)
        } else {
            ok = odd_measure(input, nil, w, h, box, &values)
        }
        guard ok == 1 && values.allSatisfy({ $0.isFinite }) else { throw fail("像素测量失败") }
        return values
    }
    static func assess(_ a: [Float], _ v: [Float], _ g: [Float]) -> [Float] {
        precondition(a.count == 96 && v.count == 96 && g.count == 12)
        var loss = [Float](repeating: 0, count: 9)
        odd_assess(a, v, g, &loss)
        return loss
    }

    // PT024-IDENTITY · APPLE-VISION-01/02. Cross-check actual detections
    // against segmentation on the same upright, letterboxed input.
    private static let atlasCount = 96 * 96 * 6
    private struct Observation {
        let focus: CGRect?
        let person: [Float]
        let attention: [Float]
        let source: String
        let identity: Record
    }
    private static func plane(_ image: CVPixelBuffer?, _ w: Int, _ h: Int) -> [Float] {
        guard let image, w > 0, h > 0 else { return [] }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let stride = CVPixelBufferGetBytesPerRow(image)
        let format = CVPixelBufferGetPixelFormatType(image)
        let floating = format == kCVPixelFormatType_OneComponent32Float
        guard !CVPixelBufferIsPlanar(image), width > 0, height > 0,
              floating || format == kCVPixelFormatType_OneComponent8,
              stride >= width * (floating ? 4 : 1),
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return [] }
        func pixel(_ x: Int, _ y: Int) -> Float {
            let row = base.advanced(by: y*stride)
            if floating { return row.assumingMemoryBound(to: Float.self)[x] }
            return Float(row.assumingMemoryBound(to: UInt8.self)[x])/255
        }
        var data = [Float](repeating: 0, count: w*h)
        for y in 0..<h {
            let v = max(0,min(Float(height-1),(Float(y)+0.5)*Float(height)/Float(h)-0.5))
            let j = Int(v), b = min(j+1,height-1)
            for x in 0..<w {
                let u = max(0,min(Float(width-1),(Float(x)+0.5)*Float(width)/Float(w)-0.5))
                let i = Int(u), r = min(i+1,width-1)
                let a0 = pixel(i,j), b0 = pixel(i,b)
                let top = a0 + (pixel(r,j)-a0)*(u-Float(i))
                let bottom = b0 + (pixel(r,b)-b0)*(u-Float(i))
                let sample = top + (bottom-top)*(v-Float(j))
                guard sample.isFinite else { return [] }
                data[y*w+x] = min(1,max(0,sample))
            }
        }
        return data
    }

    /// Uses a detector as spatial evidence. Never paints the rectangle
    /// into a mask. Returning nil is a failure, distinct from no detection.
    static func verifiedSilhouette(_ people: inout [Float], width: Int, height: Int,
                                   detections: [Float]) -> [Float]? {
        guard width > 0, height > 0, width <= 4194304/height,
              people.count == width*height, detections.count.isMultiple(of: 6),
              detections.count/6 <= 4096 else { return nil }
        var stats = [Float](repeating: 0,count: 6)
        guard odd_identity(&people,Int32(width),Int32(height),detections,
                           Int32(detections.count/6),&stats) == 1 else { return nil }
        return stats
    }

    private static func observe(_ view: CGImage) -> Observation {
        let w = view.width, h = view.height
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: view, options: [:])
        try? handler.perform([attention])
        let salience = attention.results?.first
        let pixels = plane(salience?.pixelBuffer, w, h)
        let person = VNGeneratePersonSegmentationRequest()
        person.qualityLevel = .balanced
        person.outputPixelFormat = kCVPixelFormatType_OneComponent8
        // A 390 x 18000 scroll capture yields a 4 x 224 metering image.
        // Give segmentation its own upright, square input and restore the
        // original coordinates. No stretching, cropping or padding of the print.
        let side = max(w,h)
        let left = (side-w)/2, top = (side-h)/2
        var people: [Float] = []
        var identity: Record = ["status": "unavailable"]
        if let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side*4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            canvas.setFillColor(gray: 0, alpha: 1)
            canvas.fill(CGRect(x:0,y:0,width:side,height:side))
            canvas.draw(view, in: CGRect(x:left, y:side-top-h, width:w, height:h))
            if let image = canvas.makeImage() {
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                try? handler.perform([person])
                let result = plane(person.results?.first?.pixelBuffer,side,side)
                if result.count == side*side {
                    people.reserveCapacity(w*h)
                    for y in 0..<h {
                        let offset = (y+top)*side + left
                        people.append(contentsOf: result[offset..<(offset+w)])
                    }
                    let bodies = VNDetectHumanRectanglesRequest()
                    bodies.upperBodyOnly = true
                    let faces = VNDetectFaceRectanglesRequest()
                    var boxes: [Float] = []
                    func add(_ rect: CGRect, _ kind: Float, _ confidence: Float) {
                        guard confidence.isFinite, confidence > 0, !rect.isEmpty else { return }
                        let x = (Float(rect.minX)*Float(side)-Float(left))/Float(w)
                        let y = (Float(1-rect.maxY)*Float(side)-Float(top))/Float(h)
                        boxes.append(contentsOf: [x,y,Float(rect.width)*Float(side)/Float(w),
                                                  Float(rect.height)*Float(side)/Float(h),kind,confidence])
                    }
                    // Do not infer identity from the area of the mask. A failed
                    // detector may leave no identity evidence, never a positive.
                    if people.contains(where: { $0 >= 0.5 }) {
                        try? handler.perform([bodies,faces])
                        for body in bodies.results ?? [] { add(body.boundingBox,1,body.confidence) }
                        for face in faces.results ?? [] { add(face.boundingBox,2,face.confidence) }
                    }
                    if let stats = verifiedSilhouette(&people, width: w, height: h, detections: boxes) {
                        identity = [
                            "status": stats[2] == 0 ? "no_component" :
                                (bodies.results == nil && faces.results == nil ? "detectors_unavailable" : "checked"),
                            "humanBoxes": bodies.results?.count ?? 0, "faceBoxes": faces.results?.count ?? 0,
                            "rawCoverage": stats[0], "verifiedCoverage": stats[1], "components": stats[2],
                            "confirmed": stats[3], "faceSupported": stats[4]
                        ]
                        if stats[1] <= Float(1)/96 { people = [] }
                    } else { people = [] }
                }
            }
        }
        // Bounds locate the print crop and focus metering. Retain the
        // measured alpha at supported silhouette boundaries for rendering.
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for i in people.indices where people[i] >= 0.5 {
            x0 = min(x0,i%w)
            x1 = max(x1,i%w)
            y0 = min(y0,i/w)
            y1 = max(y1,i/w)
        }
        if x1 >= x0, y1 >= y0 {
            let box = CGRect(x: CGFloat(x0)/CGFloat(w), y: CGFloat(y0)/CGFloat(h),
                             width: CGFloat(x1-x0+1)/CGFloat(w), height: CGFloat(y1-y0+1)/CGFloat(h))
            return Observation(focus: box, person: people, attention: pixels,
                               source: "Vision.verifiedSilhouette", identity: identity)
        }
        let strongest = salience?.salientObjects?.max { $0.confidence < $1.confidence }
        var box: CGRect?
        if let b = strongest?.boundingBox.intersection(CGRect(x:0,y:0,width:1,height:1)), !b.isEmpty {
            box = CGRect(x:b.minX,y:1-b.maxY,width:b.width,height:b.height)
        }
        return Observation(focus: box, person: [], attention: pixels,
                           source: box == nil ? "absent" : "Vision.attention", identity: identity)
    }

    private static func sceneEvidence(_ values: [Float], _ observation: Observation) -> Record {
        let fields = """
        keyX keyY keyA keyB ambientL ambientA ambientB warmX warmY coolX coolY focusX focusY focusL
        emitterL emitterEdge shadowEdge blackFloor whiteCeiling partialHighlight reliefEdge competingLight
        keyEdge shadeMass subject key emitter relief ambient lightEnergy warmMagnitude coolMagnitude
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return ["identity": observation.identity, "photometry": Dictionary(uniqueKeysWithValues: zip(fields,values))]
    }

    private static func zones(_ tile: Tile, _ bytes: [UInt8]?, _ atlas: [Float]) throws -> [Float] {
        var z = [Float](repeating: 0, count: 40)
        let w = Int32(tile.rect.width), h = Int32(tile.rect.height)
        let ok: Int32
        if let bytes {
            guard bytes.count == tile.bytes.count else { throw fail("分区输入不一致") }
            ok = odd_zones(tile.bytes, bytes, w, h, atlas, &z)
        } else {
            ok = odd_zones(tile.bytes, nil, w, h, atlas, &z)
        }
        guard ok == 1 && z.allSatisfy({ $0.isFinite }) else { throw fail("区域测量无效") }
        return z
    }

    // PT024-BRIEF is frozen before opening the catalog. The independent
    // pixel observer below cannot take an Intent, a style or an ID.
    private struct Intent {
        let a, box, atlas, baseline, goal, desired, scene: [Float]
        func residual(_ v: [Float], _ current: [Float]) throws -> [Float] {
            var values = [Float](repeating: 0, count: 9)
            guard odd_review(a,v,goal,baseline,desired,current,&values) == 1
            else { throw ODDEngine.fail("模板匹配数据无效") }
            return values
        }
    }

    static func independentReview(_ src: [Float], _ image: [UInt8]?, width: Int, height: Int) throws -> [Float] {
        guard width > 0, height > 0, width <= 4194304 / height,
              src.count == 4 * width * height, image == nil || image?.count == src.count
        else { throw fail("审片输入尺寸不符") }
        var v = [Float](repeating: 0, count: 9)
        let ok: Int32
        if let image {
            ok = odd_blind(src, image, Int32(width), Int32(height), &v)
        } else {
            ok = odd_blind(src, nil, Int32(width), Int32(height), &v)
        }
        guard ok == 1 else { throw fail("像素审片结果无效") }
        return v
    }
    private static func inspect(_ tile: Tile, _ image: [UInt8]?) throws -> [Float] {
        try independentReview(tile.bytes,image,width:Int(tile.rect.width),height:Int(tile.rect.height))
    }

    private static func intent(_ tile: Tile, _ observation: Observation, _ box: [Float]) throws -> Intent {
        let a = try measure(tile,nil,box)
        var atlas = [Float](repeating: 0, count: atlasCount)
        let ok = observation.person.withUnsafeBufferPointer { person in
            observation.attention.withUnsafeBufferPointer { attention in
                odd_field(tile.bytes,Int32(tile.rect.width),Int32(tile.rect.height),box,
                          person.isEmpty ? nil : person.baseAddress,
                          attention.isEmpty ? nil : attention.baseAddress, &atlas)
            }
        }
        guard ok == 1, atlas.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 255 && $0.rounded() == $0 })
        else { throw fail("分区图无效") }
        let baseline = try zones(tile,nil,atlas)
        var goal = [Float](repeating: 0, count: 12)
        var desired = [Float](repeating: 0, count: 40)
        var scene = [Float](repeating: 0, count: 32)
        guard odd_scene(tile.bytes,Int32(tile.rect.width),Int32(tile.rect.height),atlas,&scene) == 1,
              odd_brief(a,baseline,scene,&goal,&desired) == 1, goal.allSatisfy({ $0.isFinite }),
              desired.allSatisfy({ $0.isFinite }) else { throw fail("摄影意图求解无效") }
        return Intent(a:a,box:box,atlas:atlas,baseline:baseline,goal:goal,desired:desired,scene:scene)
    }

    private struct Print {
        let choice: Choice
        let meter, loss, regions, residual, joint: [Float]
        var record: Record {
            ["kind": choice.kind, "parameters": choice.controls, "measurement": meter,
             "regions": regions, "assessment": loss, "fit": residual, "joint": joint]
        }
        func asKind(_ label: String) -> Print {
            let renamed = Choice(style: choice.style, kind: label, controls: choice.controls, atlas: choice.atlas)
            return Print(choice:renamed,meter:meter,loss:loss,regions:regions,residual:residual,joint:joint)
        }
    }
    private struct Match {
        let style: Style
        let goal: [Float]
        let candidates: [Print]
        let directions: [Print]
        let branch: Int
        var order: Float {
            candidates.prefix(3).filter { $0.loss[7] == 0 }.map { $0.residual[8] }.min() ?? .infinity
        }
        var record: Record {
            ["template": style.key, "goal": goal, "prints": candidates.map { $0.record },
             "directions": directions.map { $0.record }, "directionSelected": branch]
        }
    }
    // A common additive correction at the three inner knots can
    // cross either endpoint. Compose the measured centre transfer with
    // the previous curve. Map black and white to themselves, allow the
    // requested centre anywhere in L*, and never invert a segment.
    static func refitTone(_ offsets: [Float], measured: Float, desired: Float) -> [Float] {
        guard measured > 0, measured < 100 else { return offsets }
        let aim = min(max(desired, 0), 100)
        let knots: [Float] = [15,50,85]
        return zip(knots, offsets).map { knot, offset in
            let x = knot + offset
            let y = x <= measured
                ? x * aim / measured
                : 100 - (100 - x) * (100 - aim) / (100 - measured)
            return y - knot
        }
    }
    private static func match(_ style: Style, tile: Tile, intent: Intent) throws -> Match {
        func proof(_ label: String, _ p: [Float], _ values: [Float]) throws -> (Print,[UInt8]) {
            let choice = Choice(style:style,kind:label,controls:p,atlas:intent.atlas)
            let bytes = try tile.printPixels(choice)
            let v = try measure(tile,bytes,intent.box)
            let z = try zones(tile,bytes,intent.atlas)
            let item = try Print(choice:choice,meter:v,loss:inspect(tile,bytes),regions:z,
                                 residual:intent.residual(v,z),joint:values)
            return (item,bytes)
        }
        let empty = [Float](repeating:0,count:96)
        let (direct,stock) = try proof("C",empty,[])
        func trial(_ branch: Int, _ previous: [UInt8], _ prior: [Float], _ label: String) throws -> (Print,[UInt8]) {
            try ODDSessions.check()
            var p = empty, diag = [Float](repeating:0,count:64)
            let ok = odd_joint(Int32(style.id),style.table,Int32(style.table.count),Int32(branch),
                               tile.bytes,stock,previous,Int32(tile.rect.width),Int32(tile.rect.height),
                               intent.atlas,intent.a,intent.baseline,intent.goal,intent.desired,prior,&p,&diag)
            guard ok == 1 else { throw InvalidTrial(kind:label) }
            return try proof(label,p,diag)
        }
        var start = empty
        start.replaceSubrange(8..<12,with:intent.box)
        let first = try trial(0,stock,start,"D0")
        let second = try trial(1,stock,start,"D1")
        let x = first.0, y = second.0
        let index = (x.loss[7] == 0) != (y.loss[7] == 0)
            ? (x.loss[7] == 0 ? 0 : 1) : (x.residual[8] <= y.residual[8] ? 0 : 1)
        let branches = [x,y]
        let d = branches[index].asKind("D")
        let e = try trial(2,index == 0 ? first.1 : second.1,d.choice.controls,"E").0
        let alt = branches[1-index].asKind("D-alt")
        return Match(style:style,goal:intent.goal,candidates:[direct,d,e,alt],directions:branches,branch:index)
    }
    private static func maskPNG(_ bytes: Data, w: Int, h: Int) throws -> Data {
        let out = NSMutableData()
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
        else { throw fail("蒙版生成失败") }
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw fail("蒙版编码失败") }
        return out as Data
    }

    // Probe the same kernel at decision resolution. State this scale in the ZIP.
    private static func probe(_ tile: Tile, _ choice: Choice, labels: [String],
                              masks: inout [String: Data]?) throws -> Record {
        let w = Int(tile.rect.width), h = Int(tile.rect.height)
        var rows = [Float](repeating: 0, count: 480)
        var planes = [UInt8](repeating: 0, count: w*h*40)
        var pixels = [UInt8](repeating: 0, count: w*h*4)
        let style = choice.style
        var labels = labels
        if choice.controls[58] == 1, labels.count > 2 { labels.swapAt(1,2) }
        if choice.controls.count == 96, choice.controls[95] == 1, labels.count >= 7 {
            let detail = labels.remove(at: labels.count - 7)
            labels.insert(detail, at: labels.count - 1)
        }
        let kernel = choice.kernel
        guard choice.controls.count == 96, choice.atlas.count == atlasCount,
              odd_trace(Int32(style.id), style.table, Int32(style.table.count), kernel, Int32(kernel.count),
                        tile.bytes, &pixels, Int32(w), Int32(h), 0, 0, Int32(w), Int32(h), &rows, &planes) == 1,
              labels.count == Int(rows[0]), labels.count < 40 else { throw fail("执行顺序与模板不符") }
        var stages: [Record] = []
        for (i, label) in labels.enumerated() {
            let values = Array(rows[((i+1)*12)..<((i+2)*12)])
            var stage: Record = ["operator": label, "values": values]
            if values[11] != 0 {
                let path = "masks/\(choice.kind)-\(i).png"
                let plane = Data(planes[(i*w*h)..<((i+1)*w*h)])
                stage["mask"] = path
                stage["maskRawSHA256"] = digest(plane)
                if masks != nil { masks?[path] = try maskPNG(plane, w: w, h: h) }
            }
            stages.append(stage)
        }
        return ["stages": stages, "previewRGBASHA256": digest(Data(pixels))]
    }

    private static let plates26 = ["Carbon","Ochre","Prism","Copper"]

    // PT026-AREA. The guide and the final print share the same primary frame,
    // EXIF transform, colour conversion and tile reader. No embedded preview.
    private static func guide26(_ image: Frame, block: Int = 512) throws -> (pixels: [Float], w: Int, h: Int) {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        let scale = min(1,448.0 / Double(max(w,h)))
        let tw = max(1,Int((scale*Double(w)).rounded(.toNearestOrEven)))
        let th = max(1,Int((scale*Double(h)).rounded(.toNearestOrEven)))
        var sums = [Double](repeating: 0, count: tw*th*4)
        try image.decode()
        ODDSessions.mark("pt26_area", ["analysis":"\(tw)x\(th)"])
        for y in stride(from: 0, to: h, by: block) {
            for x in stride(from: 0, to: w, by: block) {
                try ODDSessions.check()
                try autoreleasepool {
                    let dx = min(block,w-x), dy = min(block,h-y)
                    let tile = try image.tile(CGRect(x:x,y:y,width:dx,height:dy))
                    guard pt26_area(tile.bytes, Int32(dx), Int32(dy), Int32(x), Int32(y),
                                    Int32(w), Int32(h), &sums, Int32(tw), Int32(th)) == 1 else {
                        throw fail("不支持含透明像素或无效颜色的图像")
                    }
                }
            }
        }
        let area = Double(w*h)
        return (sums.map { Float($0/area) }, tw, th)
    }

    static func plan26(_ pixels: [Float], width: Int, height: Int) throws -> [Float] {
        var plan = [Float](repeating: 0, count: Int(PT26_COUNT))
        guard (1...448).contains(width), (1...448).contains(height), pixels.count == width*height*4,
              pt26_plan(pixels,Int32(width),Int32(height),&plan,Int32(PT26_COUNT)) == 1,
              plan.allSatisfy({ $0.isFinite }), plan[1] == 4, (0...3).contains(plan[0]) else {
            throw fail("无法从原图计算 PT026 底墨与光色参数")
        }
        return plan
    }

    private static func choice26(_ plan: [Float], direct: Bool = false) throws -> Choice {
        guard plan.count == Int(PT26_COUNT), plan.allSatisfy({ $0.isFinite }),
              (0...3).contains(plan[0]), plan[0].rounded() == plan[0] else {
            throw fail("无效的 PT026 参数")
        }
        var controls = plan
        if direct { controls[1] = 0 }
        let plate = Int(controls[0])
        let style = Style(id: plate, key: plates26[plate].lowercased(), title: plates26[plate],
                          table: [], signature: "PT026.1", edition: .adaptive26)
        return Choice(style:style, kind:direct ? "C" : "D", controls:controls)
    }

    static func render26(original: Data) throws -> ODDResult {
        let start = ProcessInfo.processInfo.systemUptime
        func ms() -> Int { Int(1000*(ProcessInfo.processInfo.systemUptime-start)) }
        let image = try Frame(original)
        let guide = try guide26(image)
        let setup = ms()
        try ODDSessions.check()
        ODDSessions.mark("pt26_plan")
        let plan = try plan26(guide.pixels,width:guide.w,height:guide.h)
        let choice = try choice26(plan)
        let proof = try choice26(plan,direct:true)
        let setupAndPlan = ms()
        try ODDSessions.check()
        let jpeg = try fullJPEG(image,choice)
        let done = ms()
        let hash = digest(jpeg)
        let doc: Record = [
            "engine":"PT026.1", "sourceSHA256":digest(original), "finalSHA256":hash,
            "template":choice.style.key, "final":"D", "state":"rendered",
            "replay":["C":proof.controls, "D":plan], "analysis":[guide.w,guide.h],
            "input":"area mean extended sRGB from oriented source tiles",
            "output":"Lab D65 via PT025 MAP-02 to SDR sRGB, JPEG 0.98, upright",
            "halo":choice.halo(image.extent.size),
            "ms":["decodeAndArea":setup,"plan":setupAndPlan-setup,"printAndEncode":done-setupAndPlan]
        ]
        let trace = ["PT026_INTERNAL_ODD", choice.name, "A → \(guide.w)×\(guide.h) → ODD → 原尺寸",
                     "解码与采样 \(setup) ms · 求解 \(setupAndPlan-setup) ms · 渲染与编码 \(done-setupAndPlan) ms",
                     "成片 SHA256 " + hash].joined(separator:"\n")
        ODDSessions.mark("selected", ["template":choice.style.key,"selected":choice.kind,"engine":"PT026.1"])
        return ODDResult(jpeg:jpeg, name:choice.name, trace:trace,
                         record:try JSONSerialization.data(withJSONObject:doc,options:[.sortedKeys]))
    }

#if DEBUG
    static func verification26(_ pixels: [Float], w: Int, h: Int, plan: [Float]) throws -> [UInt8] {
        let choice = try choice26(plan)
        return try choice.style.apply(pixels,width:w,height:h,x:0,y:0,canvas:CGSize(width:w,height:h),
                                      parameters:choice.controls)
    }

    static func verification26(_ bytes: Data, plan: [Float], block: Int, paired: Bool) throws -> Data {
        let frame = try Frame(bytes)
        return try printArea(frame,frame.extent,choice26(plan),block:block,paired:paired).data
    }

    static func verificationGuide26(_ bytes: Data, block: Int) throws -> (pixels: [Float], w: Int, h: Int) {
        try guide26(Frame(bytes),block:block)
    }
#endif

    static func replay(original: Data, record: Data, directory: URL? = nil) throws -> [String: Data] {
        guard let root = try JSONSerialization.jsonObject(with: record) as? Record,
              root["sourceSHA256"] as? String == digest(original) else { throw fail("重放原图不一致") }
        if root["engine"] as? String == "PT026.1" {
            let frame = try Frame(original)
            let guide = try guide26(frame)
            let plan = try plan26(guide.pixels,width:guide.w,height:guide.h)
            let choices = try [choice26(plan,direct:true),choice26(plan)]
            guard let recipes = root["replay"] as? [String: [NSNumber]],
                  root["template"] as? String == choices[1].style.key, root["final"] as? String == "D" else {
                throw fail("PT026 模板记录缺失")
            }
            var result: [String: Data] = [:]
            for choice in choices {
                guard recipes[choice.kind]?.map({ $0.floatValue }) == choice.controls else {
                    throw fail("PT026 重放参数与原图求解结果不符")
                }
                let name = choice.kind + ".jpg"
                result[name] = try autoreleasepool {
                    try fullJPEG(frame, choice, output:directory?.appendingPathComponent(name))
                }
            }
            return result
        }
        let catalog = try resource("catalog")
        guard ["PT023.1","PT024.1"].contains(root["engine"] as? String ?? ""),
              let atlas64 = root["regionAtlasPixels"] as? String,
              let atlasData = Data(base64Encoded: atlas64), atlasData.count == atlasCount,
              root["regionAtlasSHA256"] as? String == digest(atlasData),
              root["catalogSHA256"] as? String == digest(catalog),
              let key = root["template"] as? String,
              let style = try styles().first(where: { $0.key == key }),
              let controls = root["replay"] as? [String: [NSNumber]],
              let labels = root["sequence"] as? [String],
              let probes = root["probes"] as? [String: Record]
        else { throw fail("重放来源不一致") }
        let image = try Frame(original)
        let preview = try image.thumbnail()
        let tile = try Tile(preview, preview.extent)
        var masks: [String: Data]? = [:]
        var files: [String: Data] = [:]
        let atlas = atlasData.map { Float($0) }
        for k in ["C", "D", "E", "D-alt"] {
            guard let parameters = controls[k]?.map({ $0.floatValue }), parameters.count == 96 else {
                throw fail("候选配方缺失")
            }
            let choice = Choice(style: style, kind: k, controls: parameters, atlas: atlas)
            let check = try probe(tile, choice, labels: labels, masks: &masks)
            guard check["previewRGBASHA256"] as? String == probes[k]?["previewRGBASHA256"] as? String
            else { throw fail("重放与快门预览不一致") }
            let name = k + ".jpg"
            files[name] = try autoreleasepool { try fullJPEG(image, choice, output: directory?.appendingPathComponent(name)) }
        }
        for (key, data) in masks ?? [:] { files[key] = data }
        return files
    }

    private struct Review {
        let item: Print
    }
    // PT024-BLIND. Same five ordinal, blind comparisons as the workstation.
    // No stage names, iteration bonus or unclipped-area bonus. Record Vision
    // separately until it can be calibrated against independent human choices.
    static func compareProofs(_ losses: [[Float]]) -> (rank: [Int], wins: [Int]) {
        let axes = [0,1,2,5,6]
        let metrics = losses.map { row in axes.map { row[$0] } }
        var wins = [Int](repeating: 0, count: metrics.count)
        for i in metrics.indices {
            var seen = Set<[Float]>()
            for j in metrics.indices where j != i && seen.insert(metrics[j]).inserted {
                var votes = 0
                for k in axes.indices {
                    if metrics[i][k] < metrics[j][k] { votes += 1 }
                    if metrics[i][k] > metrics[j][k] { votes -= 1 }
                }
                wins[i] += votes.signum()
            }
        }
        let rank = metrics.indices.sorted { i, j in
            if wins[i] != wins[j] { return wins[i] > wins[j] }
            let x = metrics[i].reduce(0,+), y = metrics[j].reduce(0,+)
            if x != y { return x < y }
            return metrics[i].lexicographicallyPrecedes(metrics[j])
        }
        return (rank,wins)
    }
    // A small fitting residual cannot excuse losing the direct comparison.
    // A never becomes the finished print. Recheck the encoded result too.
    private static func basis(_ loss: [Float], over source: [Float]) -> String? {
        let axes = [0,1,2,5,6]
        let win = axes.filter { loss[$0] < source[$0] }.count
        let lost = axes.filter { loss[$0] > source[$0] }.count
        if win > lost { return "axis_majority" }

        return nil
    }
    static func improves(_ loss: [Float], over source: [Float]) -> Bool {
        loss[7] == 0 && basis(loss,over:source) != nil
    }

    private static func opinions(_ choice: Choice, tile: Tile, crop: Raster) throws -> [Float] {
        let rendered = try Raster(w: Int(tile.rect.width), h: Int(tile.rect.height), data: Data(tile.printPixels(choice)))
        return [ODDVision.aesthetics(try rendered.cgImage()), ODDVision.aesthetics(try crop.cgImage())].compactMap { $0 }
    }

    func render(original: Data) throws -> ODDResult {
        let start = ProcessInfo.processInfo.systemUptime
        func ms() -> Int { Int((ProcessInfo.processInfo.systemUptime-start)*1000) }
        var memory: [Record] = []
        func sample(_ stage: String) {
            if let bytes = PhotoProcessingPipeline.memoryFootprint() {
                memory.append(["stage": stage, "footprintBytes": bytes, "ms": ms()])
            }
        }
        sample("start")
        let image = try Frame(original)
        ODDSessions.mark("thumbnail")
        let preview = try image.thumbnail()
        let tile = try Tile(preview, preview.extent)
        guard let view = Self.context.createCGImage(preview, from: preview.extent, format: .RGBA8, colorSpace: Self.space)
        else { throw Self.fail("预览解码失败") }
        ODDSessions.mark("vision", ["view": "\(view.width)x\(view.height)"])
        let observation = autoreleasepool { Self.observe(view) }
        let focus = observation.focus
        let empty = [Float](repeating: 0, count: 4)
        let box: [Float] = focus.map { [Float($0.minX), Float($0.minY), Float($0.width), Float($0.height)] } ?? empty
        let size = image.extent.size
        let side = min(256, size.width, size.height)
        let x = min(max(0,(focus?.midX ?? 0.5)*size.width-side/2),size.width-side)
        let y = min(max(0,(focus?.midY ?? 0.5)*size.height-side/2),size.height-side)
        let roi = CGRect(x: floor(x), y: floor(y), width: side, height: side)
        let areas = [roi] + Self.sites(tile, canvas: size, excluding: roi)
        let patches = try areas.map { area in try autoreleasepool { try image.tile(area) } }
        let originals = try patches.map { try Self.measure($0,nil,empty) }
        let intent = try Self.intent(tile, observation, box)
        let a = intent.a
        let sourceReview = try Self.inspect(tile,nil)
        let atlas = Data(intent.atlas.map { UInt8($0) })
        let catalog = try Self.resource("catalog")
        guard let recipes = try JSONSerialization.jsonObject(with: catalog) as? [Record],
              let keys = try JSONSerialization.jsonObject(with: Self.resource("controls")) as? Record,
              keys["version"] as? String == "PT024.1",
              (keys["parameters"] as? [String])?.count == 96,
              let steps = keys["stages"] as? [[String]], steps.count == 12, recipes.count == 12
        else { throw Self.fail("模板执行合同损坏") }
        var log = ["PT024 · 先观察光色与主体 · C 直出 · D 分区双向试印 · E 从 A 重算",
                   "原生纹理选区 \(areas) · Vision \(String(describing: focus))"]
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
        log.append("PT024_INTERNAL_ODD")
#endif
        var doc: Record = [
            "engine": "PT024.1", "rules": ["PT024-IDENTITY","PT024-BRIEF","PT024-JOINT","PT024-BLIND"],
            "regionAtlasPixels": atlas.base64EncodedString(), "regionAtlasSHA256": Self.digest(atlas),
            "originalReview": sourceReview, "goal": intent.goal, "humanReview": "pending",
            "regionSource": intent.baseline, "regionTarget": intent.desired,
            "hasPersonPlane": !observation.person.isEmpty,
            "sceneEvidence": Self.sceneEvidence(intent.scene,observation),
            "usesAttentionMap": !observation.attention.isEmpty,
            "sourceSHA256": Self.digest(original), "input": "upright A only",
            "domain": "extended encoded sRGB / D65 Lab, linear EV, sRGB JPEG",
            "size": [Int(size.width), Int(size.height)], "previewSize": [view.width,view.height],
            "catalogSHA256": Self.digest(catalog), "contract": keys, "templates": recipes,
            "focus": box, "focusType": observation.source,
            "scene": ODDVision.scene(view), "sourceMeasurement": a,
            "nativeAreas": areas.map { [$0.minX, $0.minY, $0.width, $0.height] },
            "nativeOriginals": originals
        ]
        sample("analysis")
        ODDSessions.mark("template_search", ["templates": "12", "previewPrints": "48", "retainFullCandidates": "0"])
        var matches: [Match] = []
        var invalidTrials: [Record] = []
        for style in try Self.styles().shuffled() {
            do {
                matches.append(try autoreleasepool { try Self.match(style, tile: tile, intent: intent) })
            } catch let error as InvalidTrial {
                invalidTrials.append(["template":style.key, "trial":error.kind, "reason":"nonfinite_controls"])
            }
        }
        doc["invalidTrials"] = invalidTrials
        matches.sort { $0.order == $1.order ? $0.style.key < $1.style.key : $0.order < $1.order }
        doc["matching"] = matches.map { $0.record }
        sample("template_search")
        ODDSessions.mark("native_review", ["patches": String(areas.count)])
        var attempts: [Record] = []
        func record() throws -> Data {
            doc["elapsedMS"] = ms()
            doc["memorySamples"] = memory
            doc["review"] = attempts
            return try JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        // Exhaust the alternative template pools. No target-fitting
        // consolation vote if A or all reprints fail the independent review.
        for match in matches {
            let i = match.style.id
            guard match.candidates.prefix(3).contains(where: { $0.loss[7] == 0 && Self.improves($0.loss, over:sourceReview) }) else {
                attempts.append(["retry": match.style.key, "reason": "no_preview_improvement_over_A"])
                continue
            }
            var reviews: [Review] = []
            for print in match.candidates.prefix(3).shuffled() {
                let choice = print.choice
                var report: Record = ["name": choice.name, "ms": ms(), "previewFaultBits": Int(print.loss[7])]
                guard print.loss[7] == 0 else {
                    report["reject"] = "preview"
                    attempts.append(report)
                    continue
                }
                report["comparisonToA"] = Self.basis(print.loss, over:sourceReview) ?? "no_shown_improvement"
                var native: [[Float]] = []
                var central: Raster?
                var destroyed = false
                var damage: Float = 0
                for j in areas.indices {
                    let crop = try Self.printArea(image, areas[j], choice)
                    if j == 0 { central = crop }
                    let v = try Self.measure(patches[j], Array(crop.data), empty)
                    native.append(v)
                    if originals[j][8] > 0 {
                        damage += v[23]+v[24]+v[25]
                        if v[23]+v[24] > 0.5 || v[26] > 0.5 || (v[8] == 0 && v[30] > 0) { destroyed = true }
                    }
                }
                report["nativeMeasurements"] = native
                log.append("1:1 \(choice.name) · \(native.count) 个位置 · 端点与色块 \(damage)")
                guard !destroyed, let crop = central else {
                    report["reject"] = "native_texture_collapse"
                    attempts.append(report)
                    continue
                }
                let opinion = try autoreleasepool { try Self.opinions(choice, tile: tile, crop: crop) }
                report["nativeDetailLoss"] = damage/Float(areas.count)
                report["vision"] = opinion
                attempts.append(report)
                reviews.append(Review(item: print))
            }
            var pool = reviews.map { $0.item.loss }
            let originalIndex = pool.count
            pool.append(sourceReview)
            let codes = reviews.map { $0.item.choice.kind } + ["A"]
            let shuffled = Array(pool.indices.shuffled())
            let forward = Self.compareProofs(shuffled.map { pool[$0] })
            let reverse = Self.compareProofs(shuffled.reversed().map { pool[$0] })
            let ranked = forward.rank.map { shuffled[$0] }
            let back = reverse.rank.map { shuffled[shuffled.count - 1 - $0] }
            let names = ranked.map { codes[$0] }
            let repeated = back.map { codes[$0] }
            attempts.append(["template":match.style.key, "blindOrder":shuffled.map { codes[$0] },
                             "wins":forward.wins, "reverseWins": reverse.wins,
                             "order":names, "reverseCheck": repeated,
                             "selection":"independent_pixel_axes_pending_human"])
            guard ranked.map({pool[$0]}) == back.map({pool[$0]}) else {
                attempts.append(["retry": match.style.key, "reason": "unstable_order"])
                continue
            }
            let order = ranked.prefix { $0 != originalIndex }.filter {
                $0 != originalIndex && Self.improves(pool[$0], over:sourceReview)
            }.map { reviews[$0] }
            guard !order.isEmpty else {
                attempts.append(["retry": match.style.key, "reason": "no_eligible_improvement_over_A"])
                continue
            }
            log.append("反序复核 \(repeated) · 端侧排序 \(names)")
            log.append("预览与审片 \(ms()) ms")
            sample("native_review")
            for review in order {
                let choice = review.item.choice
                let jpeg = try autoreleasepool { try Self.fullJPEG(image, choice) }
                sample("jpeg")
                ODDSessions.mark("verify_encoded")
                let decoded = try Frame(jpeg, log: false)
                guard decoded.extent.size == size else { throw Self.fail("成片尺寸不符") }
                let small = try decoded.thumbnail()
                guard small.extent.size == preview.extent.size else { throw Self.fail("成片缩略图尺寸不符") }
                let result = try Tile(small, small.extent)
                let actual = result.bytes.map { UInt8(clamping: Int(($0*255).rounded())) }
                let values = try Self.measure(tile, actual, box)
                let regions = try Self.zones(tile, actual, intent.atlas)
                let assessment = try Self.inspect(tile,actual)
                let hash = Self.digest(jpeg)
                var decision: Record = [
                    "fullJPEG": choice.name, "ms": ms(), "sha256": hash,
                    "decoded": values, "regions": regions, "assessment": assessment
                ]
                if assessment[7] != 0 {
                    decision["reject"] = "full_jpeg"
                    attempts.append(decision)
                    continue
                }
                if !Self.improves(assessment, over:sourceReview) {
                    decision["reject"] = "encoded_no_improvement_over_A"
                    attempts.append(decision)
                    continue
                }
                decision["comparisonToA"] = Self.basis(assessment, over:sourceReview)
                decision["decision"] = "accepted_after_native_and_JPEG_review"
                attempts.append(decision)
                var probes: [String: Record] = [:], controls: [String: [Float]] = [:]
                var discard: [String: Data]?
                for print in match.candidates {
                    let c = print.choice
                    controls[c.kind] = c.controls
                    probes[c.kind] = try Self.probe(tile, c, labels: steps[i], masks: &discard)
                }
                doc["solvePass"] = "PT024-SOLVE"
                doc["template"] = match.style.key
                doc["templateRecipe"] = recipes[i]
                doc["sequence"] = steps[i] // base order, actual order per print in probes
                doc["directionSelected"] = match.branch
                doc["goal"] = match.goal
                doc["replay"] = controls
                doc["probes"] = probes
                doc["final"] = choice.kind
                doc["finalSHA256"] = hash
                log.append("选用 \(choice.name) · LUT SHA256 \(choice.style.signature)")
                log.append("Film simulations from GlassMeter by Glass Works (glass-works.ai) · CC BY 4.0 · 33³ Float32")
                log.append("https://github.com/TrondW/glassmeter-film-looks · https://creativecommons.org/licenses/by/4.0/")
                log.append("成片 SHA256 " + hash)
                ODDSessions.mark("selected", ["template": choice.style.key, "selected": choice.kind])
                sample("accepted")
                return ODDResult(jpeg: jpeg, name: choice.name, trace: log.joined(separator: "\n"), record: try record())
            }
        }
        doc["state"] = "rejected"
        sample("rejected")
        throw ODDRejection(record: try record())
    }
}
#endif
