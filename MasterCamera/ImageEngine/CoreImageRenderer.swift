import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

final class CoreImageRenderer {
    private let context = CIContext(options: [
        .cacheIntermediates: true,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    ])
    /// Task 2-A diagnostics use an explicit half-float working contract. Formal B
    /// uses the established extended-linear context and the same verified operators.
    private let diagnosticContext = CIContext(options: [
        .cacheIntermediates: true,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .workingFormat: CIFormat.RGBAh
    ])
    private let outputColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let localAdjustmentProcessor = LocalAdjustmentProcessor()
    private let skyAdjustmentProcessor = SkyAdjustmentProcessor()
    private let cinematicToneMappingEngine = CinematicToneMappingEngine()
    private let professionalRGBCurveProcessor = ProfessionalRGBCurveProcessor()
    private let professionalHSLProcessor = ProfessionalHSLProcessor()
    private let luminanceZoneProcessor = LuminanceZoneProcessor()
    private let cinematicColorGradingEngine = CinematicColorGradingEngine()
    private let cinematicSpatialDepthProcessor = CinematicSpatialDepthProcessor()
    private let cinematicLensCharacterProcessor = CinematicLensCharacterProcessor()

    func renderOriginalPreview(from data: Data) -> UIImage? {
        guard let decodedImage = CIImage(
            data: data,
            options: [.applyOrientationProperty: true]
        ) else {
            return nil
        }
        let image = canonicalImage(decodedImage)
        guard let cgImage = context.createCGImage(image, from: image.extent) else {
            return nil
        }

        return UIImage(cgImage: cgImage)
    }

    func renderEvaluationOriginal(
        from data: Data,
        maximumLongEdge: CGFloat = 640
    ) throws -> Data {
        guard let decoded = CIImage(
            data: data,
            options: [.applyOrientationProperty: true]
        ) else {
            throw ImageRenderingError.invalidImageData
        }
        return try evaluationJPEG(
            from: scaledForEvaluation(canonicalImage(decoded), maximumLongEdge: maximumLongEdge)
        )
    }

    func renderEvaluationPreview(
        from data: Data,
        recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis?,
        adaptiveRegionalTonePlan: AdaptiveRegionalTonePlan? = nil,
        maximumLongEdge: CGFloat = 640
    ) throws -> Data {
        let result = try processImage(
            data: data,
            recipe: recipe,
            analysis: analysis,
            maximumLongEdge: maximumLongEdge,
            enableAutomaticRegionalAdjustments: adaptiveRegionalTonePlan == nil,
            manualRegionalToneAdjustments: adaptiveRegionalTonePlan?.adjustments ?? []
        )
        return try evaluationJPEG(from: result.finalImage)
    }

    func renderStagePreviews(
        from data: Data,
        recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis?,
        adaptiveRegionalTonePlan: AdaptiveRegionalTonePlan? = nil
    ) throws -> [ProcessingStagePreview] {
        // Stage cards are evidence thumbnails, not export masters.  Running the
        // entire stage pipeline again at full resolution needlessly multiplies
        // memory while A/B/C/D/E1/E2/M full-resolution outputs are already retained.
        let result = try processImage(
            data: data,
            recipe: recipe,
            analysis: analysis,
            maximumLongEdge: 960,
            enableAutomaticRegionalAdjustments: adaptiveRegionalTonePlan == nil,
            manualRegionalToneAdjustments: adaptiveRegionalTonePlan?.adjustments ?? []
        )
        return result.stages.compactMap { name, image in
            guard let imageData = makeStagePreviewData(from: image) else { return nil }
            return ProcessingStagePreview(name: name, imageData: imageData)
        }
    }

    /// Development evidence for mask coordinates and coverage. These previews use
    /// exactly the same normalized-mask scaling as the renderer; they are diagnostic
    /// artifacts, not alternative photographs.
    func renderMaskDiagnosticPreviews(
        from data: Data,
        analysis: PhotoAnalysis,
        recipe: AutomaticEditingRecipe,
        maximumLongEdge: CGFloat = 640
    ) throws -> [ProcessingStagePreview] {
        guard let decoded = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw ImageRenderingError.invalidImageData
        }
        let source = scaledForEvaluation(
            canonicalImage(decoded),
            maximumLongEdge: maximumLongEdge
        )
        let masks: [(String, NormalizedPhotoMask?)] = [
            ("主体优先", analysis.subjectPriorityProfile.primarySubjectMask),
            ("显著性原始", analysis.subjectPriorityProfile.primarySubjectMask == nil ? analysis.salientSubjectMask : nil),
            ("天空", analysis.skyMask),
            ("地面道路", analysis.groundMask),
            ("植被", analysis.vegetationMask),
            ("水面", analysis.waterMask),
            ("建筑", analysis.architectureMask),
            ("人物", analysis.personMask)
        ]
        var previews: [ProcessingStagePreview] = []
        for (name, optionalMask) in masks {
            guard let mask = optionalMask, let maskImage = diagnosticMask(mask, extent: source.extent) else {
                continue
            }
            let rawMask = maskImage.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 0,
                kCIInputContrastKey: 1.15
            ]).cropped(to: source.extent)
            let tint = CIImage(color: CIColor(red: 1, green: 0.28, blue: 0.02, alpha: 1))
                .cropped(to: source.extent)
            let tintedRegion = tint.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: source,
                kCIInputMaskImageKey: maskImage
            ]).cropped(to: source.extent)
            let overlay = source.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: tintedRegion,
                kCIInputTimeKey: 0.48
            ]).cropped(to: source.extent)
            previews.append(ProcessingStagePreview(
                name: "蒙版-\(name)",
                imageData: try evaluationJPEG(from: rawMask)
            ))
            previews.append(ProcessingStagePreview(
                name: "蒙版叠加-\(name)",
                imageData: try evaluationJPEG(from: overlay)
            ))
        }
        if analysis.subjectPriorityProfile.mode == .primarySubject,
           analysis.faceCount == 0 {
            let pipeline = try processImage(
                data: data,
                recipe: recipe,
                analysis: analysis,
                maximumLongEdge: maximumLongEdge
            )
            if let global = pipeline.stages.first(where: { $0.0 == "B 仅全局调整" })?.1 {
                let subjectAdjusted = localAdjustmentProcessor.applyRegionalAdjustment(
                    .subject,
                    to: global,
                    analysis: analysis,
                    recipe: recipe
                )
                let difference = subjectAdjusted
                    .applyingFilter("CIDifferenceBlendMode", parameters: [
                        kCIInputBackgroundImageKey: global
                    ])
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: 5, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: 5, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: 5, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                    ])
                    .cropped(to: global.extent)
                previews.append(ProcessingStagePreview(
                    name: "主体调整前-仅全局",
                    imageData: try evaluationJPEG(from: global)
                ))
                previews.append(ProcessingStagePreview(
                    name: "主体单独调整后",
                    imageData: try evaluationJPEG(from: subjectAdjusted)
                ))
                previews.append(ProcessingStagePreview(
                    name: "主体调整差异-放大5倍",
                    imageData: try evaluationJPEG(from: difference)
                ))
            }
        }
        return previews
    }

    func renderAutomaticEdit(
        from data: Data,
        recipe: AutomaticEditingRecipe = .naturalEnhancement,
        analysis: PhotoAnalysis? = nil,
        adaptiveRegionalTonePlan: AdaptiveRegionalTonePlan? = nil
    ) throws -> Data {
        AppLogger.imageEngine.info(
            "渲染器收到配方：\(recipe.traceSummary, privacy: .public)；局部蒙版 person=\(analysis?.personMask?.isValid == true)，subject=\(analysis?.salientSubjectMask?.isValid == true)，sky=\(analysis?.skyMask?.isValid == true)，ground=\(analysis?.groundMask?.isValid == true)，vegetation=\(analysis?.vegetationMask?.isValid == true)，water=\(analysis?.waterMask?.isValid == true)，architecture=\(analysis?.architectureMask?.isValid == true)"
        )
        let result = try processImage(
            data: data,
            recipe: recipe,
            analysis: analysis,
            enableAutomaticRegionalAdjustments: adaptiveRegionalTonePlan == nil,
            manualRegionalToneAdjustments: adaptiveRegionalTonePlan?.adjustments ?? []
        )
        let finished = result.finalImage
        let canvas = result.canvas

        let modules = executedModuleNames(
            for: recipe,
            analysis: analysis,
            manualRegionalAdjustments: adaptiveRegionalTonePlan?.adjustments ?? []
        )
        AppLogger.imageEngine.info(
            "执行像素模块：\(modules.joined(separator: " → "))；输出范围 \(Int(finished.extent.width))×\(Int(finished.extent.height))"
        )
        let timingSummary = String(
            format: "影调 %.1fms，色彩 %.1fms，空间 %.1fms，细节/镜头 %.1fms",
            result.timings[0] * 1_000,
            result.timings[1] * 1_000,
            result.timings[2] * 1_000,
            result.timings[3] * 1_000
        )
        AppLogger.imageEngine.info("V3 阶段耗时：\(timingSummary, privacy: .public)")

        guard let renderedJPEG = context.jpegRepresentation(
            of: finished,
            colorSpace: outputColorSpace,
            options: [:]
        ) else {
            throw ImageRenderingError.renderFailed
        }
        try validateEncodedGeometry(renderedJPEG, expectedCanvas: canvas)
        let jpegData = metadataPreservingJPEG(
            renderedData: renderedJPEG,
            originalData: data
        ) ?? renderedJPEG

        AppLogger.imageEngine.info(
            "完整分辨率 JPEG 渲染完成：\(jpegData.count) bytes，sRGB"
        )

        return jpegData
    }

    /// Full-resolution renderer verification path. It deliberately bypasses the
    /// automatic decision engine while using the exact same Core Image pipeline,
    /// color spaces, mask mapping and JPEG encoder as automatic output.
    func renderManualEdit(
        from data: Data,
        parameters: ManualPhotographyParameters,
        analysis: PhotoAnalysis?
    ) throws -> Data {
        let recipe = parameters.makeRecipe()
        AppLogger.imageEngine.info(
            "人工参数 M 开始：id=\(parameters.identifier, privacy: .public) recipe=\(recipe.traceSummary, privacy: .public)"
        )
        let result = try processImage(
            data: data,
            recipe: recipe,
            analysis: analysis,
            enableAutomaticRegionalAdjustments: false,
            manualRegionalToneAdjustments: parameters.regionalToneAdjustments,
            manualMasterCurve: parameters.masterCurve
        )
        guard let renderedJPEG = diagnosticContext.jpegRepresentation(
            of: result.finalImage,
            colorSpace: outputColorSpace,
            options: [:]
        ) else {
            throw ImageRenderingError.renderFailed
        }
        try validateEncodedGeometry(renderedJPEG, expectedCanvas: result.canvas)
        return metadataPreservingSRGBJPEG(
            renderedData: renderedJPEG,
            originalData: data
        ) ?? renderedJPEG
    }

    /// One-control-at-a-time previews make parameter direction and interaction
    /// failures visible without treating a hand-authored combination as a style.
    /// These previews are diagnostic evidence only and never replace B or D.
    func renderManualParameterProbePreviews(
        from data: Data,
        analysis: PhotoAnalysis?
    ) throws -> [ProcessingStagePreview] {
        var orangeHSL = ProfessionalHSLAdjustment.neutral
        orangeHSL.orangeSaturation = 0.12
        var blueHSL = ProfessionalHSLAdjustment.neutral
        blueHSL.blueSaturation = 0.12
        var magentaHSL = ProfessionalHSLAdjustment.neutral
        magentaHSL.magentaSaturation = 0.12
        let redCurve = ProfessionalRGBCurves(
            red: SevenPointChannelCurve(
                black: 0, shadow: 0.075, lowerMidtone: 0.215,
                midtone: 0.515, upperMidtone: 0.735,
                highlight: 0.905, white: 1
            ),
            intensity: 1
        )
        let splitGrade = ProfessionalTonalColorGrade(
            shadows: TonalColorVector(red: -0.03, green: 0, blue: 0.04, amount: 0.6),
            highlights: TonalColorVector(red: 0.025, green: 0.006, blue: -0.02, amount: 0.25)
        )
        let probes: [(String, ManualPhotographyParameters)] = [
            ("M 探针-曝光 -0.25EV", ManualPhotographyParameters(identifier: "exposure-minus", exposureEV: -0.25)),
            ("M 探针-曝光 +0.25EV", ManualPhotographyParameters(identifier: "exposure-plus", exposureEV: 0.25)),
            ("M 探针-高光 0.50", ManualPhotographyParameters(identifier: "highlights", highlightAmount: 0.5)),
            ("M 探针-阴影 0.35", ManualPhotographyParameters(identifier: "shadows", shadowAmount: 0.35)),
            ("M 探针-黑点 0.020", ManualPhotographyParameters(identifier: "black-point", blackPoint: 0.02)),
            ("M 探针-色温调整 -350K", ManualPhotographyParameters(identifier: "temperature-minus", temperatureShift: -350)),
            ("M 探针-色温调整 +350K", ManualPhotographyParameters(identifier: "temperature-plus", temperatureShift: 350)),
            ("M 探针-色调 -8", ManualPhotographyParameters(identifier: "tint-minus", tintShift: -8)),
            ("M 探针-色调 +8", ManualPhotographyParameters(identifier: "tint-plus", tintShift: 8)),
            ("M 探针-橙色饱和 +0.12", ManualPhotographyParameters(identifier: "orange-hsl", hsl: orangeHSL)),
            ("M 探针-蓝色饱和 +0.12", ManualPhotographyParameters(identifier: "blue-hsl", hsl: blueHSL)),
            ("M 探针-洋红饱和 +0.12", ManualPhotographyParameters(identifier: "magenta-hsl", hsl: magentaHSL)),
            ("M 探针-红通道曲线", ManualPhotographyParameters(identifier: "red-rgb-curve", rgbCurves: redCurve)),
            ("M 探针-冷阴影暖高光", ManualPhotographyParameters(identifier: "three-way-grade", tonalColorGrade: splitGrade)),
            ("M 探针-亮度范围", ManualPhotographyParameters(
                identifier: "luminance-zones",
                shadowZoneExposureEV: 0.12,
                highlightZoneExposureEV: -0.12,
                luminanceMaskStrength: 0.65
            ))
        ]
        return try probes.map { name, parameters in
            let result = try processImage(
                data: data,
                recipe: parameters.makeRecipe(),
                analysis: analysis,
                maximumLongEdge: 640,
                enableAutomaticRegionalAdjustments: false
            )
            return ProcessingStagePreview(
                name: name,
                imageData: try evaluationJPEG(from: result.finalImage)
            )
        }
    }

    private func processImage(
        data: Data,
        recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis?,
        maximumLongEdge: CGFloat? = nil,
        enableAutomaticRegionalAdjustments: Bool = true,
        manualRegionalToneAdjustments: [ManualRegionalToneAdjustment] = [],
        manualMasterCurve: SevenPointChannelCurve? = nil
    ) throws -> (finalImage: CIImage, canvas: CGRect, stages: [(String, CIImage)], timings: [TimeInterval]) {
        guard let decoded = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw ImageRenderingError.invalidImageData
        }
        let canonical = canonicalImage(decoded)
        let input = maximumLongEdge.map {
            scaledForEvaluation(canonical, maximumLongEdge: $0)
        } ?? canonical
        let canvas = input.extent
        var start = ProcessInfo.processInfo.systemUptime
        let exposed = applyExposure(to: input, recipe: recipe)
        let recovered = applyHighlightShadow(to: exposed, recipe: recipe)
        let blackAdjusted = applyBlackPoint(to: recovered, recipe: recipe)
        let baseCurved = applyToneCurve(to: blackAdjusted, recipe: recipe)
        let filmic = cinematicToneMappingEngine.apply(to: baseCurved, recipe: recipe)
        let masterCurved: CIImage
        if let master = manualMasterCurve?.clampedMonotonic() {
            masterCurved = professionalRGBCurveProcessor.apply(
                to: filmic,
                curves: ProfessionalRGBCurves(
                    red: master,
                    green: master,
                    blue: master,
                    intensity: 1
                )
            )
        } else {
            masterCurved = filmic
        }
        let channelCurved = professionalRGBCurveProcessor.apply(
            to: masterCurved,
            curves: recipe.rgbCurves
        )
        let curved = try checkedCanvas(luminanceZoneProcessor.apply(to: channelCurved, recipe: recipe), canvas: canvas, stage: "亮度蒙版影调")
        let toneTime = ProcessInfo.processInfo.systemUptime - start

        start = ProcessInfo.processInfo.systemUptime
        let whiteBalanced = applyWhiteBalance(to: curved, recipe: recipe)
        let colored = applyColorControls(to: whiteBalanced, recipe: recipe)
        let vibrant = applyVibrance(to: colored, recipe: recipe)
        let hslAdjusted = professionalHSLProcessor.apply(to: vibrant, adjustment: recipe.hsl)
        let graded = try checkedCanvas(cinematicColorGradingEngine.apply(to: hslAdjusted, recipe: recipe), canvas: canvas, stage: "专业色彩分级")
        let colorTime = ProcessInfo.processInfo.systemUptime - start

        start = ProcessInfo.processInfo.systemUptime
        let relit = enableAutomaticRegionalAdjustments
            ? localAdjustmentProcessor.applyLocalizedRelighting(to: graded, analysis: analysis, recipe: recipe)
            : graded
        let sky = enableAutomaticRegionalAdjustments
            ? skyAdjustmentProcessor.applySkyTreatment(to: relit, analysis: analysis, recipe: recipe)
            : relit
        let manualRegional = localAdjustmentProcessor.applyManualRegionalTone(
            to: sky,
            analysis: analysis,
            adjustments: manualRegionalToneAdjustments
        )
        let separated = cinematicSpatialDepthProcessor.apply(to: manualRegional, analysis: analysis, recipe: recipe)
        let local = try checkedCanvas(applyLocalContrast(to: separated, recipe: recipe), canvas: canvas, stage: "局部空间与材质")
        let spatialTime = ProcessInfo.processInfo.systemUptime - start

        start = ProcessInfo.processInfo.systemUptime
        let denoised = applyNoiseReduction(to: local, recipe: recipe)
        let sharpened = applySharpening(to: denoised, recipe: recipe)
        // Normal photographic colour, tone and detail operations intentionally
        // apply to the entire frame, including people.  Authenticity is enforced
        // by the absence of beauty, geometry, repair, reconstruction or
        // generative operators—not by restoring skin pixels to the source.
        let finished = try checkedCanvas(cinematicLensCharacterProcessor.apply(to: sharpened, recipe: recipe), canvas: canvas, stage: "镜头特征")
        let detailTime = ProcessInfo.processInfo.systemUptime - start
        return (finished, canvas, [
            ("A 原始照片", input),
            ("曝光与动态范围", blackAdjusted),
            ("自适应七段与RGB影调", curved),
            ("B 仅全局调整", graded),
            ("C 全局+局部蒙版", local),
            ("E 自动选择最终结果", finished)
        ], [toneTime, colorTime, spatialTime, detailTime])
    }

    private func diagnosticMask(
        _ photoMask: NormalizedPhotoMask,
        extent: CGRect
    ) -> CIImage? {
        guard photoMask.isValid else { return nil }
        let image = CIImage(
            bitmapData: photoMask.pixels,
            bytesPerRow: photoMask.width,
            size: CGSize(width: photoMask.width, height: photoMask.height),
            format: .L8,
            colorSpace: nil
        )
        let scaled = image
            .transformed(by: CGAffineTransform(
                scaleX: extent.width / CGFloat(photoMask.width),
                y: extent.height / CGFloat(photoMask.height)
            ))
            .transformed(by: CGAffineTransform(
                translationX: extent.minX,
                y: extent.minY
            ))
        return scaled.cropped(to: extent)
    }

    private func canonicalImage(_ image: CIImage) -> CIImage {
        let sourceExtent = image.extent.integral
        let translated = image.transformed(
            by: CGAffineTransform(
                translationX: -sourceExtent.minX,
                y: -sourceExtent.minY
            )
        )
        return translated.cropped(
            to: CGRect(origin: .zero, size: sourceExtent.size)
        )
    }

    private func scaledForEvaluation(
        _ image: CIImage,
        maximumLongEdge: CGFloat
    ) -> CIImage {
        let longEdge = max(image.extent.width, image.extent.height)
        guard longEdge > maximumLongEdge else { return image }
        let scale = maximumLongEdge / longEdge
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: CGRect(
                x: 0,
                y: 0,
                width: (image.extent.width * scale).rounded(.down),
                height: (image.extent.height * scale).rounded(.down)
            ))
    }

    private func evaluationJPEG(from image: CIImage) throws -> Data {
        guard let data = context.jpegRepresentation(
            of: image,
            colorSpace: outputColorSpace,
            options: [:]
        ) else {
            throw ImageRenderingError.renderFailed
        }
        return data
    }

    private func checkedCanvas(
        _ image: CIImage,
        canvas: CGRect,
        stage: String
    ) throws -> CIImage {
        let extent = image.extent
        guard
            !extent.isNull,
            !extent.isEmpty,
            extent.minX <= canvas.minX,
            extent.minY <= canvas.minY,
            extent.maxX >= canvas.maxX,
            extent.maxY >= canvas.maxY
        else {
            AppLogger.imageEngine.error(
                "画布检查失败：\(stage, privacy: .public)，输出=\(String(describing: extent), privacy: .public)，预期=\(String(describing: canvas), privacy: .public)"
            )
            throw ImageRenderingError.canvasMismatch(stage)
        }
        return image.cropped(to: canvas)
    }

    private func validateEncodedGeometry(
        _ data: Data,
        expectedCanvas: CGRect
    ) throws {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else {
            throw ImageRenderingError.renderFailed
        }
        let expectedWidth = Int(expectedCanvas.width.rounded())
        let expectedHeight = Int(expectedCanvas.height.rounded())
        guard width == expectedWidth, height == expectedHeight else {
            AppLogger.imageEngine.error(
                "JPEG 尺寸异常：\(width)×\(height)，预期 \(expectedWidth)×\(expectedHeight)"
            )
            throw ImageRenderingError.canvasMismatch("JPEG 编码")
        }
    }

    private func metadataPreservingJPEG(
        renderedData: Data,
        originalData: Data
    ) -> Data? {
        guard
            let originalSource = CGImageSourceCreateWithData(originalData as CFData, nil),
            let renderedSource = CGImageSourceCreateWithData(renderedData as CFData, nil),
            let originalProperties = CGImageSourceCopyPropertiesAtIndex(originalSource, 0, nil)
                as? [CFString: Any]
        else {
            return nil
        }

        var properties = originalProperties
        properties[kCGImagePropertyOrientation] = 1
        properties.removeValue(forKey: kCGImagePropertyPixelWidth)
        properties.removeValue(forKey: kCGImagePropertyPixelHeight)

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        CGImageDestinationAddImageFromSource(
            destination,
            renderedSource,
            0,
            properties as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Diagnostic-only metadata contract. The rendered source already carries
    /// the output sRGB profile, so only non-colour capture metadata is copied.
    /// Production B retains `metadataPreservingJPEG` above until a separate
    /// baseline-equivalence approval permits changing its metadata behavior.
    private func metadataPreservingSRGBJPEG(
        renderedData: Data,
        originalData: Data
    ) -> Data? {
        guard let originalSource = CGImageSourceCreateWithData(originalData as CFData, nil),
              let renderedSource = CGImageSourceCreateWithData(renderedData as CFData, nil),
              let originalProperties = CGImageSourceCopyPropertiesAtIndex(originalSource, 0, nil) as? [CFString: Any]
        else { return nil }
        var properties: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        for key in [
            kCGImagePropertyExifDictionary,
            kCGImagePropertyGPSDictionary,
            kCGImagePropertyIPTCDictionary,
            kCGImagePropertyTIFFDictionary
        ] where originalProperties[key] != nil {
            properties[key] = originalProperties[key]
        }
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            properties[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifColorSpace] = 1 // sRGB
            exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension)
            exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension)
            properties[kCGImagePropertyExifDictionary] = exif
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImageFromSource(
            destination, renderedSource, 0, properties as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        let data = output as Data
        guard outputUsesRGBContract(data) else {
            AppLogger.imageEngine.error("Task 2-A 输出 JPEG 色彩合同校验失败；保留初始 sRGB 编码结果")
            return nil
        }
        return data
    }

    private func outputUsesRGBContract(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        let model = properties[kCGImagePropertyColorModel] as? String
        return model == "RGB"
            && properties[kCGImagePropertyOrientation] as? Int == 1
    }

    private func makeStagePreviewData(from image: CIImage) -> Data? {
        let maximumLongEdge: CGFloat = 720
        let translated = image.transformed(
            by: CGAffineTransform(
                translationX: -image.extent.minX,
                y: -image.extent.minY
            )
        )
        let scale = min(
            1,
            maximumLongEdge / max(translated.extent.width, translated.extent.height)
        )
        let preview = translated.transformed(
            by: CGAffineTransform(scaleX: scale, y: scale)
        )
        return context.jpegRepresentation(
            of: preview,
            colorSpace: outputColorSpace,
            options: [:]
        )
    }

    func executedModuleNames(
        for recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis?,
        manualRegionalAdjustments: [ManualRegionalToneAdjustment] = [],
        manualMasterCurve: SevenPointChannelCurve? = nil
    ) -> [String] {
        var modules = ["方向/色彩空间", "曝光", "高光阴影"]
        if recipe.blackPoint > 0.001 { modules.append("黑位") }
        if recipe.toneCurveAmount > 0.001 { modules.append("\(recipe.toneCurveStyle.rawValue)曲线") }
        modules.append("自适应七段影调/\(recipe.cinematicIntensity.title)")
        if manualMasterCurve != nil { modules.append("PT-LEARN ORACLE 总七锚点曲线") }
        if !recipe.rgbCurves.isIdentity { modules.append("独立 RGB 七段曲线") }
        if abs(recipe.temperatureShift) > 0.5 || abs(recipe.tintShift) > 0.01 { modules.append("白平衡") }
        modules.append("色彩控制")
        if recipe.vibrance > 0.001 { modules.append("自然饱和度") }
        if recipe.hsl != .neutral { modules.append("分区 HSL") }
        if recipe.luminanceMaskStrength > 0.001 { modules.append("亮度蒙版高光/阴影") }
        if !recipe.tonalColorGrade.isNeutral {
            modules.append("显式阴影/中间调/高光色彩分级")
        } else if recipe.colorGradeIntensity > 0.001 {
            modules.append(
                recipe.cinematicColorGradeMode == .measuredCoolCinematic
                    ? "实测冷灰阴影/中间调/高光协调"
                    : "阴影/中间调/高光色彩协调"
            )
        }
        if recipe.subjectExposureEV > 0.001 || recipe.faceExposureEV > 0.001 { modules.append("主体/人脸补光") }
        if manualRegionalAdjustments.isEmpty {
            modules.append(contentsOf: regionalExecutionDetails(for: recipe, analysis: analysis)
                .filter { $0.contains("已执行") })
        } else {
            modules.append(contentsOf: manualRegionalExecutionDetails(
                analysis: analysis,
                adjustments: manualRegionalAdjustments
            ).filter { $0.contains("已执行") })
        }
        if recipe.backgroundSeparation > 0.001,
           analysis?.personMask != nil || analysis?.salientSubjectMask != nil {
            modules.append("主体/背景空间层次")
        }
        if recipe.localContrastAmount > 0.001 { modules.append("局部对比/材质") }
        if recipe.noiseReductionAmount > 0.001 { modules.append("降噪") }
        if recipe.sharpeningAmount > 0.001 { modules.append("亮度锐化") }
        if recipe.vignetteIntensity > 0.001 { modules.append("暗角") }
        if recipe.grainAmount > 0.001 { modules.append("胶片颗粒") }
        if recipe.bloomIntensity > 0.001 { modules.append("高光 Bloom") }
        if recipe.halationIntensity > 0.001 { modules.append("暖色 Halation") }
        return modules
    }

    func regionalExecutionDetails(
        for recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis?,
        adaptiveRegionalTonePlan: AdaptiveRegionalTonePlan? = nil
    ) -> [String] {
        if adaptiveRegionalTonePlan != nil {
            return ["旧区域自动调整：跳过（显式逐图区域计划接管，防止同一区域重复处理）"]
        }
        return localAdjustmentProcessor.regionalExecutionDetails(
            analysis: analysis,
            recipe: recipe
        )
    }

    func manualRegionalExecutionDetails(
        analysis: PhotoAnalysis?,
        adjustments: [ManualRegionalToneAdjustment]
    ) -> [String] {
        localAdjustmentProcessor.manualRegionalExecutionDetails(
            analysis: analysis,
            adjustments: adjustments
        )
    }

    func adaptiveRegionalExecutionDetails(
        analysis: PhotoAnalysis?,
        plan: AdaptiveRegionalTonePlan?
    ) -> [String] {
        guard let plan else { return [] }
        return localAdjustmentProcessor.manualRegionalExecutionDetails(
            analysis: analysis,
            adjustments: plan.adjustments
        ).map {
            $0.replacingOccurrences(of: "M 区域影调", with: "自适应区域影调")
                .replacingOccurrences(of: "（M；", with: "（逐图动态实测；")
                .replacingOccurrences(of: "（M ", with: "（逐图动态实测 ")
        }
    }

    private func applyWhiteBalance(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        CoreImageParameterKernel.whiteBalance(
            image,
            temperatureShift: recipe.temperatureShift,
            tintShift: recipe.tintShift
        )
    }

    private func applyExposure(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        CoreImageParameterKernel.exposure(image, ev: recipe.exposureEV)
    }

    private func applyHighlightShadow(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        CoreImageParameterKernel.highlightShadow(
            image,
            highlights: recipe.highlightAmount,
            shadows: recipe.shadowAmount
        )
    }

    private func applyColorControls(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        CoreImageParameterKernel.colorControls(
            image,
            brightness: recipe.brightness,
            contrast: recipe.contrast,
            saturation: recipe.saturation
        )
    }

    private func applyToneCurve(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        let amount = CGFloat(recipe.toneCurveAmount)
        guard amount > 0.001 else { return image }

        let targetPoints: [CGPoint]
        switch recipe.toneCurveStyle {
        case .neutral:
            targetPoints = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.23),
                CGPoint(x: 0.5, y: 0.515), CGPoint(x: 0.75, y: 0.78),
                CGPoint(x: 1, y: 0.99)
            ]
        case .portrait:
            targetPoints = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.258),
                CGPoint(x: 0.5, y: 0.525), CGPoint(x: 0.75, y: 0.775),
                CGPoint(x: 1, y: 0.99)
            ]
        case .landscape:
            targetPoints = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.22),
                CGPoint(x: 0.5, y: 0.515), CGPoint(x: 0.75, y: 0.805),
                CGPoint(x: 1, y: 0.99)
            ]
        case .cinematic:
            targetPoints = [
                CGPoint(x: 0, y: 0.024), CGPoint(x: 0.25, y: 0.225),
                CGPoint(x: 0.5, y: 0.505), CGPoint(x: 0.75, y: 0.79),
                CGPoint(x: 1, y: 0.965)
            ]
        case .softHighlights:
            targetPoints = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.252),
                CGPoint(x: 0.5, y: 0.52), CGPoint(x: 0.75, y: 0.77),
                CGPoint(x: 1, y: 0.975)
            ]
        case .interior:
            targetPoints = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.275),
                CGPoint(x: 0.5, y: 0.525), CGPoint(x: 0.75, y: 0.78),
                CGPoint(x: 1, y: 0.975)
            ]
        case .workspace:
            targetPoints = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.235),
                CGPoint(x: 0.5, y: 0.52), CGPoint(x: 0.75, y: 0.79),
                CGPoint(x: 1, y: 0.98)
            ]
        }

        let identityPoints = [
            CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.25),
            CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.75, y: 0.75),
            CGPoint(x: 1, y: 1)
        ]
        let points = zip(identityPoints, targetPoints).map { identity, target in
            CGPoint(
                x: identity.x,
                y: identity.y + ((target.y - identity.y) * amount)
            )
        }

        let filter = CIFilter.toneCurve()
        filter.inputImage = image
        filter.point0 = points[0]
        filter.point1 = points[1]
        filter.point2 = points[2]
        filter.point3 = points[3]
        filter.point4 = points[4]
        return filter.outputImage ?? image
    }

    private func applyBlackPoint(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        CoreImageParameterKernel.blackPoint(image, amount: recipe.blackPoint)
    }

    private func applyLocalContrast(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        guard recipe.localContrastAmount > 0.001 else { return image }
        let filter = CIFilter.unsharpMask()
        filter.inputImage = image
        filter.radius = Float(min(max(image.extent.width, image.extent.height) * 0.0009, 3.5))
        filter.intensity = recipe.localContrastAmount * 0.62
        return (filter.outputImage ?? image).cropped(to: image.extent)
    }

    private func applyColorGrading(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        let intensity = recipe.colorGradeIntensity
        guard intensity > 0.001 else { return image }

        let grayscale = image.applyingFilter(
            "CIColorControls",
            parameters: [kCIInputSaturationKey: 0.0]
        )
        let highlightMask = grayscale.applyingFilter(
            "CIGammaAdjust",
            parameters: ["inputPower": 2.2]
        )
        let shadowMask = grayscale
            .applyingFilter("CIColorInvert")
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 2.0])

        var output = image
        if recipe.shadowCoolAmount > 0.001 {
            let strength = CGFloat(intensity * recipe.shadowCoolAmount)
            let cooled = image.applyingFilter("CIColorMatrix", parameters: [
                "inputBiasVector": CIVector(
                    x: -0.018 * strength,
                    y: 0.004 * strength,
                    z: 0.026 * strength,
                    w: 0
                )
            ])
            output = cooled.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: output,
                kCIInputMaskImageKey: shadowMask
            ])
        }

        if recipe.highlightWarmAmount > 0.001 {
            let strength = CGFloat(intensity * recipe.highlightWarmAmount)
            let warmed = output.applyingFilter("CIColorMatrix", parameters: [
                "inputBiasVector": CIVector(
                    x: 0.025 * strength,
                    y: 0.008 * strength,
                    z: -0.018 * strength,
                    w: 0
                )
            ])
            output = warmed.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: output,
                kCIInputMaskImageKey: highlightMask
            ])
        }

        return output.cropped(to: image.extent)
    }

    private func applyVibrance(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        CoreImageParameterKernel.vibrance(image, amount: recipe.vibrance)
    }

    private func applyNoiseReduction(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        guard recipe.noiseReductionAmount > 0.001 else { return image }
        let filter = CIFilter.noiseReduction()
        filter.inputImage = image
        filter.noiseLevel = recipe.noiseReductionAmount
        filter.sharpness = 0.18
        return filter.outputImage ?? image
    }

    private func applySharpening(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        guard recipe.sharpeningAmount > 0.001 else { return image }
        let filter = CIFilter.sharpenLuminance()
        filter.inputImage = image
        filter.sharpness = recipe.sharpeningAmount
        return filter.outputImage ?? image
    }

    private func applyVignette(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        guard recipe.vignetteIntensity > 0.001 else { return image }
        let filter = CIFilter.vignette()
        filter.inputImage = image
        filter.intensity = recipe.vignetteIntensity
        filter.radius = Float(min(image.extent.width, image.extent.height) * 0.72)
        return filter.outputImage ?? image
    }

    private func applyFilmGrain(to image: CIImage, recipe: AutomaticEditingRecipe) -> CIImage {
        guard
            recipe.grainAmount > 0.001,
            let generatedNoise = CIFilter.randomGenerator().outputImage
        else {
            return image
        }

        let noise = generatedNoise
            .cropped(to: image.extent)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 0.0,
                kCIInputContrastKey: 0.55
            ])
        let textured = noise.applyingFilter("CISoftLightBlendMode", parameters: [
            kCIInputBackgroundImageKey: image
        ])
        return image.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: textured,
            kCIInputTimeKey: recipe.grainAmount
        ]).cropped(to: image.extent)
    }
}

enum ImageRenderingError: LocalizedError {
    case invalidImageData
    case renderFailed
    case canvasMismatch(String)

    var errorDescription: String? {
        switch self {
        case .invalidImageData:
            return "无法加载拍摄的图片数据。"
        case .renderFailed:
            return "无法渲染 AI 成片。"
        case .canvasMismatch(let stage):
            return "\(stage) 的图像画布与原图不一致，已阻止保存异常成片。"
        }
    }
}

