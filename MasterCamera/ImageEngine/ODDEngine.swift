#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
import Foundation
import CoreGraphics
import CoreImage
import Darwin
import os
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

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
    private static func scratch(block: Int, halo: Int, width: Int, height: Int) -> Int {
        let side = block + 2*halo
        let pixelCount = min(side,width)*min(side,height)
        return pixelCount*(12+28+20+16+4+8) + min(block,height)*width*4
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

        func apply(_ rgba: [Float], width: Int, height: Int, x: Int, y: Int,
                   canvas: CGSize, parameters: [Float]) throws -> [UInt8] {
            guard rgba.count == width * height * 4 else { throw ODDEngine.fail("输入尺寸错误") }
            var pixels = [UInt8](repeating: 0, count: rgba.count)
            let ok = odd_print(Int32(id), table, Int32(table.count), parameters, Int32(parameters.count),
                               rgba, &pixels, Int32(width), Int32(height), Int32(x), Int32(y),
                               Int32(canvas.width), Int32(canvas.height))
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
        func printPixels(_ choice: Choice) throws -> [UInt8] {
            try choice.style.apply(bytes, width: Int(rect.width), height: Int(rect.height),
                                   x: Int(rect.minX), y: Int(rect.minY), canvas: canvas, parameters: choice.controls)
        }
    }
    private struct Choice {
        let style: Style
        let kind: String
        let controls: [Float]
        var name: String { style.title + " " + kind }
        var halo: Int { Int(odd_margin(Int32(style.id))) + (controls[12] == 0 ? 0 : 18) }
    }

    // Instrument the actual decoder and tile kernel, including halo and global mask coordinates.
    static func verificationPixels(_ bytes: Data, style: Style, controls: [Float], block: Int) throws -> Data {
        let frame = try Frame(bytes)
        let c = Choice(style: style, kind: "test", controls: controls)
        return try printArea(frame, frame.extent, c, block: block).data
    }
    static func clearCaches() { context.clearCaches() }

    // PT022-MEM. A single ImageIO decode. Crop *before* creating a CI image so
    // no full-frame GPU texture, including for panoramas, enters the context.
    private final class Frame {
        let source: CGImageSource
        let orientation: Int32
        let extent: CGRect
        let dimensions: CGSize
        let depth: Int
        var full: CGImage?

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
        func tile(_ upright: CGRect) throws -> Tile {
            try decode()
            let x = upright.minX, y = upright.minY, w = upright.width, h = upright.height
            let r = dimensions.width, b = dimensions.height
            let rect: CGRect
            switch orientation {
            case 2: rect = CGRect(x: r-x-w, y: y, width: w, height: h)
            case 3: rect = CGRect(x: r-x-w, y: b-y-h, width: w, height: h)
            case 4: rect = CGRect(x: x, y: b-y-h, width: w, height: h)
            case 5: rect = CGRect(x: y, y: x, width: h, height: w)
            case 6: rect = CGRect(x: y, y: b-x-w, width: h, height: w)
            case 7: rect = CGRect(x: r-y-h, y: b-x-w, width: h, height: w)
            case 8: rect = CGRect(x: r-y-h, y: x, width: h, height: w)
            default: rect = upright
            }
            guard let cg = full?.cropping(to: rect) else { throw ODDEngine.fail("无法读取原图区域") }
            let image = CIImage(cgImage: cg).oriented(forExifOrientation: orientation)
            let local = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            guard local.extent.size == upright.size else { throw ODDEngine.fail("分块旋转失败") }
            return try Tile(local, local.extent)
        }
    }

    // Reuse a single band, including at the bottom edge. Never write through a
    // sparse mmap (out-of-disk SIGBUS). Each write can fail with a normal error.
    private static func bands(_ image: Frame, _ region: CGRect, _ choice: Choice,
                              block: Int, consume: (Data) throws -> Void) throws {
        let w = Int(region.width), h = Int(region.height)
        let pad = CGFloat(choice.halo)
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
                        let tile = try image.tile(outer)
                        let pixels = try choice.style.apply(tile.bytes, width: Int(outer.width), height: Int(outer.height),
                            x: Int(outer.minX), y: Int(outer.minY), canvas: image.extent.size, parameters: choice.controls)
                        let left = Int(core.minX-outer.minX), top = Int(core.minY-outer.minY)
                        pixels.withUnsafeBytes { src in
                            for row in 0..<height {
                                let offset = ((top+row)*Int(outer.width)+left)*4
                                target.baseAddress!.advanced(by: (row*w+x)*4).copyMemory(
                                    from: src.baseAddress!.advanced(by: offset), byteCount: Int(core.width)*4)
                            }
                        }
                    }
                }
            }
            try autoreleasepool { try consume(band) }
        }
    }

    private static func printArea(_ image: Frame, _ region: CGRect, _ choice: Choice, block: Int = 512) throws -> Raster {
        var data = Data()
        try bands(image, region, choice, block: block) { data.append($0) }
        return Raster(w: Int(region.width), h: Int(region.height), data: data)
    }

    private static func fullJPEG(_ image: Frame, _ choice: Choice, output: URL? = nil) throws -> Data {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        let standard = scratch(block: 512,halo: choice.halo,width: w,height: h)
        let block = ODDSessions.constrained || w > 8192 || !canAllocate(standard) ? 256 : 512
        guard canAllocate(scratch(block: block,halo: choice.halo,width: w,height: h)) else {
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
        ODDSessions.mark("tiled_print", ["candidate": choice.kind, "block": "\(block)", "halo": "\(choice.halo)",
            "buffer": "\(w)x\(min(block,h))x4", "diskBytes": "\(w*h*4)"])
        try bands(image, image.extent, choice, block: block) { try handle.write(contentsOf: $0) }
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
    private struct Print {
        let choice: Choice
        let meter: [Float]
        let loss: [Float]
        var record: Record {
            ["kind": choice.kind, "parameters": choice.controls, "measurement": meter, "assessment": loss]
        }
    }
    private struct Match {
        let style: Style
        let goal: [Float]
        let candidates: [Print]
        let directions: [Print]
        let branch: Int
        var order: Float {
            candidates.filter { $0.loss[7] == 0 }.map { $0.loss[8] }.min() ?? .infinity
        }
        var record: Record {
            ["template": style.key, "goal": goal, "prints": candidates.map { $0.record },
             "directions": directions.map { $0.record }, "directionSelected": branch]
        }
    }

    // PT022-INTENT. Render both measured directions against the same A. D is
    // the eligible direction with smaller expression residual. E is a new
    // exposure of A using D measurements, never a re-edit of D's pixels.
    private static func match(_ style: Style, tile: Tile, a: [Float], box: [Float]) throws -> Match {
        let empty = [Float](repeating: 0, count: 64)
        let c = Choice(style: style, kind: "C", controls: empty)
        let base = try measure(tile, tile.printPixels(c), box)
        var goal = [Float](repeating: 0, count: 12)
        odd_target(a, base, &goal)
        let direct = Print(choice: c, meter: base, loss: assess(a, base, goal))
        func trial(_ direction: Int, _ previous: Print, _ label: String) throws -> Print {
            try ODDSessions.check()
            var prior = previous.choice.controls
            prior.replaceSubrange(8..<12, with: box)
            var next = empty
            odd_adapt(Int32(style.id), Int32(direction), a, base, previous.meter, goal, prior, &next)
            guard next.allSatisfy({ $0.isFinite }) else { throw InvalidTrial(kind: label) }
            let choice = Choice(style: style, kind: label, controls: next)
            let v = try measure(tile, tile.printPixels(choice), box)
            return Print(choice: choice, meter: v, loss: assess(a,v,goal))
        }
        let branches = try [trial(0, direct, "D0"), trial(1, direct, "D1")]
        let x = branches[0].loss, y = branches[1].loss
        let index = (x[7] == 0) != (y[7] == 0) ? (x[7] == 0 ? 0 : 1) : (x[8] <= y[8] ? 0 : 1)
        let selected = branches[index]
        let d = Print(choice: Choice(style: style, kind: "D", controls: selected.choice.controls),
                      meter: selected.meter, loss: selected.loss)
        let e = try trial(index, d, "E")
        let other = branches[1-index]
        let alt = Print(choice: Choice(style: style, kind: "D-alt", controls: other.choice.controls),
                        meter: other.meter, loss: other.loss)
        return Match(style: style, goal: goal, candidates: [direct,d,e,alt], directions: branches, branch: index)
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
        guard choice.controls.count == 64,
              odd_trace(Int32(style.id), style.table, Int32(style.table.count), choice.controls, 64,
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

    static func replay(original: Data, record: Data, directory: URL? = nil) throws -> [String: Data] {
        let catalog = try resource("catalog")
        guard let root = try JSONSerialization.jsonObject(with: record) as? Record,
              root["sourceSHA256"] as? String == digest(original),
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
        for k in ["C", "D", "E", "D-alt"] {
            guard let parameters = controls[k]?.map({ $0.floatValue }), parameters.count == 64 else {
                throw fail("候选配方缺失")
            }
            let choice = Choice(style: style, kind: k, controls: parameters)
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
        let crop: Raster
        let opinions: [Float]
        var residual: Float { item.loss[8] }
        // Prefer a lower measured residual. Vision contributes only among
        // technically eligible candidates, never rescues a detected technical fault.
        var order: Float {
            guard !opinions.isEmpty else { return residual }
            return residual - opinions.reduce(0,+)/Float(opinions.count)
        }
    }
    private static func rank(_ set: [Review]) -> [Review] {
        let complete = set.allSatisfy { $0.opinions.count == 2 }
        return set.sorted {
            let x = complete ? $0.order : $0.residual, y = complete ? $1.order : $1.residual
            return x == y ? $0.item.choice.name < $1.item.choice.name : x < y
        }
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
        let focus = ODDVision.focus(view)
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
        let a = try Self.measure(tile,nil,box)
        let catalog = try Self.resource("catalog")
        guard let recipes = try JSONSerialization.jsonObject(with: catalog) as? [Record],
              let keys = try JSONSerialization.jsonObject(with: Self.resource("controls")) as? Record,
              let steps = keys["stages"] as? [[String]], steps.count == 12, recipes.count == 12
        else { throw Self.fail("模板执行合同损坏") }
        var log = ["PT022 · C 直出 · D 分区双向试印 · E 从 A 重算",
                   "原生纹理选区 \(areas) · Vision \(String(describing: focus))"]
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
        log.append("PT022_INTERNAL_ODD")
#endif
        var doc: Record = [
            "engine": "PT022.1", "sourceSHA256": Self.digest(original), "input": "upright A only",
            "domain": "extended encoded sRGB / D65 Lab, linear EV, sRGB JPEG",
            "size": [Int(size.width), Int(size.height)], "previewSize": [view.width,view.height],
            "catalogSHA256": Self.digest(catalog), "contract": keys, "templates": recipes,
            "focus": box, "focusType": focus == nil ? "absent" : "Vision.saliency_soft_bounds",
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
                matches.append(try autoreleasepool { try Self.match(style, tile: tile, a: a, box: box) })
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
        for match in matches {
            let i = match.style.id
            var reviews: [Review] = []
            for print in match.candidates.shuffled() {
                let choice = print.choice
                var report: Record = ["name": choice.name, "ms": ms(), "previewFaultBits": Int(print.loss[7])]
                guard print.loss[7] == 0 else {
                    report["reject"] = "preview"
                    attempts.append(report)
                    continue
                }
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
                reviews.append(Review(item: print, crop: crop, opinions: opinion))
            }
            let order = Self.rank(reviews)
            guard let first = order.first else {
                attempts.append(["retry": match.style.key, "reason": "no_eligible_proof"])
                continue
            }
            let rerun: [Review] = try order.prefix(2).reversed().map { r in
                let next = try Self.opinions(r.item.choice, tile: tile, crop: r.crop)
                return Review(item: r.item, crop: r.crop, opinions: next)
            }
            let names = order.map { $0.item.choice.kind }
            let repeated = Self.rank(rerun).map { $0.item.choice.kind }
            attempts.append(["template": match.style.key, "order": names, "reverseCheck": repeated,
                             "visionRepeat": rerun.map { $0.opinions }])
            guard first.item.choice.kind == repeated.first else {
                attempts.append(["retry": match.style.key, "reason": "unstable_order"])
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
                let assessment = Self.assess(a, values, match.goal)
                let hash = Self.digest(jpeg)
                var decision: Record = [
                    "fullJPEG": choice.name, "ms": ms(), "sha256": hash,
                    "decoded": values, "assessment": assessment
                ]
                if assessment[7] != 0 {
                    decision["reject"] = "full_jpeg"
                    attempts.append(decision)
                    continue
                }
                decision["decision"] = "accepted_after_native_and_JPEG_review"
                attempts.append(decision)
                var probes: [String: Record] = [:], controls: [String: [Float]] = [:]
                var discard: [String: Data]?
                for print in match.candidates {
                    let c = print.choice
                    controls[c.kind] = c.controls
                    probes[c.kind] = try Self.probe(tile, c, labels: steps[i], masks: &discard)
                }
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
