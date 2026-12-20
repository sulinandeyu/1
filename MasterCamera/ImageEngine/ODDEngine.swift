#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
import Foundation
import CoreGraphics
import CoreImage
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

struct ODDResult {
    let jpeg: Data
    let name: String
    let trace: String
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
        func jpeg() throws -> Data {
            let data = NSMutableData()
            guard let dst = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw ODDEngine.fail("JPEG 编码器不可用") }
            let properties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: 0.98, kCGImagePropertyOrientation: 1
            ]
            CGImageDestinationAddImage(dst, try cgImage(), properties as CFDictionary)
            guard CGImageDestinationFinalize(dst) else { throw ODDEngine.fail("JPEG 编码失败") }
            return data as Data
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

    private static func printArea(_ image: CIImage, _ region: CGRect, _ choice: Choice) throws -> Raster {
        let w = Int(region.width), h = Int(region.height)
        var data = Data(count: w * h * 4)
        let pad = CGFloat(choice.halo)
        try data.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
            for y in stride(from: 0, to: h, by: 640) {
                for x in stride(from: 0, to: w, by: 640) {
                    try autoreleasepool {
                        let core = CGRect(x: Int(region.minX) + x, y: Int(region.minY) + y,
                                          width: min(640, w - x), height: min(640, h - y))
                        let outer = core.insetBy(dx: -pad, dy: -pad).intersection(image.extent)
                        let tile = try Tile(image, outer)
                        let pixels = try tile.printPixels(choice)
                        let left = Int(core.minX - outer.minX), top = Int(core.minY - outer.minY)
                        pixels.withUnsafeBytes { src in
                            for row in 0..<Int(core.height) {
                                let offset = ((top + row) * Int(outer.width) + left) * 4
                                let dst = ((y + row) * w + x) * 4
                                target.baseAddress!.advanced(by: dst).copyMemory(
                                    from: src.baseAddress!.advanced(by: offset), byteCount: Int(core.width) * 4)
                            }
                        }
                    }
                }
            }
        }
        return Raster(w: w, h: h, data: data)
    }

    // Measurements describe this print only. No comparison with A or skin class.
    private struct Meter {
        let toe: Float, mid: Float, hi: Float, shoulder: Float
        let a: Float, b: Float, density: Float, detail: Float, local: Float, offset: Float
        let lost: Float, blocked: Float, material: Float
        var usable: Bool { material.isFinite && material > 0 }
        var log: String {
            "Y15/50/85/98=\([toe, mid, hi, shoulder]) color=\([a,b,density]) texture=\(detail) subject=\(local) split=\(offset) endpoints=\([lost,blocked])"
        }
        init(_ frame: Raster, _ rect: CGRect?) {
            let w = frame.w, h = frame.h
            let n = Float(w*h)
            var hist = [Int](repeating: 0, count: 256)
            var light = [Float](repeating: 0, count: w*h)
            var red: Float = 0, yellow: Float = 0, chroma: Float = 0
            var sum: Float = 0, subject: Float = 0, inside: Float = 0
            var edge: Float = 0, flat: Float = 0, clipped: Float = 0, unique: Float = 0
            var top: Float = 0
            let roi = rect.map { CGRect(x: $0.minX * CGFloat(w), y: $0.minY * CGFloat(h),
                                        width: $0.width * CGFloat(w), height: $0.height * CGFloat(h)) }
            frame.data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for i in light.indices {
                    let r = Float(bytes[4*i]), g = Float(bytes[4*i+1]), b = Float(bytes[4*i+2])
                    let y = 0.2126*r + 0.7152*g + 0.0722*b
                    let bin = Int(y.rounded())
                    if hist[bin] == 0 { unique += 1 }
                    hist[bin] += 1
                    let l = y/2.55
                    light[i] = l
                    sum += l
                    let x = i%w, row = i/w
                    if row < h/2 { top += l }
                    if roi?.contains(CGPoint(x: x,y: row)) == true { subject += l; inside += 1 }
                    let mx = max(r,g,b), mn = min(r,g,b)
                    red += (r-g)/2.55
                    yellow += ((r+g)/2-b)/2.55
                    chroma += (mx-mn)/2.55
                    if mx == 255 { clipped += 1 }
                    if x>0 && row>0 {
                        let delta = abs(l-light[i-1]) + abs(l-light[i-w])
                        edge += delta
                        if delta == 0 && (mx == 255 || mn == 0) { flat += 1 }
                    }
                }
            }
            func quantile(_ p: Float) -> Float {
                var k = 0
                for (j,v) in hist.enumerated() {
                    k += v
                    if Float(k) >= n*p { return Float(j)/2.55 }
                }
                return 100
            }
            toe = quantile(0.15); mid = quantile(0.5); hi = quantile(0.85); shoulder = quantile(0.98)
            a = red/n; b = yellow/n; density = chroma/n; detail = edge/(2*n)
            local = inside > 0 && inside < n ? subject/inside - (sum-subject)/(n-inside) : 0
            offset = (2*top-sum)/n
            lost = clipped/n; blocked = flat/n
            material = unique > 1 ? detail * (1-blocked) : 0
        }
    }

    private struct Proof {
        let choice: Choice, meter: Meter, vision: Float?
        var log: String { "\(choice.name) \(choice.controls) \(meter.log) Vision=\(vision.map { String($0) } ?? "unavailable")" }
    }
    private static let zero = [Float](repeating: 0, count: 13)
    private static func alternatives(_ print: Proof, focus: CGRect?) -> [Choice] {
        let s = print.choice.style, m = print.meter
        let toe = m.mid-m.toe, reach = m.hi-m.mid
        let imbalance = reach-toe
        let shoulder = m.shoulder-m.hi
        let step = sqrt(max(reach,toe))/10
        var p = zero
        p[1] = toe * 0.25
        p[2] = imbalance/3
        p[3] = -log1p(m.lost*100) - shoulder*0.18
        p[4] = (reach - m.density) - log1p(m.lost*100)*8
        p[5] = -m.a * m.lost
        p[6] = -m.b * m.lost
        if let area = focus {
            p[7] = sqrt(abs(m.local)) * (m.local < 0 ? -1 : 1)
            p[8] = Float(area.minX); p[9] = Float(area.minY)
            p[10] = Float(area.width); p[11] = Float(area.height)
        }
        p[12] = (shoulder - m.detail) * 3
        var ink = zero, lift = zero
        ink[0] = step
        lift[0] = -step
        var light = p
        light[0] = imbalance/50
        light[1] = -m.offset
        light[2] = -imbalance/3
        light[3] = shoulder - log1p(m.lost*100)
        light[4] = m.density - reach
        light[7] = -p[7]
        light[12] = -p[12]
        return [Choice(style: s, kind: "加墨", controls: ink), Choice(style: s, kind: "减墨", controls: lift),
                Choice(style: s, kind: "分区", controls: p), Choice(style: s, kind: "重配", controls: light)]
    }

    // PT020-PROOF. Each candidate is inspected alone. Do not present a strip
    // to a model that might favour the first slot. Use the same evidence for all.
    // Locate real reflected texture and chromatic material on A. The same native
    // sites are used for every candidate. Never infer an object label from color.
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

    private struct Inspection {
        let proof: Proof, crop: Meter, cropVision: Float?
    }

    private static func rank(_ set: [Inspection]) -> [Inspection] {
        let haveVision = set.allSatisfy { $0.proof.vision != nil }
        let haveCrop = set.allSatisfy { $0.cropVision != nil }
        // Visual preference uses Vision when every candidate has a result.
        // On unsupported devices rank by retained detail and light separation.
        // The fallback has no learned taste. Neither path certifies aesthetics.
        func priority(_ item: Inspection) -> Float {
            let m = item.proof.meter
            if haveVision {
                let whole = item.proof.vision!
                return haveCrop ? (whole * 2 + item.cropVision!)/3 : whole
            }
            return log1p(item.crop.material) + log1p(m.material) + log1p(abs(m.local))
        }
        return set.sorted {
            let a = priority($0), b = priority($1)
            if a != b { return a > b }
            return $0.proof.choice.name < $1.proof.choice.name
        }
    }

    func render(original: Data) throws -> ODDResult {
        guard let source = CIImage(data: original, options: [.applyOrientationProperty: true]),
              source.extent.width > 0, source.extent.height > 0, !source.extent.isInfinite
        else { throw Self.fail("无法读取 A") }
        let image = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX,
                                                              y: -source.extent.minY))
        let scale = min(1, 224 / max(image.extent.width,image.extent.height))
        let preview = image.clampedToExtent().applyingFilter("CILanczosScaleTransform",
            parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        let w = max(1, Int(image.extent.width*scale)), h = max(1, Int(image.extent.height*scale))
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let small = preview.cropped(to: bounds)
        let tile = try Tile(small, bounds)
        guard let view = Self.context.createCGImage(small, from: bounds, format: .RGBA8, colorSpace: Self.space)
        else { throw Self.fail("预览解码失败") }
        let focus = ODDVision.focus(view)
        let size = image.extent.size
        let side = min(256, size.width, size.height)
        let x = min(max(0,(focus?.midX ?? 0.5)*size.width-side/2),size.width-side)
        let y = min(max(0,(focus?.midY ?? 0.5)*size.height-side/2),size.height-side)
        let roi = CGRect(x: floor(x), y: floor(y), width: side, height: side)
        let extra = Self.sites(tile, canvas: size, excluding: roi)
        let styles = try Self.styles()
        var trace: [String] = []
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
        trace.append("PT020_INTERNAL_ODD")
#endif
        trace.append("PT020-PRINT · D65 extended sRGB / Lab → sRGB JPEG · crop \(roi) · saliency \(String(describing: focus))")
        trace.append("顺序 inkΔ, L*15/50/85, C%, a*, b*, focus L*, xywh, band%")
        let begin = ProcessInfo.processInfo.systemUptime
        func proof(_ choice: Choice) throws -> Proof? {
            try autoreleasepool {
                let shot = Raster(w: w, h: h, data: Data(try tile.printPixels(choice)))
                let meter = Meter(shot,focus)
                guard meter.usable else {
                    trace.append("reject \(choice.name) · 无空间信号")
                    return nil
                }
                let item = Proof(choice: choice, meter: meter, vision: ODDVision.aesthetics(try shot.cgImage()))
                trace.append(item.log)
                return item
            }
        }
        let direct = try styles.shuffled().compactMap { try proof(Choice(style: $0, kind: "直出", controls: Self.zero)) }
        // Measure only actual sensor-scale structure at the inspection sites.
        // A completely flat original patch cannot support a loss diagnosis.
        let textured = try extra.filter { rect in
            let site = try Tile(image,rect)
            let p = site.bytes
            return stride(from: 4,to: p.count,by: 4).contains { i in
                let dr = abs(p[i]-p[i-4])
                let dg = abs(p[i+1]-p[i-3])
                let db = abs(p[i+2]-p[i-2])
                return dr + dg + db > Float(1)/255
            }
        }
        trace.append("原生纹理选区 \(textured)")
        var remaining = Self.rank(direct.map { Inspection(proof: $0, crop: $0.meter, cropVision: nil) })
        var final: Inspection?
        while !remaining.isEmpty {
            let picks = remaining.prefix(2).map { $0.proof }
            remaining.removeFirst(picks.count)
            var proofs = picks
            for base in picks {
                proofs.append(contentsOf: try Self.alternatives(base, focus: focus).compactMap { try proof($0) })
            }
            var native: [Inspection] = []
            var patches: [String: Raster] = [:]
            for item in proofs.shuffled() {
                try autoreleasepool {
                    for rect in textured {
                        let sample = try Self.printArea(image,rect,item.choice)
                        let material = Meter(sample,nil)
                        trace.append("材质 \(item.choice.name) \(rect.origin) \(material.log)")
                        // A whole clipped patch with no remaining spatial variation
                        // is not evidence of recoverable texture.
                        if material.detail == 0 && material.blocked > 0 {
                            trace.append("reject \(item.choice.name) · 材质区完全平坦且通道截断")
                            return
                        }
                    }
                    let crop = try Self.printArea(image,roi,item.choice)
                    patches[item.choice.name] = crop
                    let meter = Meter(crop,nil)
                    // A blank patch (e.g. sky) cannot be used to reject a whole image.
                    let opinion = meter.usable ? ODDVision.aesthetics(try crop.cgImage()) : nil
                    trace.append("1:1 \(item.choice.name) \(meter.log) Vision=\(String(describing: opinion))")
                    native.append(Inspection(proof: item,crop: meter,cropVision: opinion))
                }
            }
            let ordered = Self.rank(native)
            guard let first = ordered.first else {
                trace.append("重新匹配 · 无有效材质印样")
                continue
            }
            // Repeat independent inference on both finalists in reverse order.
            // Reversing an already-scored array would not recheck the model.
            var rerun: [Inspection] = []
            for item in ordered.prefix(2).reversed() {
                let c = item.proof.choice
                guard let pixels = patches[c.name] else { throw Self.fail("原生选区缺失") }
                if item.proof.vision == nil {
                    rerun.append(item)
                    continue
                }
                guard let repeatPrint = try proof(c) else { continue }
                let nativeOpinion = item.cropVision == nil ? nil : ODDVision.aesthetics(try pixels.cgImage())
                rerun.append(Inspection(proof: repeatPrint, crop: item.crop, cropVision: nativeOpinion))
            }
            guard first.proof.choice.name == Self.rank(rerun).first?.proof.choice.name else {
                trace.append("重新匹配 · 最后两张反序复审分歧")
                continue
            }
            trace.append("反序复核 \(rerun.map { $0.proof.choice.name })")
            trace.append("端侧排序 " + (native.allSatisfy { $0.proof.vision != nil } ? "Vision" : "技术代理"))
            trace.append(ordered.map { $0.proof.choice.name }.joined(separator: " > "))
            final = first
            break
        }
        guard let selection = final?.proof.choice else { throw Self.fail("没有可用印样，保留原图") }
        let previewTime = ProcessInfo.processInfo.systemUptime - begin
        trace.append("预览与审片 \(Int(previewTime*1000)) ms · 选用 \(selection.name) · \(selection.controls)")
        trace.append("LUT SHA256 \(selection.style.signature)")
        trace.append("Film simulations from GlassMeter by Glass Works (glass-works.ai) · CC BY 4.0 · 33³ Float32")
        trace.append("https://github.com/TrondW/glassmeter-film-looks · https://creativecommons.org/licenses/by/4.0/")
        let full = try Self.printArea(image, image.extent, selection)
        let jpeg = try full.jpeg()
        trace.append("成片 SHA256 " + SHA256.hash(data: jpeg).map { String(format: "%02x",$0) }.joined())
        return ODDResult(jpeg: jpeg, name: selection.name, trace: trace.joined(separator: "\n"))
    }
}
#endif
