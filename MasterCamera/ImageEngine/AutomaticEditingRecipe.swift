import Foundation

enum ToneCurveStyle: String, Equatable, Sendable {
    case neutral
    case portrait
    case landscape
    case cinematic
    case softHighlights
    case interior
    case workspace
}

enum CinematicIntensity: String, Equatable, Sendable {
    case natural
    case standard
    case dramatic

    var title: String {
        switch self {
        case .natural: return "CINEMATIC NATURAL"
        case .standard: return "CINEMATIC STANDARD"
        case .dramatic: return "CINEMATIC DRAMATIC"
        }
    }
}

enum CinematicToneStyle: String, Equatable, Sendable {
    case natural
    case bright
    case lowKey
}

/// Seven output anchors sampled at 0, 0.08, 0.22, 0.50, 0.72, 0.90 and 1.0.
/// Values are encoded-sRGB channel values; the processor performs the required
/// working-space conversion before and after interpolation.
struct SevenPointChannelCurve: Equatable, Sendable {
    var black: Float = 0
    var shadow: Float = 0.08
    var lowerMidtone: Float = 0.22
    var midtone: Float = 0.50
    var upperMidtone: Float = 0.72
    var highlight: Float = 0.90
    var white: Float = 1

    static let identity = SevenPointChannelCurve()

    func clampedMonotonic() -> SevenPointChannelCurve {
        var values = [black, shadow, lowerMidtone, midtone, upperMidtone, highlight, white]
            .map { $0.clamped(to: 0...1) }
        for index in 1..<values.count {
            values[index] = max(values[index], min(1, values[index - 1] + 0.002))
        }
        return SevenPointChannelCurve(
            black: values[0], shadow: values[1], lowerMidtone: values[2],
            midtone: values[3], upperMidtone: values[4],
            highlight: values[5], white: values[6]
        )
    }

    var anchors: [Float] {
        [black, shadow, lowerMidtone, midtone, upperMidtone, highlight, white]
    }
}

struct ProfessionalRGBCurves: Equatable, Sendable {
    var red: SevenPointChannelCurve = .identity
    var green: SevenPointChannelCurve = .identity
    var blue: SevenPointChannelCurve = .identity
    var intensity: Float = 0

    static let identity = ProfessionalRGBCurves()

    func clamped() -> ProfessionalRGBCurves {
        ProfessionalRGBCurves(
            red: red.clampedMonotonic(),
            green: green.clampedMonotonic(),
            blue: blue.clampedMonotonic(),
            intensity: intensity.clamped(to: 0...1)
        )
    }

    var isIdentity: Bool {
        intensity <= 0.0001 || (red == .identity && green == .identity && blue == .identity)
    }
}

/// A small chromatic vector for one tonal zone. The renderer removes its
/// luminance component, so this control grades colour without silently acting
/// as another exposure slider.
struct TonalColorVector: Equatable, Sendable {
    var red: Float = 0
    var green: Float = 0
    var blue: Float = 0
    var amount: Float = 0

    static let neutral = TonalColorVector()

    func clamped() -> TonalColorVector {
        TonalColorVector(
            red: red.clamped(to: -0.12...0.12),
            green: green.clamped(to: -0.12...0.12),
            blue: blue.clamped(to: -0.12...0.12),
            amount: amount.clamped(to: 0...1)
        )
    }

    var isNeutral: Bool {
        amount <= 0.0001 || (abs(red) <= 0.0001 && abs(green) <= 0.0001 && abs(blue) <= 0.0001)
    }
}

struct ProfessionalTonalColorGrade: Equatable, Sendable {
    var shadows: TonalColorVector = .neutral
    var midtones: TonalColorVector = .neutral
    var highlights: TonalColorVector = .neutral
    var neutralChromaProtection: Float = 0.82
    var highlightNeutralProtection: Float = 0.90

    static let neutral = ProfessionalTonalColorGrade()

    func clamped() -> ProfessionalTonalColorGrade {
        ProfessionalTonalColorGrade(
            shadows: shadows.clamped(),
            midtones: midtones.clamped(),
            highlights: highlights.clamped(),
            neutralChromaProtection: neutralChromaProtection.clamped(to: 0...1),
            highlightNeutralProtection: highlightNeutralProtection.clamped(to: 0...1)
        )
    }

    var isNeutral: Bool {
        shadows.isNeutral && midtones.isNeutral && highlights.isNeutral
    }
}

/// The historical production HSL operator is HSV-value based. Task 2-A uses
/// true HSL lightness semantics without changing the established B output.
enum ProfessionalHSLMathMode: String, Equatable, Sendable {
    case legacyHSVValue
    case perceptualHSL
}

/// 专业分区调色参数。数值是相对调整量，0 表示不改变该色域。
struct ProfessionalHSLAdjustment: Equatable, Sendable {
    var redHue: Float = 0
    var redSaturation: Float = 0
    var redLuminance: Float = 0
    var orangeHue: Float
    var orangeSaturation: Float
    var orangeLuminance: Float
    var yellowHue: Float
    var yellowSaturation: Float
    var yellowLuminance: Float
    var greenHue: Float
    var greenSaturation: Float
    var greenLuminance: Float
    var cyanHue: Float
    var cyanSaturation: Float
    var cyanLuminance: Float
    var blueHue: Float
    var blueSaturation: Float
    var blueLuminance: Float
    var purpleHue: Float = 0
    var purpleSaturation: Float = 0
    var purpleLuminance: Float = 0
    var magentaHue: Float = 0
    var magentaSaturation: Float = 0
    var magentaLuminance: Float = 0
    var mathMode: ProfessionalHSLMathMode = .legacyHSVValue

    static let neutral = ProfessionalHSLAdjustment(
        orangeHue: 0,
        orangeSaturation: 0, orangeLuminance: 0,
        yellowHue: 0,
        yellowSaturation: 0, yellowLuminance: 0,
        greenHue: 0,
        greenSaturation: 0, greenLuminance: 0,
        cyanHue: 0,
        cyanSaturation: 0, cyanLuminance: 0,
        blueHue: 0,
        blueSaturation: 0, blueLuminance: 0
    )

    func clamped() -> ProfessionalHSLAdjustment {
        ProfessionalHSLAdjustment(
            redHue: redHue.clamped(to: -0.03...0.03),
            redSaturation: redSaturation.clamped(to: -0.18...0.18),
            redLuminance: redLuminance.clamped(to: -0.08...0.08),
            orangeHue: orangeHue.clamped(to: -0.025...0.025),
            orangeSaturation: orangeSaturation.clamped(to: -0.18...0.18),
            orangeLuminance: orangeLuminance.clamped(to: -0.08...0.08),
            yellowHue: yellowHue.clamped(to: -0.025...0.025),
            yellowSaturation: yellowSaturation.clamped(to: -0.18...0.18),
            yellowLuminance: yellowLuminance.clamped(to: -0.08...0.08),
            greenHue: greenHue.clamped(to: -0.03...0.03),
            greenSaturation: greenSaturation.clamped(to: -0.2...0.2),
            greenLuminance: greenLuminance.clamped(to: -0.08...0.08),
            cyanHue: cyanHue.clamped(to: -0.03...0.03),
            cyanSaturation: cyanSaturation.clamped(to: -0.2...0.16),
            cyanLuminance: cyanLuminance.clamped(to: -0.08...0.08),
            blueHue: blueHue.clamped(to: -0.03...0.03),
            blueSaturation: blueSaturation.clamped(to: -0.2...0.16),
            blueLuminance: blueLuminance.clamped(to: -0.08...0.08),
            purpleHue: purpleHue.clamped(to: -0.03...0.03),
            purpleSaturation: purpleSaturation.clamped(to: -0.2...0.18),
            purpleLuminance: purpleLuminance.clamped(to: -0.08...0.08),
            magentaHue: magentaHue.clamped(to: -0.03...0.03),
            magentaSaturation: magentaSaturation.clamped(to: -0.2...0.18),
            magentaLuminance: magentaLuminance.clamped(to: -0.08...0.08),
            mathMode: mathMode
        )
    }

    /// Wider limits used only by the inverse-solver renderer verification path.
    /// Production recipes continue to use `clamped()` above.  Keeping this
    /// boundary separate prevents an A/T fitting experiment from silently
    /// becoming the normal camera safety envelope.
    func diagnosticRendererClamped() -> ProfessionalHSLAdjustment {
        ProfessionalHSLAdjustment(
            redHue: redHue.clamped(to: -0.08...0.08),
            redSaturation: redSaturation.clamped(to: -0.35...0.35),
            redLuminance: redLuminance.clamped(to: -0.25...0.25),
            orangeHue: orangeHue.clamped(to: -0.08...0.08),
            orangeSaturation: orangeSaturation.clamped(to: -0.35...0.35),
            orangeLuminance: orangeLuminance.clamped(to: -0.25...0.25),
            yellowHue: yellowHue.clamped(to: -0.08...0.08),
            yellowSaturation: yellowSaturation.clamped(to: -0.35...0.35),
            yellowLuminance: yellowLuminance.clamped(to: -0.25...0.25),
            greenHue: greenHue.clamped(to: -0.08...0.08),
            greenSaturation: greenSaturation.clamped(to: -0.35...0.35),
            greenLuminance: greenLuminance.clamped(to: -0.25...0.25),
            cyanHue: cyanHue.clamped(to: -0.08...0.08),
            cyanSaturation: cyanSaturation.clamped(to: -0.35...0.35),
            cyanLuminance: cyanLuminance.clamped(to: -0.25...0.25),
            blueHue: blueHue.clamped(to: -0.08...0.08),
            blueSaturation: blueSaturation.clamped(to: -0.35...0.35),
            blueLuminance: blueLuminance.clamped(to: -0.25...0.25),
            purpleHue: purpleHue.clamped(to: -0.08...0.08),
            purpleSaturation: purpleSaturation.clamped(to: -0.35...0.35),
            purpleLuminance: purpleLuminance.clamped(to: -0.25...0.25),
            magentaHue: magentaHue.clamped(to: -0.08...0.08),
            magentaSaturation: magentaSaturation.clamped(to: -0.35...0.35),
            magentaLuminance: magentaLuminance.clamped(to: -0.25...0.25),
            mathMode: mathMode
        )
    }
}

/// A measured, mask-backed local adjustment. This is intentionally derived from
/// the current photo rather than stored as a scene preset. Both the director and
/// renderer call the same factory so the documented plan cannot drift from the
/// pixels that are actually rendered.
struct RegionalPixelAdjustment: Equatable, Sendable {
    let region: TreatmentRegion
    let exposureEV: Float
    let highlightAmount: Float
    let shadowAmount: Float
    let contrast: Float
    let saturation: Float
    let temperatureShift: Float
    let clarity: Float
    let confidence: Float
    let reason: String
    let fallback: String

    static func make(
        region: TreatmentRegion,
        analysis: PhotoAnalysis,
        recipe: AutomaticEditingRecipe
    ) -> RegionalPixelAdjustment? {
        if region == .subject, analysis.faceCount > 0 {
            // Generic saliency is not precise enough to touch a face. Portraits keep
            // using the whole-person exposure path and the hard texture protections.
            return nil
        }
        guard analysis.faceCount == 0 || analysis.personMask?.isValid == true else {
            return nil
        }
        if region != .subject, analysis.segmentationDiagnostics.status == .failed {
            return nil
        }

        let mask: NormalizedPhotoMask?
        let statistics: PhotoRegionStatistics?
        switch region {
        case .subject:
            mask = analysis.salientSubjectMask
            statistics = analysis.salientSubjectStatistics
        case .ground:
            mask = analysis.groundMask
            statistics = analysis.groundStatistics
        case .vegetation:
            mask = analysis.vegetationMask
            statistics = analysis.vegetationStatistics
        case .water:
            mask = analysis.waterMask
            statistics = analysis.waterStatistics
        case .architecture:
            mask = analysis.architectureMask
            statistics = analysis.architectureStatistics
        default:
            return nil
        }

        guard
            let mask,
            mask.isValid,
            mask.qualityAssessment.isUsable,
            let statistics
        else { return nil }
        let exclusions = [analysis.personMask, region == .subject ? nil : analysis.salientSubjectMask]
            .compactMap { $0 }
        guard mask.activeCoverage(excluding: exclusions) >= 0.004 else { return nil }

        let facets = Set(analysis.photographyContext.sceneFacets)
        let semanticMatch: Bool
        switch region {
        case .subject:
            semanticMatch = analysis.salientSubjectPriorityConfidence >= 0.54
        case .ground:
            semanticMatch = true
        case .vegetation:
            semanticMatch = !facets.isDisjoint(with: [.forest, .countryRoad, .nature])
        case .water:
            semanticMatch = !facets.isDisjoint(with: [.water, .coast])
        case .architecture:
            semanticMatch = !facets.isDisjoint(with: [.architecture, .city, .street, .interior, .workspace])
        default:
            semanticMatch = false
        }
        guard semanticMatch else { return nil }

        let recognitionConfidence: Float
        switch analysis.sceneRecognitionDiagnostics.status {
        case .recognized:
            recognitionConfidence = max(0.55, analysis.sceneRecognitionDiagnostics.topConfidence)
        case .uncertain:
            recognitionConfidence = 0.48
        case .failed:
            recognitionConfidence = 0.42
        case .notEvaluated:
            recognitionConfidence = 0.58
        }
        let coverageConfidence = min(
            1,
            max(0.42, mask.activeCoverage * 3.2) * mask.qualityAssessment.reliability
        )
        let confidence = min(1, recognitionConfidence * coverageConfidence)
        let resolvedConfidence = region == .subject
            ? min(confidence, analysis.salientSubjectPriorityConfidence)
            : confidence
        let isNight = analysis.photographyContext.lightingConditions.contains(.night)
        let globalReference = analysis.averageLuminance
        let contrastDeficit = max(0, 0.56 - statistics.contrastRange)
        let noiseHeadroom = max(0.32, 1 - analysis.noiseEstimate * 2.5)

        var exposureEV: Float = 0
        var highlightAmount: Float = 1
        var shadowAmount: Float = 0
        var contrast: Float = 1
        var saturation: Float = 1
        var temperatureShift: Float = 0
        var clarity: Float = 0
        let reason: String

        switch region {
        case .subject:
            let desiredSeparation = (0.025 + contrastDeficit * 0.08)
                * analysis.subjectPriorityProfile.confidence
            let targetLuminance = (globalReference + desiredSeparation)
                .clamped(to: isNight ? 0.24...0.4 : 0.34...0.58)
            exposureEV = ((targetLuminance - statistics.averageLuminance) * 0.46 + recipe.subjectExposureEV)
                .clamped(to: -0.06...0.16)
            shadowAmount = ((statistics.shadowRatio - analysis.blackRatio - 0.12) * 0.3 * noiseHeadroom)
                .clamped(to: 0...0.15)
            highlightAmount = (1 - max(0, statistics.highlightRatio - 0.1) * 0.72)
                .clamped(to: 0.82...1)
            contrast = 1 + ((0.54 - statistics.contrastRange) * 0.18)
                .clamped(to: 0...0.095)
            let saturationHeadroom = ((0.4 - statistics.averageSaturation) * 0.16)
                .clamped(to: 0...0.06)
            saturation = isNight ? 1 : 1 + saturationHeadroom
            clarity = min(0.09, max(0.025, recipe.localContrastAmount * 0.72))
            reason = String(
                format: "Vision 显著性确认摄影优先区域；主体亮度 %.1f%% 相对全图 %.1f%%，目标仅建立 %.1f%% 的自然分离，不宣称识别出具体物体。",
                statistics.averageLuminance * 100,
                globalReference * 100,
                desiredSeparation * 100
            )
        case .ground:
            let targetLuminance = (globalReference - (isNight ? 0.035 : 0.02))
                .clamped(to: isNight ? 0.18...0.36 : 0.3...0.56)
            exposureEV = ((targetLuminance - statistics.averageLuminance) * 0.62)
                .clamped(to: -0.07...0.14)
            shadowAmount = ((statistics.shadowRatio - analysis.blackRatio - 0.12) * 0.42 * noiseHeadroom)
                .clamped(to: 0...0.2)
            highlightAmount = (1 - max(0, statistics.highlightRatio - 0.1) * 0.9)
                .clamped(to: 0.76...1)
            contrast = 1 + ((0.56 - statistics.contrastRange) * 0.16)
                .clamped(to: 0...0.075)
            clarity = min(0.075, max(0, recipe.localContrastAmount * 0.55))
            reason = String(
                format: "地面亮度 %.1f%%，按全图 %.1f%% 的相对关系求得目标 %.1f%%；仅恢复可用阴影和前景层次。",
                statistics.averageLuminance * 100,
                globalReference * 100,
                targetLuminance * 100
            )
        case .vegetation:
            let targetLuminance = (globalReference - (isNight ? 0.05 : 0.045))
                .clamped(to: isNight ? 0.16...0.34 : 0.27...0.52)
            exposureEV = ((targetLuminance - statistics.averageLuminance) * 0.48)
                .clamped(to: -0.055...0.105)
            shadowAmount = ((statistics.shadowRatio - analysis.blackRatio - 0.15) * 0.34 * noiseHeadroom)
                .clamped(to: 0...0.16)
            highlightAmount = (1 - max(0, statistics.highlightRatio - 0.12) * 0.75)
                .clamped(to: 0.8...1)
            contrast = 1 + ((0.54 - statistics.contrastRange) * 0.14)
                .clamped(to: 0...0.065)
            let saturationDelta = ((0.3 - statistics.averageSaturation) * 0.24)
                .clamped(to: -0.065...0.075)
            saturation = isNight ? min(1, 1 + saturationDelta) : 1 + saturationDelta
            temperatureShift = 0
            clarity = min(0.065, max(0, recipe.localContrastAmount * 0.46))
            reason = String(
                format: "植被亮度 %.1f%%、饱和度 %.1f%%，相对全图目标 %.1f%%；只按区域余量调整层次，不统一增绿、增黄或强制升温。",
                statistics.averageLuminance * 100,
                statistics.averageSaturation * 100,
                targetLuminance * 100
            )
        case .water:
            let targetLuminance = (globalReference - 0.025)
                .clamped(to: isNight ? 0.2...0.38 : 0.3...0.58)
            exposureEV = ((targetLuminance - statistics.averageLuminance) * 0.28)
                .clamped(to: -0.045...0.065)
            highlightAmount = (1 - max(0, statistics.highlightRatio - 0.08) * 1.3)
                .clamped(to: 0.72...1)
            contrast = 1 + ((0.5 - statistics.contrastRange) * 0.11)
                .clamped(to: 0...0.045)
            saturation = 1 + ((0.27 - statistics.averageSaturation) * 0.16)
                .clamped(to: -0.045...0.05)
            temperatureShift = 0
            clarity = min(0.04, max(0, recipe.localContrastAmount * 0.28))
            reason = String(
                format: "水面亮度 %.1f%%、高光 %.1f%%，相对全图目标 %.1f%%；控制真实反射而不统一染蓝。",
                statistics.averageLuminance * 100,
                statistics.highlightRatio * 100,
                targetLuminance * 100
            )
        case .architecture:
            let profile = analysis.photographyContext.sceneProfile
            let minorBackground = profile.architecturePresence < 0.12
                && profile.urbanArchitectureTendency < 0.45
            if minorBackground {
                exposureEV = statistics.averageLuminance > analysis.averageLuminance ? -0.02 : 0
                highlightAmount = (1 - max(0, statistics.highlightRatio - 0.08) * 0.75)
                    .clamped(to: 0.82...1)
                contrast = 1
                saturation = 0.99
                clarity = 0
                reason = "建筑覆盖较小且 Scene Profile 不支持城市主导，只保护高光并轻度降低背景竞争，不把建筑强化成主体。"
            } else {
                let targetLuminance = globalReference
                    .clamped(to: isNight ? 0.2...0.4 : 0.34...0.58)
                exposureEV = ((targetLuminance - statistics.averageLuminance) * 0.4)
                    .clamped(to: -0.06...0.09)
                highlightAmount = (1 - max(0, statistics.highlightRatio - 0.06) * 1.25)
                    .clamped(to: 0.7...1)
                shadowAmount = ((statistics.shadowRatio - 0.2) * 0.28)
                    .clamped(to: 0...0.13)
                contrast = 1 + ((0.6 - statistics.contrastRange) * 0.16)
                    .clamped(to: 0...0.07)
                clarity = min(0.075, max(0, recipe.localContrastAmount * 0.5))
                reason = String(
                    format: "建筑权重达到执行阈值；区域亮度 %.1f%% 相对全图 %.1f%%，按高光与结构对比增强线条和材质。",
                    statistics.averageLuminance * 100,
                    globalReference * 100
                )
            }
        default:
            return nil
        }

        let regionalResponse = min(
            1.18,
            max(
                0.72,
                0.72 + (recipe.luminanceMaskStrength * 0.42) + (recipe.localContrastAmount * 1.5)
            )
        )
        let exposureLimit: ClosedRange<Float> = region == .subject ? -0.16...0.16 : -0.14...0.14
        let clarityLimit: Float = region == .subject ? 0.09 : 0.075
        let contrastLimit: Float = region == .subject ? 0.095 : 0.075
        let scaled = RegionalPixelAdjustment(
            region: region,
            exposureEV: (exposureEV * resolvedConfidence * regionalResponse).clamped(to: exposureLimit),
            highlightAmount: max(0.65, 1 - ((1 - highlightAmount) * resolvedConfidence * regionalResponse)),
            shadowAmount: min(0.2, shadowAmount * resolvedConfidence * regionalResponse),
            contrast: 1 + min(contrastLimit, (contrast - 1) * resolvedConfidence * regionalResponse),
            saturation: 1 + ((saturation - 1) * resolvedConfidence),
            temperatureShift: temperatureShift * resolvedConfidence,
            clarity: min(clarityLimit, clarity * resolvedConfidence * regionalResponse),
            confidence: resolvedConfidence,
            reason: reason,
            fallback: "蒙版或置信度不足时跳过该区域，仅保留全局实测影调处理。"
        )
        return scaled.isActive ? scaled : nil
    }

    var isActive: Bool {
        abs(exposureEV) > 0.003
            || highlightAmount < 0.997
            || shadowAmount > 0.003
            || abs(contrast - 1) > 0.003
            || abs(saturation - 1) > 0.003
            || abs(temperatureShift) > 1
            || clarity > 0.003
    }

    var traceSummary: String {
        String(
            format: "%@ confidence=%.2f EV=%+.3f highlights=%.3f shadows=%.3f contrast=%.3f saturation=%.3f temp=%+.0f clarity=%.3f",
            region.rawValue,
            confidence,
            exposureEV,
            highlightAmount,
            shadowAmount,
            contrast,
            saturation,
            temperatureShift,
            clarity
        )
    }
}

enum CinematicColorGradeMode: String, Equatable, Sendable {
    /// Existing production/B mathematics. Do not change its pixel semantics.
    case legacy
    /// PT-AESTHETIC-012 measured cool-cinematic separation.
    case measuredCoolCinematic
}

struct AutomaticEditingRecipe: Equatable, Sendable {
    var exposureEV: Float
    var highlightAmount: Float
    var shadowAmount: Float
    var brightness: Float
    var contrast: Float
    var blackPoint: Float
    var cinematicIntensity: CinematicIntensity
    var cinematicToneStyle: CinematicToneStyle
    var shadowRollOff: Float
    var lowerMidtoneLift: Float
    var midtoneBias: Float
    var upperMidtoneSeparation: Float
    var highlightRollOff: Float
    var whitePoint: Float
    var localContrastAmount: Float
    var saturation: Float
    var vibrance: Float
    var temperatureShift: Float
    var tintShift: Float
    var toneCurveAmount: Float
    var toneCurveStyle: ToneCurveStyle
    var shadowCoolAmount: Float
    var midtoneCoolAmount: Float
    var midtoneWarmAmount: Float
    var highlightWarmAmount: Float
    var colorGradeIntensity: Float
    var colorContrast: Float
    var cinematicColorGradeMode: CinematicColorGradeMode
    var neutralHighlightProtection: Float
    var noiseReductionAmount: Float
    var sharpeningAmount: Float
    var skinTextureProtection: Float
    var vignetteIntensity: Float
    var subjectExposureEV: Float
    var faceExposureEV: Float
    var skyExposureEV: Float
    var skyHighlightAmount: Float
    var skySaturation: Float
    var grainAmount: Float
    var bloomIntensity: Float
    var halationIntensity: Float
    var highlightGlowThreshold: Float
    var backgroundSeparation: Float
    var hsl: ProfessionalHSLAdjustment
    var shadowZoneExposureEV: Float
    var highlightZoneExposureEV: Float
    var luminanceMaskStrength: Float
    /// Task 2-A professional controls. Defaults are strict identity; the formal
    /// B solver enables them only when current-image evidence supports it.
    var rgbCurves: ProfessionalRGBCurves = .identity
    var tonalColorGrade: ProfessionalTonalColorGrade = .neutral

    static let naturalEnhancement = AutomaticEditingRecipe(
        exposureEV: 0.0,
        highlightAmount: 1.0,
        shadowAmount: 0.0,
        brightness: 0.0,
        contrast: 1.0,
        blackPoint: 0.0,
        cinematicIntensity: .natural,
        cinematicToneStyle: .natural,
        shadowRollOff: 0.0,
        lowerMidtoneLift: 0.0,
        midtoneBias: 0.0,
        upperMidtoneSeparation: 0.0,
        highlightRollOff: 0.0,
        whitePoint: 1.0,
        localContrastAmount: 0.0,
        saturation: 1.0,
        vibrance: 0.0,
        temperatureShift: 0.0,
        tintShift: 0.0,
        toneCurveAmount: 0.0,
        toneCurveStyle: .neutral,
        shadowCoolAmount: 0.0,
        midtoneCoolAmount: 0.0,
        midtoneWarmAmount: 0.0,
        highlightWarmAmount: 0.0,
        colorGradeIntensity: 0.0,
        colorContrast: 0.0,
        cinematicColorGradeMode: .legacy,
        neutralHighlightProtection: 0.0,
        noiseReductionAmount: 0.0,
        sharpeningAmount: 0.0,
        skinTextureProtection: 0.0,
        vignetteIntensity: 0.0,
        subjectExposureEV: 0.0,
        faceExposureEV: 0.0,
        skyExposureEV: 0.0,
        skyHighlightAmount: 1.0,
        skySaturation: 1.0,
        grainAmount: 0.0,
        bloomIntensity: 0.0,
        halationIntensity: 0.0,
        highlightGlowThreshold: 0.92,
        backgroundSeparation: 0.0,
        hsl: .neutral,
        shadowZoneExposureEV: 0,
        highlightZoneExposureEV: 0,
        luminanceMaskStrength: 0
    )

    static let safeFallback = AutomaticEditingRecipe(
        exposureEV: 0.0,
        highlightAmount: 0.92,
        shadowAmount: 0.08,
        brightness: 0.0,
        contrast: 1.01,
        blackPoint: 0.0,
        cinematicIntensity: .natural,
        cinematicToneStyle: .natural,
        shadowRollOff: 0.08,
        lowerMidtoneLift: 0.005,
        midtoneBias: 0.0,
        upperMidtoneSeparation: 0.01,
        highlightRollOff: 0.08,
        whitePoint: 0.985,
        localContrastAmount: 0.04,
        saturation: 1.0,
        vibrance: 0.03,
        temperatureShift: 0.0,
        tintShift: 0.0,
        toneCurveAmount: 0.08,
        toneCurveStyle: .softHighlights,
        shadowCoolAmount: 0.0,
        midtoneCoolAmount: 0.0,
        midtoneWarmAmount: 0.0,
        highlightWarmAmount: 0.0,
        colorGradeIntensity: 0.0,
        colorContrast: 0.0,
        cinematicColorGradeMode: .legacy,
        neutralHighlightProtection: 0.0,
        noiseReductionAmount: 0.006,
        sharpeningAmount: 0.08,
        skinTextureProtection: 0.0,
        vignetteIntensity: 0.0,
        subjectExposureEV: 0.0,
        faceExposureEV: 0.0,
        skyExposureEV: 0.0,
        skyHighlightAmount: 1.0,
        skySaturation: 1.0,
        grainAmount: 0.0,
        bloomIntensity: 0.0,
        halationIntensity: 0.0,
        highlightGlowThreshold: 0.95,
        backgroundSeparation: 0.0,
        hsl: .neutral,
        shadowZoneExposureEV: 0.04,
        highlightZoneExposureEV: -0.04,
        luminanceMaskStrength: 0.35
    )

    func clamped() -> AutomaticEditingRecipe {
        AutomaticEditingRecipe(
            exposureEV: exposureEV.clamped(to: -0.35...0.35),
            highlightAmount: highlightAmount.clamped(to: 0.32...1.0),
            shadowAmount: shadowAmount.clamped(to: 0.0...0.68),
            brightness: brightness.clamped(to: -0.06...0.06),
            contrast: contrast.clamped(to: 0.96...1.14),
            blackPoint: blackPoint.clamped(to: 0.0...0.035),
            cinematicIntensity: cinematicIntensity,
            cinematicToneStyle: cinematicToneStyle,
            shadowRollOff: shadowRollOff.clamped(to: 0.0...1.0),
            lowerMidtoneLift: lowerMidtoneLift.clamped(to: -0.08...0.12),
            midtoneBias: midtoneBias.clamped(to: -0.08...0.08),
            upperMidtoneSeparation: upperMidtoneSeparation.clamped(to: -0.06...0.1),
            highlightRollOff: highlightRollOff.clamped(to: 0.0...1.0),
            whitePoint: whitePoint.clamped(to: 0.88...1.0),
            localContrastAmount: localContrastAmount.clamped(to: 0.0...0.28),
            // PT-AUTOCOLOR-002: keep a technical floor, but do not erase a
            // measured colour-safety correction.  The former 0.96 floor
            // turned every requested 0.72...0.95 desaturation back into a
            // near-neutral micro edit, so a rendered oversaturation or colour
            // cast could not be corrected on the second pass.
            saturation: saturation.clamped(to: 0.72...1.08),
            vibrance: vibrance.clamped(to: 0.0...0.32),
            temperatureShift: temperatureShift.clamped(to: -600.0...600.0),
            tintShift: tintShift.clamped(to: -15.0...15.0),
            toneCurveAmount: toneCurveAmount.clamped(to: 0.0...1.0),
            toneCurveStyle: toneCurveStyle,
            shadowCoolAmount: shadowCoolAmount.clamped(to: 0.0...1.0),
            midtoneCoolAmount: midtoneCoolAmount.clamped(to: 0.0...1.0),
            midtoneWarmAmount: midtoneWarmAmount.clamped(to: 0.0...1.0),
            highlightWarmAmount: highlightWarmAmount.clamped(to: 0.0...1.0),
            colorGradeIntensity: colorGradeIntensity.clamped(to: 0.0...1.0),
            colorContrast: colorContrast.clamped(to: 0.0...0.5),
            cinematicColorGradeMode: cinematicColorGradeMode,
            neutralHighlightProtection: neutralHighlightProtection.clamped(to: 0.0...1.0),
            noiseReductionAmount: noiseReductionAmount.clamped(to: 0.0...0.06),
            sharpeningAmount: sharpeningAmount.clamped(to: 0.0...0.22),
            skinTextureProtection: skinTextureProtection.clamped(to: 0.0...0.8),
            vignetteIntensity: vignetteIntensity.clamped(to: 0.0...0.35),
            subjectExposureEV: subjectExposureEV.clamped(to: 0.0...0.3),
            faceExposureEV: faceExposureEV.clamped(to: 0.0...0.42),
            skyExposureEV: skyExposureEV.clamped(to: -0.2...0.08),
            skyHighlightAmount: skyHighlightAmount.clamped(to: 0.4...1.0),
            skySaturation: skySaturation.clamped(to: 0.96...1.08),
            grainAmount: grainAmount.clamped(to: 0.0...0.12),
            bloomIntensity: bloomIntensity.clamped(to: 0.0...0.025),
            halationIntensity: halationIntensity.clamped(to: 0.0...0.012),
            highlightGlowThreshold: highlightGlowThreshold.clamped(to: 0.84...0.98),
            backgroundSeparation: backgroundSeparation.clamped(to: 0.0...0.18),
            hsl: hsl.clamped(),
            shadowZoneExposureEV: shadowZoneExposureEV.clamped(to: 0.0...0.22),
            highlightZoneExposureEV: highlightZoneExposureEV.clamped(to: -0.24...0.0),
            luminanceMaskStrength: luminanceMaskStrength.clamped(to: 0.0...1.0),
            rgbCurves: rgbCurves.clamped(),
            tonalColorGrade: tonalColorGrade.clamped()
        )
    }

    var traceSummary: String {
        let base = String(
            format: "tone=%@/%.3f cinematic=%@/%@ exposure=%.3f highlight=%.3f shadow=%.3f contrast=%.3f saturation=%.3f vibrance=%.3f wb=%.0f/%.2f grade=%@/%.3f/shadow%.3f/midCool%.3f/midWarm%.3f/highlight%.3f/neutralProtect%.3f hsl=o%.3f,y%.3f,g%.3f,c%.3f,b%.3f local=subject%.3f,face%.3f,sky%.3f/%.3f/%.3f detail=%.3f/%.3f",
            toneCurveStyle.rawValue,
            toneCurveAmount,
            cinematicIntensity.rawValue,
            cinematicToneStyle.rawValue,
            exposureEV,
            highlightAmount,
            shadowAmount,
            contrast,
            saturation,
            vibrance,
            temperatureShift,
            tintShift,
            cinematicColorGradeMode.rawValue,
            colorGradeIntensity,
            shadowCoolAmount,
            midtoneCoolAmount,
            midtoneWarmAmount,
            highlightWarmAmount,
            neutralHighlightProtection,
            hsl.orangeSaturation,
            hsl.yellowSaturation,
            hsl.greenSaturation,
            hsl.cyanSaturation,
            hsl.blueSaturation,
            subjectExposureEV,
            faceExposureEV,
            skyExposureEV,
            skyHighlightAmount,
            skySaturation,
            noiseReductionAmount,
            sharpeningAmount
        )
        let rgb = rgbCurves.isIdentity
            ? "identity"
            : String(
                format: "i%.3f:R[%@]:G[%@]:B[%@]",
                rgbCurves.intensity,
                rgbCurves.red.anchors.map { String(format: "%.3f", $0) }.joined(separator: ","),
                rgbCurves.green.anchors.map { String(format: "%.3f", $0) }.joined(separator: ","),
                rgbCurves.blue.anchors.map { String(format: "%.3f", $0) }.joined(separator: ",")
            )
        let grade = tonalColorGrade.isNeutral
            ? "neutral"
            : String(
                format: "S[%+.3f,%+.3f,%+.3f]@%.3f/M[%+.3f,%+.3f,%+.3f]@%.3f/H[%+.3f,%+.3f,%+.3f]@%.3f/neutral%.3f/highlight%.3f",
                tonalColorGrade.shadows.red,
                tonalColorGrade.shadows.green,
                tonalColorGrade.shadows.blue,
                tonalColorGrade.shadows.amount,
                tonalColorGrade.midtones.red,
                tonalColorGrade.midtones.green,
                tonalColorGrade.midtones.blue,
                tonalColorGrade.midtones.amount,
                tonalColorGrade.highlights.red,
                tonalColorGrade.highlights.green,
                tonalColorGrade.highlights.blue,
                tonalColorGrade.highlights.amount,
                tonalColorGrade.neutralChromaProtection,
                tonalColorGrade.highlightNeutralProtection
            )
        return base + String(
            format: " hsl8=%@/r%.3f/o%.3f/y%.3f/g%.3f/c%.3f/b%.3f/p%.3f/m%.3f rgbCurves=%@ tonalGrade=%@",
            hsl.mathMode.rawValue,
            hsl.redSaturation,
            hsl.orangeSaturation,
            hsl.yellowSaturation,
            hsl.greenSaturation,
            hsl.cyanSaturation,
            hsl.blueSaturation,
            hsl.purpleSaturation,
            hsl.magentaSaturation,
            rgb,
            grade
        )
    }
}

enum ManualRenderingBoundary: String, Equatable, Sendable {
    case productSafe
    case inverseResearch
}

extension AutomaticEditingRecipe {
    /// Machine-readable limiter evidence for D diagnostics. Only values that
    /// actually changed are emitted, so a later ZIP can distinguish the solver
    /// request from reliability, safety, portrait and product-bound limits.
    func lifecycleChanges(from previous: AutomaticEditingRecipe) -> [String] {
        var result: [String] = []
        func append(_ key: String, _ old: Float, _ new: Float) {
            guard abs(old - new) > 0.000_01 else { return }
            result.append(String(format: "%@:%+.5f->%+.5f", key, old, new))
        }
        append("exposureEV", previous.exposureEV, exposureEV)
        append("highlights", previous.highlightAmount, highlightAmount)
        append("shadows", previous.shadowAmount, shadowAmount)
        append("brightness", previous.brightness, brightness)
        append("contrast", previous.contrast, contrast)
        append("blackPoint", previous.blackPoint, blackPoint)
        append("whitePoint", previous.whitePoint, whitePoint)
        append("lowerMidtone", previous.lowerMidtoneLift, lowerMidtoneLift)
        append("midtoneBias", previous.midtoneBias, midtoneBias)
        append("upperMidtone", previous.upperMidtoneSeparation, upperMidtoneSeparation)
        append("toneCurve", previous.toneCurveAmount, toneCurveAmount)
        append("localContrast", previous.localContrastAmount, localContrastAmount)
        append("temperature", previous.temperatureShift, temperatureShift)
        append("tint", previous.tintShift, tintShift)
        append("saturation", previous.saturation, saturation)
        append("vibrance", previous.vibrance, vibrance)
        append("colorGradeIntensity", previous.colorGradeIntensity, colorGradeIntensity)
        append("shadowCool", previous.shadowCoolAmount, shadowCoolAmount)
        append("midtoneCool", previous.midtoneCoolAmount, midtoneCoolAmount)
        append("midtoneWarm", previous.midtoneWarmAmount, midtoneWarmAmount)
        append("highlightWarm", previous.highlightWarmAmount, highlightWarmAmount)
        append("neutralHighlightProtection", previous.neutralHighlightProtection, neutralHighlightProtection)
        if previous.cinematicColorGradeMode != cinematicColorGradeMode {
            result.append("cinematicColorGradeMode:\(previous.cinematicColorGradeMode.rawValue)->\(cinematicColorGradeMode.rawValue)")
        }
        append("yellowSaturation", previous.hsl.yellowSaturation, hsl.yellowSaturation)
        append("yellowLuminance", previous.hsl.yellowLuminance, hsl.yellowLuminance)
        append("greenSaturation", previous.hsl.greenSaturation, hsl.greenSaturation)
        append("greenLuminance", previous.hsl.greenLuminance, hsl.greenLuminance)
        if previous.hsl.mathMode != hsl.mathMode {
            result.append("hslMathMode:\(previous.hsl.mathMode.rawValue)->\(hsl.mathMode.rawValue)")
        }
        append("skyExposureEV", previous.skyExposureEV, skyExposureEV)
        append("skyHighlights", previous.skyHighlightAmount, skyHighlightAmount)
        append("subjectExposureEV", previous.subjectExposureEV, subjectExposureEV)
        append("backgroundSeparation", previous.backgroundSeparation, backgroundSeparation)
        append("noiseReduction", previous.noiseReductionAmount, noiseReductionAmount)
        append("sharpening", previous.sharpeningAmount, sharpeningAmount)
        append("rgbCurveIntensity", previous.rgbCurves.intensity, rgbCurves.intensity)
        append("tonalShadowAmount", previous.tonalColorGrade.shadows.amount, tonalColorGrade.shadows.amount)
        append("tonalMidtoneAmount", previous.tonalColorGrade.midtones.amount, tonalColorGrade.midtones.amount)
        append("tonalHighlightAmount", previous.tonalColorGrade.highlights.amount, tonalColorGrade.highlights.amount)
        return result.isEmpty ? ["unchanged"] : result
    }
}

/// Explicit mask-backed controls for M and inverse-renderer diagnostics.  They
/// are never constructed from a scene label and never enter the production B
/// recipe.  A luminance interval can protect deep shadows and bright neutrals
/// even when the semantic mask covers both.
struct ManualRegionalToneAdjustment: Equatable, Sendable {
    let region: TreatmentRegion
    var exposureEV: Float = 0
    var highlightAmount: Float = 1
    var shadowAmount: Float = 0
    var blackPoint: Float = 0
    var shadowRollOff: Float = 0
    var lowerMidtoneLift: Float = 0
    var midtoneBias: Float = 0
    var upperMidtoneSeparation: Float = 0
    var highlightRollOff: Float = 0
    var whitePoint: Float = 1
    var contrast: Float = 1
    var saturation: Float = 1
    var hsl: ProfessionalHSLAdjustment = .neutral
    var luminanceLowerBound: Float = 0
    var luminanceUpperBound: Float = 1
    var luminanceFeather: Float = 0.08

    func diagnosticClamped() -> ManualRegionalToneAdjustment {
        let lower = luminanceLowerBound.clamped(to: 0...0.92)
        let upper = max(lower + 0.04, luminanceUpperBound.clamped(to: 0.08...1))
        return ManualRegionalToneAdjustment(
            region: region,
            exposureEV: exposureEV.clamped(to: -1...0.5),
            highlightAmount: highlightAmount.clamped(to: 0.2...1),
            shadowAmount: shadowAmount.clamped(to: 0...0.55),
            blackPoint: blackPoint.clamped(to: 0...0.08),
            shadowRollOff: shadowRollOff.clamped(to: -0.12...0.35),
            lowerMidtoneLift: lowerMidtoneLift.clamped(to: -0.24...0.2),
            midtoneBias: midtoneBias.clamped(to: -0.28...0.2),
            upperMidtoneSeparation: upperMidtoneSeparation.clamped(to: -0.2...0.2),
            highlightRollOff: highlightRollOff.clamped(to: 0...0.55),
            whitePoint: whitePoint.clamped(to: 0.72...1),
            contrast: contrast.clamped(to: 0.8...1.3),
            saturation: saturation.clamped(to: 0.7...1.3),
            hsl: hsl.diagnosticRendererClamped(),
            luminanceLowerBound: lower,
            luminanceUpperBound: min(1, upper),
            luminanceFeather: luminanceFeather.clamped(to: 0.02...0.24)
        )
    }

    var isNeutral: Bool {
        abs(exposureEV) <= 0.0001
            && abs(highlightAmount - 1) <= 0.0001
            && abs(shadowAmount) <= 0.0001
            && abs(blackPoint) <= 0.0001
            && abs(shadowRollOff) <= 0.0001
            && abs(lowerMidtoneLift) <= 0.0001
            && abs(midtoneBias) <= 0.0001
            && abs(upperMidtoneSeparation) <= 0.0001
            && abs(highlightRollOff) <= 0.0001
            && abs(whitePoint - 1) <= 0.0001
            && abs(contrast - 1) <= 0.0001
            && abs(saturation - 1) <= 0.0001
            && hsl == .neutral
    }
}

/// Explicit developer-supplied controls for the diagnostic M path. These values
/// are never selected from a scene label and are never used by the production B
/// path. Keeping the input separate from `AutomaticEditingRecipe` makes it clear
/// whether a pixel change came from a human control test or the automatic solver.
struct ManualPhotographyParameters: Equatable, Sendable {
    let identifier: String
    var renderingBoundary: ManualRenderingBoundary = .productSafe
    var cinematicIntensity: CinematicIntensity = .natural
    var exposureEV: Float = 0
    var highlightAmount: Float = 1
    var shadowAmount: Float = 0
    var brightness: Float = 0
    var contrast: Float = 1
    var blackPoint: Float = 0
    var whitePoint: Float = 1
    var shadowRollOff: Float = 0
    var lowerMidtoneLift: Float = 0
    var midtoneBias: Float = 0
    var upperMidtoneSeparation: Float = 0
    var highlightRollOff: Float = 0
    var temperatureShift: Float = 0
    var tintShift: Float = 0
    var saturation: Float = 1
    var vibrance: Float = 0
    var toneCurveAmount: Float = 0
    var toneCurveStyle: ToneCurveStyle = .neutral
    var localContrastAmount: Float = 0
    var skyExposureEV: Float = 0
    var skyHighlightAmount: Float = 1
    var skySaturation: Float = 1
    var shadowZoneExposureEV: Float = 0
    var highlightZoneExposureEV: Float = 0
    var luminanceMaskStrength: Float = 0
    var hsl: ProfessionalHSLAdjustment = .neutral
    var rgbCurves: ProfessionalRGBCurves = .identity
    var tonalColorGrade: ProfessionalTonalColorGrade = .neutral
    var noiseReductionAmount: Float = 0
    var sharpeningAmount: Float = 0
    var regionalToneAdjustments: [ManualRegionalToneAdjustment] = []
    /// Diagnostic-only arbitrary master curve. The production B recipe does not
    /// expose or read this field. It exists so PT-LEARN-007 can execute the same
    /// ordered contract on real Core Image pixels as the Windows ORACLE.
    var masterCurve: SevenPointChannelCurve? = nil
    /// An ORACLE contract must remain immutable after rendering. A quality
    /// failure is evidence, not permission to silently produce different pixels.
    var allowsMeasuredSafetyCorrection: Bool = true

    var executionContractSummary: String {
        let master = masterCurve?.anchors.map { String(format: "%.6f", $0) }
            .joined(separator: ",") ?? "identity"
        return "id=\(identifier);rule=PT-LEARN-007;order=linear_exposure>encoded_master_curve>encoded_rgb_curves>perceptual_hsl>three_way_grade>regional_linear_adjustments;master=[\(master)];safetyCorrection=\(allowsMeasuredSafetyCorrection ? "allowed" : "disabled_contract_immutable")"
    }

    func makeRecipe() -> AutomaticEditingRecipe {
        var recipe = AutomaticEditingRecipe.naturalEnhancement
        // Do not inherit any hidden look from the automatic baseline.  M is a
        // renderer probe: every pixel-affecting value not exposed above must be
        // reset explicitly so a future change to `naturalEnhancement` cannot
        // contaminate a one-control-at-a-time measurement.
        recipe.cinematicIntensity = cinematicIntensity
        recipe.cinematicToneStyle = .natural
        recipe.shadowRollOff = 0
        recipe.lowerMidtoneLift = 0
        recipe.midtoneBias = 0
        recipe.upperMidtoneSeparation = 0
        recipe.highlightRollOff = 0
        recipe.shadowCoolAmount = 0
        recipe.midtoneCoolAmount = 0
        recipe.midtoneWarmAmount = 0
        recipe.highlightWarmAmount = 0
        recipe.colorGradeIntensity = 0
        recipe.colorContrast = 0
        recipe.cinematicColorGradeMode = .legacy
        recipe.neutralHighlightProtection = 0
        recipe.skinTextureProtection = 0
        recipe.vignetteIntensity = 0
        recipe.subjectExposureEV = 0
        recipe.faceExposureEV = 0
        recipe.skyExposureEV = skyExposureEV
        recipe.skyHighlightAmount = skyHighlightAmount
        recipe.skySaturation = skySaturation
        recipe.grainAmount = 0
        recipe.bloomIntensity = 0
        recipe.halationIntensity = 0
        recipe.highlightGlowThreshold = 0.92
        recipe.backgroundSeparation = 0
        recipe.exposureEV = exposureEV
        recipe.highlightAmount = highlightAmount
        recipe.shadowAmount = shadowAmount
        recipe.brightness = brightness
        recipe.contrast = contrast
        recipe.blackPoint = blackPoint
        recipe.whitePoint = whitePoint
        recipe.shadowRollOff = shadowRollOff
        recipe.lowerMidtoneLift = lowerMidtoneLift
        recipe.midtoneBias = midtoneBias
        recipe.upperMidtoneSeparation = upperMidtoneSeparation
        recipe.highlightRollOff = highlightRollOff
        recipe.temperatureShift = temperatureShift
        recipe.tintShift = tintShift
        recipe.saturation = saturation
        recipe.vibrance = vibrance
        recipe.toneCurveAmount = toneCurveAmount
        recipe.toneCurveStyle = toneCurveStyle
        recipe.localContrastAmount = localContrastAmount
        recipe.shadowZoneExposureEV = shadowZoneExposureEV
        recipe.highlightZoneExposureEV = highlightZoneExposureEV
        recipe.luminanceMaskStrength = luminanceMaskStrength
        recipe.hsl = hsl
        recipe.rgbCurves = rgbCurves
        recipe.tonalColorGrade = tonalColorGrade
        recipe.noiseReductionAmount = noiseReductionAmount
        recipe.sharpeningAmount = sharpeningAmount
        let requested = recipe
        recipe = recipe.clamped()
        guard renderingBoundary == .inverseResearch else { return recipe }

        // Diagnostic-only boundary. These values are intentionally not used by
        // `AutomaticEditingRecipe.clamped()` and therefore cannot broaden B/D.
        recipe.exposureEV = requested.exposureEV.clamped(to: -1.2...0.6)
        recipe.brightness = requested.brightness.clamped(to: -0.15...0.12)
        recipe.contrast = requested.contrast.clamped(to: 0.8...1.35)
        recipe.blackPoint = requested.blackPoint.clamped(to: 0...0.1)
        recipe.shadowRollOff = requested.shadowRollOff.clamped(to: -0.12...1)
        recipe.lowerMidtoneLift = requested.lowerMidtoneLift.clamped(to: -0.25...0.25)
        recipe.midtoneBias = requested.midtoneBias.clamped(to: -0.28...0.2)
        recipe.upperMidtoneSeparation = requested.upperMidtoneSeparation.clamped(to: -0.2...0.25)
        recipe.highlightRollOff = requested.highlightRollOff.clamped(to: 0...1)
        recipe.whitePoint = requested.whitePoint.clamped(to: 0.7...1)
        recipe.saturation = requested.saturation.clamped(to: 0.75...1.35)
        recipe.hsl = requested.hsl.diagnosticRendererClamped()
        recipe.rgbCurves = requested.rgbCurves.clamped()
        recipe.tonalColorGrade = requested.tonalColorGrade.clamped()
        return recipe
    }

    /// PT-QA-003 diagnostic-only response to measured rendering failures.  The
    /// caller supplies actual quality evidence; no threshold is changed here.
    /// B/D never call this method.
    func safetyAdjustedForMeasuredRisks(
        tooHarsh: Bool,
        crushedShadows: Bool,
        abnormalBlackCoverage: Bool,
        neutralLuminanceShift: Float?,
        neutralColorDrift: Bool,
        localMaskBoundaryArtifact: Bool
    ) -> ManualPhotographyParameters {
        var corrected = self
        if tooHarsh || crushedShadows || abnormalBlackCoverage {
            corrected.cinematicIntensity = .standard
            corrected.contrast = 1 + (contrast - 1) * 0.56
            corrected.lowerMidtoneLift = lowerMidtoneLift * 0.62
            corrected.midtoneBias = midtoneBias * 0.60
            corrected.shadowRollOff = max(shadowRollOff, 0.045)
            corrected.shadowAmount = max(shadowAmount, 0.055)
        }
        if let neutralLuminanceShift, neutralLuminanceShift < -0.055 {
            let requiredRecovery = -0.055 - neutralLuminanceShift
            corrected.exposureEV += min(0.26, requiredRecovery * 1.35)
            corrected.brightness += min(0.025, requiredRecovery * 0.18)
            corrected.saturation = 1 + (saturation - 1) * 0.62
        }
        if neutralColorDrift {
            corrected.saturation = 1 + (corrected.saturation - 1) * 0.65
            corrected.temperatureShift *= 0.5
            corrected.tintShift *= 0.5
            corrected.rgbCurves.intensity *= 0.72
            corrected.tonalColorGrade.shadows.amount *= 0.62
            corrected.tonalColorGrade.midtones.amount *= 0.62
            corrected.tonalColorGrade.highlights.amount *= 0.55
        }

        let boundaryScale: Float = localMaskBoundaryArtifact ? 0.68 : 0.78
        corrected.regionalToneAdjustments = regionalToneAdjustments.map { requested in
            var regional = requested
            regional.exposureEV *= boundaryScale
            regional.lowerMidtoneLift *= boundaryScale
            regional.midtoneBias *= boundaryScale
            regional.upperMidtoneSeparation *= boundaryScale
            regional.blackPoint *= 0.5
            regional.contrast = 1 + (regional.contrast - 1) * boundaryScale
            regional.saturation = 1 + (regional.saturation - 1) * 0.72
            regional.luminanceLowerBound = max(0.12, regional.luminanceLowerBound)
            regional.luminanceUpperBound = min(0.86, regional.luminanceUpperBound)
            regional.luminanceFeather = max(0.16, regional.luminanceFeather)
            if regional.exposureEV < -0.08 {
                regional.shadowAmount = max(regional.shadowAmount, 0.07)
                regional.shadowRollOff = max(regional.shadowRollOff, 0.035)
            }
            if regional.region == .sky {
                regional.luminanceLowerBound = max(0.5, regional.luminanceLowerBound)
                regional.luminanceUpperBound = 1
            }
            return regional.diagnosticClamped()
        }
        return corrected
    }

    /// A deliberately declared control combination for renderer verification.
    /// It is not an aesthetic preset and is only enabled for diagnostic imports.
    static let rendererVerification: ManualPhotographyParameters = {
        var measuredColorExpression = ProfessionalHSLAdjustment.neutral
        measuredColorExpression.orangeSaturation = 0.028
        measuredColorExpression.yellowSaturation = 0.065
        measuredColorExpression.yellowLuminance = 0.014
        measuredColorExpression.greenSaturation = -0.025
        measuredColorExpression.greenLuminance = -0.004
        return ManualPhotographyParameters(
        identifier: "manual-spatial-color-expression-v4-safe-depth",
        exposureEV: -0.01,
        highlightAmount: 0.76,
        shadowAmount: 0.14,
        contrast: 1.005,
        blackPoint: 0,
        whitePoint: 0.99,
        saturation: 0.99,
        vibrance: 0.025,
        toneCurveAmount: 0.085,
        toneCurveStyle: .softHighlights,
        localContrastAmount: 0.018,
        skyExposureEV: -0.04,
        skyHighlightAmount: 0.72,
        skySaturation: 0.99,
        shadowZoneExposureEV: 0.055,
        highlightZoneExposureEV: -0.065,
        luminanceMaskStrength: 0.48,
        hsl: measuredColorExpression,
        noiseReductionAmount: 0.012,
        sharpeningAmount: 0.015
        )
    }()

    /// Exact A/T inverse-solver expression probe. It is intentionally isolated
    /// from B/D and exists only to compare Windows R3-W with Core Image R3-I.
    static let inverseR3Verification: ManualPhotographyParameters = {
        var fittedHSL = ProfessionalHSLAdjustment.neutral
        fittedHSL.orangeHue = 0.0581306
        fittedHSL.yellowHue = -0.0284173
        fittedHSL.yellowLuminance = 0.25
        fittedHSL.greenHue = -0.0204436
        fittedHSL.greenLuminance = -0.2
        return ManualPhotographyParameters(
            identifier: "inverse-r3-core-image-expression-v3-ci-cube-faithful",
            renderingBoundary: .inverseResearch,
            cinematicIntensity: .dramatic,
            exposureEV: -0.5606130,
            brightness: 0.0464275,
            contrast: 1.2665886,
            blackPoint: 0.0000014,
            whitePoint: 0.9999971,
            shadowRollOff: 0,
            lowerMidtoneLift: -0.1260555,
            midtoneBias: -0.25,
            highlightRollOff: 0.0000039,
            saturation: 1.1606786,
            hsl: fittedHSL,
            regionalToneAdjustments: [
                ManualRegionalToneAdjustment(
                    region: .ground,
                    exposureEV: -1,
                    contrast: 1.0289750,
                    saturation: 0.8792687
                ),
                ManualRegionalToneAdjustment(
                    region: .vegetation,
                    exposureEV: 0.3315822,
                    contrast: 0.9896702,
                    saturation: 0.9980755
                ),
                ManualRegionalToneAdjustment(
                    region: .sky,
                    exposureEV: 0.0570545,
                    contrast: 0.99999,
                    saturation: 1.2896523
                ),
                ManualRegionalToneAdjustment(
                    region: .architecture,
                    exposureEV: 0.0346182,
                    contrast: 1.0123817,
                    saturation: 0.8327602
                )
            ]
        )
    }()

    /// Task 2-A renderer-expression probe. This is a declared manual look used
    /// only for diagnostic imports to prove that the production Core Image
    /// operators can express filmic tone and colour relationships. It is not
    /// selected by a scene label and is never used by B or automatic D/V2.
    static let task2ACinematicExpression: ManualPhotographyParameters = {
        var hsl = ProfessionalHSLAdjustment.neutral
        hsl.mathMode = .perceptualHSL
        hsl.redSaturation = -0.035
        hsl.orangeHue = -0.006
        hsl.orangeSaturation = 0.055
        hsl.orangeLuminance = 0.008
        hsl.yellowHue = -0.012
        hsl.yellowSaturation = 0.105
        hsl.yellowLuminance = 0.012
        hsl.greenHue = 0.008
        hsl.greenSaturation = -0.105
        hsl.greenLuminance = -0.018
        hsl.cyanSaturation = -0.055
        hsl.blueSaturation = -0.045
        hsl.purpleSaturation = -0.035
        hsl.magentaSaturation = -0.030

        let rgbCurves = ProfessionalRGBCurves(
            red: SevenPointChannelCurve(
                black: 0, shadow: 0.077, lowerMidtone: 0.215,
                midtone: 0.496, upperMidtone: 0.724,
                highlight: 0.902, white: 1
            ),
            green: SevenPointChannelCurve(
                black: 0, shadow: 0.081, lowerMidtone: 0.221,
                midtone: 0.500, upperMidtone: 0.720,
                highlight: 0.900, white: 1
            ),
            blue: SevenPointChannelCurve(
                black: 0.003, shadow: 0.087, lowerMidtone: 0.231,
                midtone: 0.505, upperMidtone: 0.716,
                highlight: 0.895, white: 0.997
            ),
            intensity: 0.72
        )
        let tonalGrade = ProfessionalTonalColorGrade(
            shadows: TonalColorVector(red: -0.030, green: 0.002, blue: 0.040, amount: 0.58),
            midtones: TonalColorVector(red: -0.016, green: 0.002, blue: 0.021, amount: 0.36),
            highlights: TonalColorVector(red: 0.020, green: 0.006, blue: -0.018, amount: 0.18),
            neutralChromaProtection: 0.88,
            highlightNeutralProtection: 0.94
        )
        return ManualPhotographyParameters(
            identifier: "task2a-cinematic-expression-v1",
            cinematicIntensity: .standard,
            exposureEV: -0.08,
            highlightAmount: 0.72,
            shadowAmount: 0.11,
            contrast: 1.035,
            blackPoint: 0.004,
            whitePoint: 0.985,
            shadowRollOff: 0.10,
            lowerMidtoneLift: -0.028,
            midtoneBias: -0.035,
            upperMidtoneSeparation: 0.018,
            highlightRollOff: 0.24,
            saturation: 0.96,
            vibrance: 0.035,
            toneCurveAmount: 0.18,
            toneCurveStyle: .softHighlights,
            localContrastAmount: 0.035,
            skyExposureEV: -0.06,
            skyHighlightAmount: 0.70,
            skySaturation: 0.97,
            shadowZoneExposureEV: 0.045,
            highlightZoneExposureEV: -0.085,
            luminanceMaskStrength: 0.58,
            hsl: hsl,
            rgbCurves: rgbCurves,
            tonalColorGrade: tonalGrade,
            noiseReductionAmount: 0.008,
            sharpeningAmount: 0.020,
            regionalToneAdjustments: [
                ManualRegionalToneAdjustment(
                    region: .ground,
                    exposureEV: -0.18,
                    shadowAmount: 0.08,
                    lowerMidtoneLift: -0.035,
                    midtoneBias: -0.045,
                    highlightRollOff: 0.14,
                    contrast: 1.035,
                    saturation: 0.92,
                    luminanceLowerBound: 0.12,
                    luminanceUpperBound: 0.80,
                    luminanceFeather: 0.16
                ),
                ManualRegionalToneAdjustment(
                    region: .vegetation,
                    exposureEV: -0.025,
                    shadowAmount: 0.06,
                    upperMidtoneSeparation: 0.025,
                    contrast: 1.025,
                    hsl: hsl,
                    luminanceLowerBound: 0.08,
                    luminanceUpperBound: 0.90,
                    luminanceFeather: 0.18
                ),
                ManualRegionalToneAdjustment(
                    region: .sky,
                    exposureEV: -0.10,
                    highlightAmount: 0.68,
                    highlightRollOff: 0.22,
                    saturation: 0.96,
                    luminanceLowerBound: 0.42,
                    luminanceUpperBound: 1,
                    luminanceFeather: 0.18
                ),
                ManualRegionalToneAdjustment(
                    region: .architecture,
                    exposureEV: -0.035,
                    shadowAmount: 0.055,
                    contrast: 1.018,
                    saturation: 0.94,
                    luminanceLowerBound: 0.10,
                    luminanceUpperBound: 0.86,
                    luminanceFeather: 0.18
                )
            ]
        )
    }()

    /// PT-LEARN-007. Exact versioned autumn-street ORACLE contract from
    /// `PhotographyInverseSolver/fixtures/cross_platform_oracle_v1.json`.
    /// This single-case inverse result is available only through the isolated
    /// internal diagnostic entry. It never participates in analysis, automatic
    /// target selection, formal B, or training target eligibility.
    static let ptLearnOracleAutumnStreetV1: ManualPhotographyParameters = {
        var hsl = ProfessionalHSLAdjustment.neutral
        hsl.mathMode = .perceptualHSL
        hsl.redHue = 0.052750
        hsl.redSaturation = -0.273720
        hsl.redLuminance = -0.072780
        hsl.orangeHue = 0.002145
        hsl.orangeSaturation = 0.146130
        hsl.orangeLuminance = 0.009685
        hsl.yellowHue = -0.032779
        hsl.yellowSaturation = 0.175332
        hsl.yellowLuminance = 0.042585
        hsl.greenHue = -0.044445
        hsl.greenSaturation = -0.350000
        hsl.greenLuminance = -0.180607
        hsl.cyanHue = 0.067792
        hsl.cyanSaturation = -0.114659
        hsl.cyanLuminance = -0.131103
        hsl.blueHue = 0.018052
        hsl.blueSaturation = -0.239244
        hsl.blueLuminance = -0.211707
        hsl.purpleHue = -0.072289
        hsl.purpleSaturation = 0.336885
        hsl.purpleLuminance = -0.119446
        hsl.magentaHue = 0.064676
        hsl.magentaSaturation = -0.245225
        hsl.magentaLuminance = -0.003323

        let master = SevenPointChannelCurve(
            black: 0,
            shadow: 0.0340664,
            lowerMidtone: 0.091884,
            midtone: 0.312438,
            upperMidtone: 0.613086,
            highlight: 0.885867,
            white: 1
        )
        let rgb = ProfessionalRGBCurves(
            red: SevenPointChannelCurve(
                black: 0, shadow: 0.0482327, lowerMidtone: 0.185986,
                midtone: 0.387044, upperMidtone: 0.658897,
                highlight: 0.876494, white: 1
            ),
            green: SevenPointChannelCurve(
                black: 0, shadow: 0.0470563, lowerMidtone: 0.138933,
                midtone: 0.361801, upperMidtone: 0.612413,
                highlight: 0.895097, white: 1
            ),
            blue: SevenPointChannelCurve(
                black: 0, shadow: 0.0463718, lowerMidtone: 0.133347,
                midtone: 0.460457, upperMidtone: 0.725716,
                highlight: 0.899657, white: 1
            ),
            intensity: 0.543546
        )
        let grade = ProfessionalTonalColorGrade(
            shadows: TonalColorVector(
                red: 0.004843, green: 0.002363, blue: -0.000525, amount: 1
            ),
            midtones: TonalColorVector(
                red: 0.048057, green: 0.021405, blue: -0.057065, amount: 1
            ),
            highlights: TonalColorVector(
                red: 0.011989, green: -0.009144, blue: -0.003002, amount: 1
            ),
            neutralChromaProtection: 0.82,
            highlightNeutralProtection: 0.90
        )
        return ManualPhotographyParameters(
            identifier: "pt-learn-oracle-autumn-street-v1",
            renderingBoundary: .inverseResearch,
            exposureEV: -0.4078526,
            hsl: hsl,
            rgbCurves: rgb,
            tonalColorGrade: grade,
            regionalToneAdjustments: [
                ManualRegionalToneAdjustment(
                    region: .ground,
                    exposureEV: -0.890257,
                    contrast: 1.229293,
                    saturation: 1.3
                ),
                ManualRegionalToneAdjustment(
                    region: .vegetation,
                    exposureEV: 0.5,
                    contrast: 0.987537,
                    saturation: 0.988411
                ),
                ManualRegionalToneAdjustment(
                    region: .sky,
                    exposureEV: 0.302217,
                    contrast: 1.044689,
                    saturation: 0.728079
                ),
                ManualRegionalToneAdjustment(
                    region: .architecture,
                    exposureEV: -0.043572,
                    contrast: 0.964028,
                    saturation: 1.008152
                )
            ],
            masterCurve: master,
            allowsMeasuredSafetyCorrection: false
        )
    }()
}

/// V6 的统一专业配方名称；保留旧名称以兼容现有相机与诊断数据。
typealias ProfessionalEditingRecipe = AutomaticEditingRecipe

extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
