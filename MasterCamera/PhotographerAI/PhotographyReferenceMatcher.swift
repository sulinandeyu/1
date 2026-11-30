import Foundation

enum PhotographyReferenceUsageMode: String, Equatable, Sendable {
    case diagnosticValidation
    case production
}

struct PhotographyReferenceIndexDocument: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let usageScope: String
    let productionUseAllowed: Bool
    let modelTrainingAllowed: Bool
    let referencePixelsBundled: Bool
    let records: [PhotographyReferenceFeatureRecord]
}

struct PhotographyReferenceFeatureRecord: Codable, Equatable, Sendable {
    let id: String
    let usage: PhotographyReferenceUsage
    let license: PhotographyReferenceLicenseSummary
    let source: PhotographyReferenceSourceSummary
    let semantics: PhotographyReferenceSemantics
    let vector: PhotographyReferenceFeatureVector
    let nonTransferable: [String]
}

struct PhotographyReferenceUsage: Codable, Equatable, Sendable {
    let validationModeAllowed: Bool
    let productionUseAllowed: Bool
    let modelTrainingAllowed: Bool
    let reason: String
}

struct PhotographyReferenceLicenseSummary: Codable, Equatable, Sendable {
    let name: String
    let url: String
    let attributionRequired: Bool
    let shareAlike: Bool
}

struct PhotographyReferenceSourceSummary: Codable, Equatable, Sendable {
    let pageUrl: String
    let creator: String
    let title: String
}

struct PhotographyReferenceSemantics: Codable, Equatable, Sendable {
    let categories: [String]
    let subjects: [String]
    let lighting: [String]
    let annotationStatus: String
}

struct PhotographyReferenceFeatureVector: Codable, Equatable, Sendable {
    let averageLuminance: Float
    let contrastRange: Float
    let shadowRatio: Float
    let highlightRatio: Float
    let averageSaturation: Float
    let redAverage: Float
    let greenAverage: Float
    let blueAverage: Float
    let neutralCoverage: Float
    let warmPixelRatio: Float
    let coolPixelRatio: Float
    let localContrast: Float
    let gradientEnergy: Float
    let centerLuminanceDelta: Float
    let centerSaturationDelta: Float
}

enum PhotographyReferenceMatchStatus: String, Equatable, Sendable {
    case matchedForValidation
    case insufficientReferenceEvidence
    case prohibitedByUsagePolicy
    case indexUnavailable
}

struct PhotographyReferenceMatch: Equatable, Sendable {
    let record: PhotographyReferenceFeatureRecord
    let similarity: Float
    let metricSimilarity: Float
    let semanticSimilarity: Float
    let reasons: [String]
    let nonTransferableFeatures: [String]
}

struct PhotographyReferenceMatchResult: Equatable, Sendable {
    let status: PhotographyReferenceMatchStatus
    let confidence: Float
    let matches: [PhotographyReferenceMatch]
    let fallbackReason: String?

    var isApplicable: Bool {
        status == .matchedForValidation && confidence >= 0.54 && !matches.isEmpty
    }

    static func unavailable(_ reason: String) -> PhotographyReferenceMatchResult {
        PhotographyReferenceMatchResult(
            status: .indexUnavailable,
            confidence: 0,
            matches: [],
            fallbackReason: reason
        )
    }
}

/// Searches a compact, licensed-feature index. It never loads reference pixels
/// and never returns an editing recipe. The result is only applicability evidence
/// for a bounded per-image target calibration.
struct PhotographyReferenceMatcher: Sendable {
    private let records: [PhotographyReferenceFeatureRecord]
    private let usageMode: PhotographyReferenceUsageMode
    private let indexProductionUseAllowed: Bool

    init(
        index: PhotographyReferenceIndexDocument,
        usageMode: PhotographyReferenceUsageMode
    ) {
        self.usageMode = usageMode
        self.indexProductionUseAllowed = index.productionUseAllowed
        self.records = index.records.filter { record in
            switch usageMode {
            case .diagnosticValidation:
                return record.usage.validationModeAllowed
            case .production:
                return index.productionUseAllowed && record.usage.productionUseAllowed
            }
        }
    }

    static func loadBundledForValidation() -> PhotographyReferenceMatcher? {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(
            forResource: "PhotographyReferenceIndex.v1",
            withExtension: "json"
        ) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let index = try JSONDecoder().decode(PhotographyReferenceIndexDocument.self, from: data)
            return PhotographyReferenceMatcher(index: index, usageMode: .diagnosticValidation)
        } catch {
            return nil
        }
    }

    func match(analysis: PhotoAnalysis, maximumResults: Int = 3) -> PhotographyReferenceMatchResult {
        if usageMode == .production && !indexProductionUseAllowed {
            return PhotographyReferenceMatchResult(
                status: .prohibitedByUsagePolicy,
                confidence: 0,
                matches: [],
                fallbackReason: "参考索引尚未完成人工法律与内容审核，禁止用于正式出片。"
            )
        }
        guard !records.isEmpty else {
            return .unavailable("没有符合当前使用范围的参考特征；继续使用原有逐图测量求解器。")
        }

        let queryTokens = semanticTokens(for: analysis)
        let scored = records.map { record -> PhotographyReferenceMatch in
            let metric = metricSimilarity(analysis: analysis, reference: record.vector)
            let semantic = tokenSimilarity(
                queryTokens,
                tokens(from: record.semantics.categories + record.semantics.subjects + record.semantics.lighting)
            )
            let similarity = clamp(metric * 0.90 + semantic * 0.10)
            let reasons = matchReasons(
                analysis: analysis,
                reference: record,
                metricSimilarity: metric,
                semanticSimilarity: semantic
            )
            var blocked = record.nonTransferable
            if semantic < 0.12 {
                blocked.append("语义内容关联弱：不得迁移主体、构图或场景色彩")
            }
            if analysis.faceCount > 0 {
                blocked.append("人物肤色、面部纹理及人物局部参数")
            }
            return PhotographyReferenceMatch(
                record: record,
                similarity: similarity,
                metricSimilarity: metric,
                semanticSimilarity: semantic,
                reasons: reasons,
                nonTransferableFeatures: Array(Set(blocked)).sorted()
            )
        }
        .sorted { left, right in
            if abs(left.similarity - right.similarity) > 0.0001 {
                return left.similarity > right.similarity
            }
            return left.record.id < right.record.id
        }

        let top = Array(scored.prefix(max(1, maximumResults)))
        let best = top.first?.similarity ?? 0
        let margin = top.count > 1 ? max(0, best - top[1].similarity) : 0
        let confidence = clamp(best * 0.82 + min(1, margin / 0.12) * 0.18)
        guard best >= 0.58, confidence >= 0.54 else {
            return PhotographyReferenceMatchResult(
                status: .insufficientReferenceEvidence,
                confidence: confidence,
                matches: top,
                fallbackReason: String(
                    format: "最佳参考相似度 %.1f%%、综合置信度 %.1f%%，未达到适用门槛；继续使用逐图测量求解器。",
                    best * 100,
                    confidence * 100
                )
            )
        }
        return PhotographyReferenceMatchResult(
            status: .matchedForValidation,
            confidence: confidence,
            matches: top,
            fallbackReason: nil
        )
    }

    private func metricSimilarity(
        analysis: PhotoAnalysis,
        reference: PhotographyReferenceFeatureVector
    ) -> Float {
        var weightedDistance: Float = 0
        var weight: Float = 0
        func add(_ current: Float, _ target: Float, scale: Float, weight itemWeight: Float) {
            weightedDistance += min(1, abs(current - target) / scale) * itemWeight
            weight += itemWeight
        }
        add(analysis.averageLuminance, reference.averageLuminance, scale: 0.25, weight: 0.17)
        add(analysis.contrastRange, reference.contrastRange, scale: 0.30, weight: 0.16)
        add(analysis.shadowRatio, reference.shadowRatio, scale: 0.25, weight: 0.10)
        add(analysis.highlightRatio, reference.highlightRatio, scale: 0.18, weight: 0.10)
        add(analysis.averageSaturation, reference.averageSaturation, scale: 0.35, weight: 0.12)
        add(
            analysis.redAverage - analysis.blueAverage,
            reference.redAverage - reference.blueAverage,
            scale: 0.18,
            weight: 0.07
        )
        add(
            analysis.greenAverage - (analysis.redAverage + analysis.blueAverage) * 0.5,
            reference.greenAverage - (reference.redAverage + reference.blueAverage) * 0.5,
            scale: 0.14,
            weight: 0.05
        )
        if let neutral = analysis.neutralColorStatistics, neutral.isReliable {
            add(neutral.coverage, reference.neutralCoverage, scale: 0.40, weight: 0.08)
        }
        if let subjectDelta = reliableSubjectBackgroundDelta(analysis) {
            // The dataset value is only a centre-versus-border composition proxy.
            // It receives a small weight and is never treated as subject identity.
            add(subjectDelta, reference.centerLuminanceDelta, scale: 0.24, weight: 0.05)
        }
        guard weight > 0 else { return 0 }
        return clamp(1 - weightedDistance / weight)
    }

    private func matchReasons(
        analysis: PhotoAnalysis,
        reference: PhotographyReferenceFeatureRecord,
        metricSimilarity: Float,
        semanticSimilarity: Float
    ) -> [String] {
        let vector = reference.vector
        var reasons = [
            String(format: "影调相似：亮度差 %.3f、动态范围差 %.3f", abs(analysis.averageLuminance - vector.averageLuminance), abs(analysis.contrastRange - vector.contrastRange)),
            String(format: "两端分布：阴影差 %.3f、高光差 %.3f", abs(analysis.shadowRatio - vector.shadowRatio), abs(analysis.highlightRatio - vector.highlightRatio)),
            String(format: "色彩关系：饱和度差 %.3f、R-B 差 %.3f", abs(analysis.averageSaturation - vector.averageSaturation), abs((analysis.redAverage - analysis.blueAverage) - (vector.redAverage - vector.blueAverage))),
            String(format: "度量相似 %.1f%%、语义辅助 %.1f%%；语义只用于适用性，不绑定参数", metricSimilarity * 100, semanticSimilarity * 100)
        ]
        if let subjectDelta = reliableSubjectBackgroundDelta(analysis) {
            reasons.append(String(
                format: "主体/背景亮度关系与参考构图代理差 %.3f；仅作低权重关系证据",
                abs(subjectDelta - vector.centerLuminanceDelta)
            ))
        } else {
            reasons.append("主体关系证据不足；构图代理未参与匹配")
        }
        return reasons
    }

    private func semanticTokens(for analysis: PhotoAnalysis) -> Set<String> {
        let values = analysis.semanticLabels.map(\.identifier)
            + analysis.photographyContext.sceneFacets.map(\.rawValue)
            + analysis.photographyContext.lightingConditions.map(\.rawValue)
            + analysis.semanticObjectRegions.map { $0.role.rawValue }
        return tokens(from: values)
    }

    private func tokens(from values: [String]) -> Set<String> {
        Set(values.flatMap { value in
            value.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }.filter { $0.count > 2 })
    }

    private func tokenSimilarity(_ left: Set<String>, _ right: Set<String>) -> Float {
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        let intersection = left.intersection(right).count
        let union = left.union(right).count
        return union == 0 ? 0 : Float(intersection) / Float(union)
    }

    private func reliableSubjectBackgroundDelta(_ analysis: PhotoAnalysis) -> Float? {
        if analysis.faceCount > 0,
           let faceDelta = analysis.faceToBackgroundLuminanceDelta {
            return faceDelta
        }
        guard
            analysis.salientSubjectPriorityConfidence >= 0.58,
            let statistics = analysis.salientSubjectStatistics
        else { return nil }
        return statistics.averageLuminance - analysis.averageLuminance
    }

    private func clamp(_ value: Float) -> Float {
        min(1, max(0, value))
    }
}

/// A reference-guided target is still a per-image measured target. Reference
/// statistics may only make a small, explainable correction to the baseline;
/// white balance, HSL, curves and local masks remain computed from the source.
enum AestheticTonalStructure: String, Equatable, Sendable {
    case continuity
    case spatialHierarchy
    case restrainedDepth
    case referenceCalibration
}

/// PT-AESTHETIC-010. Region targets are explicit relationships measured from
/// this source image. They are not scene presets: a target is nil whenever the
/// corresponding mask/statistics are not reliable, and every non-nil value is
/// recomputed from the current image's luminance, colour and safety headroom.
struct AestheticRegionalTargetIntent: Equatable, Sendable {
    let tonalStructure: AestheticTonalStructure
    let groundLuminanceTarget: Float?
    let vegetationLuminanceTarget: Float?
    let skyLuminanceTarget: Float?
    let architectureLuminanceTarget: Float?
    let groundVegetationDeltaTarget: Float?
    let selectiveColorStrength: Float
    let midtoneDepth: Float
    /// PT-AESTHETIC-011. These are measured target relationships, not filter
    /// strengths. The planner converts them into bounded Core Image controls.
    let environmentCoolStrength: Float
    let warmAccentStrength: Float
    let ambientDesaturationStrength: Float
    /// PT-AESTHETIC-012 explicit tonal-colour relationships. These are target
    /// magnitudes derived from current-image evidence; they are not LUT values.
    let shadowCoolTarget: Float
    let midtoneCoolTarget: Float
    let highlightWarmTarget: Float
    let neutralHighlightProtectionTarget: Float
    let warmCoolSeparationTarget: Float
    let softHighlightTarget: Float
    /// PT-AUTOCOLOR-002.  Creative colour hypotheses carry measured colour
    /// directions, not only magnitudes.  The vectors are derived from this
    /// image's competing hue ranges and neutral evidence so unrelated photos do
    /// not all receive the former fixed blue-shadow / orange-highlight vectors.
    let shadowColorVectorTarget: TonalColorVector = .neutral
    let midtoneColorVectorTarget: TonalColorVector = .neutral
    let highlightColorVectorTarget: TonalColorVector = .neutral

    init(
        tonalStructure: AestheticTonalStructure,
        groundLuminanceTarget: Float?,
        vegetationLuminanceTarget: Float?,
        skyLuminanceTarget: Float?,
        architectureLuminanceTarget: Float?,
        groundVegetationDeltaTarget: Float?,
        selectiveColorStrength: Float,
        midtoneDepth: Float,
        environmentCoolStrength: Float,
        warmAccentStrength: Float,
        ambientDesaturationStrength: Float,
        shadowCoolTarget: Float,
        midtoneCoolTarget: Float,
        highlightWarmTarget: Float,
        neutralHighlightProtectionTarget: Float,
        warmCoolSeparationTarget: Float,
        softHighlightTarget: Float,
        shadowColorVectorTarget: TonalColorVector = .neutral,
        midtoneColorVectorTarget: TonalColorVector = .neutral,
        highlightColorVectorTarget: TonalColorVector = .neutral
    ) {
        self.tonalStructure = tonalStructure
        self.groundLuminanceTarget = groundLuminanceTarget
        self.vegetationLuminanceTarget = vegetationLuminanceTarget
        self.skyLuminanceTarget = skyLuminanceTarget
        self.architectureLuminanceTarget = architectureLuminanceTarget
        self.groundVegetationDeltaTarget = groundVegetationDeltaTarget
        self.selectiveColorStrength = selectiveColorStrength
        self.midtoneDepth = midtoneDepth
        self.environmentCoolStrength = environmentCoolStrength
        self.warmAccentStrength = warmAccentStrength
        self.ambientDesaturationStrength = ambientDesaturationStrength
        self.shadowCoolTarget = shadowCoolTarget
        self.midtoneCoolTarget = midtoneCoolTarget
        self.highlightWarmTarget = highlightWarmTarget
        self.neutralHighlightProtectionTarget = neutralHighlightProtectionTarget
        self.warmCoolSeparationTarget = warmCoolSeparationTarget
        self.softHighlightTarget = softHighlightTarget
        self.shadowColorVectorTarget = shadowColorVectorTarget
        self.midtoneColorVectorTarget = midtoneColorVectorTarget
        self.highlightColorVectorTarget = highlightColorVectorTarget
    }

    var traceSummary: String {
        func value(_ number: Float?) -> String {
            number.map { String(format: "%.3f", $0) } ?? "n/a"
        }
        return String(
            format: "structure=%@ ground=%@ vegetation=%@ sky=%@ architecture=%@ groundVegetationDelta=%@ selectiveColor=%.3f midtoneDepth=%.3f environmentCool=%.3f warmAccent=%.3f ambientDesaturation=%.3f tonalColor={shadowCool:%.3f,midtoneCool:%.3f,highlightWarm:%.3f,neutralProtect:%.3f,warmCool:%.3f,softHighlight:%.3f,vectors:S[%+.3f,%+.3f,%+.3f;%.3f] M[%+.3f,%+.3f,%+.3f;%.3f] H[%+.3f,%+.3f,%+.3f;%.3f]}",
            tonalStructure.rawValue,
            value(groundLuminanceTarget),
            value(vegetationLuminanceTarget),
            value(skyLuminanceTarget),
            value(architectureLuminanceTarget),
            value(groundVegetationDeltaTarget),
            selectiveColorStrength,
            midtoneDepth,
            environmentCoolStrength,
            warmAccentStrength,
            ambientDesaturationStrength,
            shadowCoolTarget,
            midtoneCoolTarget,
            highlightWarmTarget,
            neutralHighlightProtectionTarget,
            warmCoolSeparationTarget,
            softHighlightTarget,
            shadowColorVectorTarget.red,
            shadowColorVectorTarget.green,
            shadowColorVectorTarget.blue,
            shadowColorVectorTarget.amount,
            midtoneColorVectorTarget.red,
            midtoneColorVectorTarget.green,
            midtoneColorVectorTarget.blue,
            midtoneColorVectorTarget.amount,
            highlightColorVectorTarget.red,
            highlightColorVectorTarget.green,
            highlightColorVectorTarget.blue,
            highlightColorVectorTarget.amount
        )
    }
}

struct PhotographyTargetProfile: Equatable, Sendable {
    let hypothesisIdentifier: String
    let baselineTarget: AdaptivePhotographyTarget
    let resolvedTarget: AdaptivePhotographyTarget
    let referenceMatch: PhotographyReferenceMatchResult
    let referenceInfluence: Float
    let localContrastTarget: Float
    let regionalColorSeparationTarget: Float
    let subjectBackgroundDeltaTarget: Float?
    let regionalIntent: AestheticRegionalTargetIntent?
    let rationale: [String]
    let preservedProperties: [String]

    init(
        hypothesisIdentifier: String,
        baselineTarget: AdaptivePhotographyTarget,
        resolvedTarget: AdaptivePhotographyTarget,
        referenceMatch: PhotographyReferenceMatchResult,
        referenceInfluence: Float,
        localContrastTarget: Float,
        regionalColorSeparationTarget: Float,
        subjectBackgroundDeltaTarget: Float?,
        regionalIntent: AestheticRegionalTargetIntent? = nil,
        rationale: [String],
        preservedProperties: [String]
    ) {
        self.hypothesisIdentifier = hypothesisIdentifier
        self.baselineTarget = baselineTarget
        self.resolvedTarget = resolvedTarget
        self.referenceMatch = referenceMatch
        self.referenceInfluence = referenceInfluence
        self.localContrastTarget = localContrastTarget
        self.regionalColorSeparationTarget = regionalColorSeparationTarget
        self.subjectBackgroundDeltaTarget = subjectBackgroundDeltaTarget
        self.regionalIntent = regionalIntent
        self.rationale = rationale
        self.preservedProperties = preservedProperties
    }

    var referenceApplied: Bool {
        referenceInfluence > 0 && referenceMatch.isApplicable
    }

    /// Builds a reference-free profile so the aesthetic planner can be exercised
    /// independently of the licensed-reference experiment. Every target remains
    /// derived from the current photo and its detected problems.
    static func measuredBaseline(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> PhotographyTargetProfile {
        let baseline = AdaptivePhotographyTargetGenerator().makeTarget(
            analysis: analysis,
            problems: problems
        )
        // This source-relative baseline prevents a bright image with a large white sky from being
        // compared against a generic mid-grey destination. Every correction is
        // derived from recoverable endpoint evidence in the current photo.
        let recoverableHighlights = max(0, analysis.highlightRatio - analysis.whiteRatio)
        let recoverableShadows = max(0, analysis.shadowRatio - analysis.blackRatio)
        let whitePressure = max(0, analysis.whiteRatio - 0.04)
        let blackPressure = max(0, analysis.blackRatio - 0.035)
        let noiseHeadroom = max(0.25, 1 - analysis.noiseEstimate * 2.5)
        let measuredLuminanceShift = (
            recoverableShadows * 0.08 * noiseHeadroom
                - recoverableHighlights * 0.22
                - whitePressure * 0.12
                + blackPressure * 0.05
        ).clamped(to: -0.075...0.055)
        let measuredLuminance = (analysis.averageLuminance + measuredLuminanceShift)
            .clamped(to: 0.26...0.7)
        let measuredHalfWidth = (0.042 + baseline.atmosphereProtection * 0.018)
            .clamped(to: 0.038...0.06)
        // A high source range is not itself a request to flatten the photograph.
        // Preserve most of the measured range and let endpoint/region controls
        // handle recoverable highlights and spatial hierarchy.  This remains
        // source-relative and is shared by production planning and diagnostics.
        let measuredContrast = max(
            baseline.contrast,
            analysis.contrastRange
                - max(0, analysis.contrastRange - 0.72) * 0.28
        ).clamped(to: 0.46...0.82)
        let measuredTarget = AdaptivePhotographyTarget(
            luminance: measuredLuminance,
            luminanceMinimum: (measuredLuminance - measuredHalfWidth).clamped(to: 0.2...0.68),
            luminanceMaximum: (measuredLuminance + measuredHalfWidth).clamped(to: 0.3...0.76),
            contrast: measuredContrast,
            shadowRatio: baseline.shadowRatio,
            highlightRatio: baseline.highlightRatio,
            saturation: baseline.saturation,
            atmosphereProtection: baseline.atmosphereProtection,
            rationale: String(
                format: "D 使用同一测量定义的源图相对目标：亮度 %.3f%+.3f→%.3f；反差 %.3f→%.3f；可恢复高光 %.3f、可恢复阴影 %.3f、白位压力 %.3f、噪声余量 %.3f。",
                analysis.averageLuminance,
                measuredLuminanceShift,
                measuredLuminance,
                analysis.contrastRange,
                measuredContrast,
                recoverableHighlights,
                recoverableShadows,
                whitePressure,
                noiseHeadroom
            )
        )
        let subjectDelta = analysis.nonPersonPrimarySubjectStatistics.map {
            $0.averageLuminance - analysis.averageLuminance
        }
        var protections = ["真实场景结构", "不可恢复的高光与暗部", "中性色与现场光氛围"]
        if analysis.containsPersonEvidence {
            protections += ["人物身份与身体结构", "真实肤色与皮肤纹理"]
        }
        return PhotographyTargetProfile(
            hypothesisIdentifier: "D-measured-continuity",
            baselineTarget: baseline,
            resolvedTarget: measuredTarget,
            referenceMatch: .unavailable("D 路径不读取摄影参考；只使用当前照片测量。"),
            referenceInfluence: 0,
            localContrastTarget: measuredTarget.contrast,
            regionalColorSeparationTarget: 0,
            subjectBackgroundDeltaTarget: subjectDelta,
            rationale: [measuredTarget.rationale, "目标与渲染后复测共用 PhotoAnalyzer 指标，不使用场景预设或摄影参考参数。"],
            preservedProperties: protections
        )
    }

    /// PT-PRODUCTION-001: builds one complete photographic master from the
    /// current image. Tonal structure, colour relationships and local targets
    /// are independent evidence channels: missing warm/cool evidence keeps the
    /// colour grade neutral, but no longer erases a supported tonal or spatial
    /// objective. No scene name, reference T, file name or inverse parameter is
    /// read here.
    static func measuredProduction(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> PhotographyTargetProfile {
        let continuity = measuredBaseline(analysis: analysis, problems: problems)
        let source = analysis
        let noiseHeadroom = (1 - source.noiseEstimate * 2.8).clamped(to: 0.28...1)
        let portraitColorScale: Float = source.containsPersonEvidence ? 0.18 : 1

        let ground = source.groundMask?.qualityAssessment.isUsable == true
            ? source.groundStatistics : nil
        let vegetation = source.vegetationMask?.qualityAssessment.isUsable == true
            ? source.vegetationStatistics : nil
        let sky = source.skyMask?.qualityAssessment.isUsable == true
            ? source.skyStatistics : nil
        let architecture = source.architectureMask?.qualityAssessment.isUsable == true
            ? source.architectureStatistics : nil
        let usableMasks: [NormalizedPhotoMask] = [
            source.groundMask,
            source.vegetationMask,
            source.skyMask,
            source.architectureMask,
            source.waterMask
        ].compactMap { mask in
            guard let mask, mask.qualityAssessment.isUsable else { return nil }
            return mask
        }
        let semanticRegionalEvidence = (Float(usableMasks.count) / 3).clamped(to: 0...1)
        // Missing semantic masks do not make the image information-free.
        // Percentiles, spatial gradients and colour ranges may support global
        // or range operations, but are never reported as identified objects.
        let rangeAndSpatialEvidence = (
            source.spatialLuminanceVariance * 2.4
                + source.hueDistribution.chromaticCoverage * 0.55
                + max(0, source.luminancePercentiles.p90 - source.luminancePercentiles.p10) * 0.22
        ).clamped(to: 0...0.72)
        let regionalEvidence = max(semanticRegionalEvidence, rangeAndSpatialEvidence)
        let reliableCoverage = usableMasks
            .map(\.activeCoverage)
            .reduce(0, +)
            .clamped(to: 0...0.92)

        let warmAccentEvidence: Float = vegetation.map { statistics in
            let yellowPresence = (statistics.yellowColorRatio / 0.34).clamped(to: 0...1)
            let yellowSeparation = (
                (statistics.yellowColorRatio - statistics.greenColorRatio * 0.45) / 0.30
            ).clamped(to: 0...1)
            let colorHeadroom = ((0.58 - statistics.averageSaturation) / 0.58)
                .clamped(to: 0.18...1)
            return (yellowPresence * 0.58 + yellowSeparation * 0.42) * colorHeadroom
        } ?? {
            let hue = source.hueDistribution
            let warmCoverage = hue.orange + hue.yellow
            let presence = (warmCoverage / 0.24).clamped(to: 0...1)
            let separation = ((warmCoverage - hue.green * 0.38) / 0.18)
                .clamped(to: 0...1)
            // PT-COLOR-003 / PT-AUTOCOLOR-001: a colour that occupies most of
            // the frame is an ambient cast or dominant palette, not a selective
            // accent.  Treating 90% orange pixels as an "accent" caused the
            // range HSL pass to warm the entire photograph and trip the real
            // global-cast safety check.  Selectivity is measured continuously;
            // no scene label or autumn preset participates.
            let selectivity = (
                1 - max(0, warmCoverage - 0.38) / 0.55
            ).clamped(to: 0.12...1)
            return (presence * 0.58 + separation * 0.42)
                * (source.averageSaturation / 0.24).clamped(to: 0.22...1)
                * selectivity
        }()
        let lowChromaRegions = [ground, sky, architecture].compactMap { $0 }
        let neutralEnvironmentEvidence: Float = {
            guard !lowChromaRegions.isEmpty else {
                return ((0.28 - source.averageSaturation) / 0.28).clamped(to: 0...0.55)
            }
            return lowChromaRegions.map {
                ((0.32 - $0.averageSaturation) / 0.32).clamped(to: 0...1)
            }.reduce(0, +) / Float(lowChromaRegions.count)
        }()
        let hierarchyEvidence: Float = {
            guard let ground, let vegetation else { return 0 }
            let luminanceDominance = (
                max(0, ground.averageLuminance - vegetation.averageLuminance) / 0.24
            ).clamped(to: 0...1)
            let saturationAdvantage = (
                max(0, vegetation.averageSaturation - ground.averageSaturation) / 0.24
            ).clamped(to: 0...1)
            return (luminanceDominance * 0.48 + saturationAdvantage * 0.52) * noiseHeadroom
        }()

        let recoverableHighlights = max(0, source.highlightRatio - source.whiteRatio)
        // PT-AUTOCOLOR-002: an already wide P90-P10 range can still have flat
        // or poorly placed midtones.  Treat range deficit, spatial organization
        // and recoverable shoulder evidence as independent opportunities instead
        // of declaring creative contrast complete at 0.60.
        let tonalOrganizationOpportunity = max(
            max(0, 0.60 - source.contrastRange),
            (
                source.spatialLuminanceVariance * 1.8
                    + recoverableHighlights * 0.55
                    + abs(source.luminancePercentiles.p50 - 0.48) * 0.42
            ).clamped(to: 0...0.42)
        )
        let midtoneDepth = (
            0.018
                + max(0, source.averageLuminance - 0.43) * 0.10
                + tonalOrganizationOpportunity * 0.10
                + hierarchyEvidence * 0.025
        ).clamped(to: 0.018...0.085) * noiseHeadroom
        let tonalStructure: AestheticTonalStructure
        if usableMasks.count >= 2 && hierarchyEvidence >= 0.20 {
            tonalStructure = .spatialHierarchy
        } else if recoverableHighlights >= 0.055 || source.contrastRange >= 0.62 {
            tonalStructure = .restrainedDepth
        } else {
            tonalStructure = .continuity
        }

        let mixedLightProtection = (1 - source.mixedLightScore * 1.5).clamped(to: 0.35...1)
        let environmentCoolStrength = (
            neutralEnvironmentEvidence
                * (0.08 + regionalEvidence * 0.18)
                * mixedLightProtection
                * portraitColorScale
        ).clamped(to: 0...0.28)
        let warmAccentStrength = (
            warmAccentEvidence * (0.10 + regionalEvidence * 0.18) * portraitColorScale
        ).clamped(to: 0...0.27)
        let ambientDesaturationStrength = (
            neutralEnvironmentEvidence * 0.075 * portraitColorScale
        ).clamped(to: 0...0.075)
        let warmCoolSeparation = (
            warmAccentEvidence
                * neutralEnvironmentEvidence
                * max(0.22, regionalEvidence)
                * portraitColorScale
        ).clamped(to: 0...0.30)
        let neutralProtection = source.neutralColorStatistics.map {
            ($0.isReliable ? 0.64 + $0.confidence * 0.28 : 0.58)
                .clamped(to: 0.58...0.94)
        } ?? 0.62
        let hue = source.hueDistribution
        let warmCoverage = hue.red * 0.35 + hue.orange + hue.yellow
        let coolCoverage = hue.cyan + hue.blue + hue.purple * 0.35
        let measuredWarmCoolBalance = (warmCoverage - coolCoverage)
            .clamped(to: -0.55...0.55)
        let measuredGreenBalance = (hue.green - hue.magenta - hue.purple * 0.35)
            .clamped(to: -0.45...0.45)
        let measuredColorDirectionStrength = (
            abs(measuredWarmCoolBalance) * 1.10
                + abs(measuredGreenBalance) * 0.50
                + hue.chromaticCoverage * 0.22
        ).clamped(to: 0...1) * portraitColorScale
        let measuredShadowVector = TonalColorVector(
            red: (-measuredWarmCoolBalance * 0.075 + measuredGreenBalance * 0.012)
                .clamped(to: -0.065...0.065),
            green: (-measuredGreenBalance * 0.045).clamped(to: -0.045...0.045),
            blue: (measuredWarmCoolBalance * 0.075 + measuredGreenBalance * 0.010)
                .clamped(to: -0.065...0.065),
            amount: measuredColorDirectionStrength * 0.62
        ).clamped()
        let measuredMidtoneVector = TonalColorVector(
            red: measuredShadowVector.red * 0.62,
            green: measuredShadowVector.green * 0.62,
            blue: measuredShadowVector.blue * 0.62,
            amount: measuredColorDirectionStrength * 0.40
        ).clamped()
        let measuredHighlightVector = TonalColorVector(
            red: (measuredWarmCoolBalance * 0.050 - measuredGreenBalance * 0.006)
                .clamped(to: -0.045...0.045),
            green: (measuredGreenBalance * 0.018).clamped(to: -0.025...0.025),
            blue: (-measuredWarmCoolBalance * 0.050 - measuredGreenBalance * 0.004)
                .clamped(to: -0.045...0.045),
            amount: measuredColorDirectionStrength * 0.20
        ).clamped()

        let groundTarget = ground.map { statistics in
            let dominance = max(0, statistics.averageLuminance - (vegetation?.averageLuminance ?? source.averageLuminance))
            let lowChroma = ((0.28 - statistics.averageSaturation) / 0.28).clamped(to: 0...1)
            let safeFloor = max(
                0.11,
                source.luminancePercentiles.p05 + source.noiseEstimate * 0.12
            ).clamped(to: 0.11...0.25)
            return (
                statistics.averageLuminance
                    - (0.032 + dominance * 0.48 + hierarchyEvidence * 0.052) * lowChroma
            ).clamped(to: safeFloor...0.68)
        }
        let vegetationTarget = vegetation.map { statistics in
            let darkDeficit = max(0, source.averageLuminance - statistics.averageLuminance)
            return (statistics.averageLuminance + darkDeficit * warmAccentEvidence * 0.10)
                .clamped(to: 0.20...0.68)
        }
        let skyTarget = sky.map { statistics in
            let highlightPressure = max(0, statistics.highlightRatio - 0.07)
            return (statistics.averageLuminance - min(0.055, highlightPressure * 0.12))
                .clamped(to: 0.48...0.88)
        }
        let architectureTarget = architecture.map { statistics in
            let highlightPressure = max(0, statistics.highlightRatio - 0.08)
            return (statistics.averageLuminance - min(0.025, highlightPressure * 0.06))
                .clamped(to: 0.22...0.72)
        }
        let intent = AestheticRegionalTargetIntent(
            tonalStructure: tonalStructure,
            groundLuminanceTarget: groundTarget,
            vegetationLuminanceTarget: vegetationTarget,
            skyLuminanceTarget: skyTarget,
            architectureLuminanceTarget: architectureTarget,
            groundVegetationDeltaTarget: (groundTarget != nil && vegetationTarget != nil)
                ? groundTarget! - vegetationTarget! : nil,
            selectiveColorStrength: warmAccentStrength,
            midtoneDepth: midtoneDepth,
            environmentCoolStrength: environmentCoolStrength,
            warmAccentStrength: warmAccentStrength,
            ambientDesaturationStrength: ambientDesaturationStrength,
            shadowCoolTarget: (environmentCoolStrength * (0.62 + hierarchyEvidence * 0.22))
                .clamped(to: 0...0.34),
            midtoneCoolTarget: (environmentCoolStrength * 0.38).clamped(to: 0...0.20),
            highlightWarmTarget: (warmAccentStrength * 0.16).clamped(to: 0...0.04),
            neutralHighlightProtectionTarget: neutralProtection,
            warmCoolSeparationTarget: warmCoolSeparation,
            softHighlightTarget: (0.30 + recoverableHighlights * 1.8)
                .clamped(to: 0.30...0.74),
            shadowColorVectorTarget: measuredShadowVector,
            midtoneColorVectorTarget: measuredMidtoneVector,
            highlightColorVectorTarget: measuredHighlightVector
        )
        let targetLuminance = (
            continuity.resolvedTarget.luminance - midtoneDepth * 0.34
        ).clamped(to: 0.23...0.70)
        let targetContrast = (
            source.contrastRange
                + tonalOrganizationOpportunity * 0.20 * noiseHeadroom
                - max(0, source.contrastRange - 0.72) * 0.18
        ).clamped(to: 0.42...0.78)
        let base = continuity.resolvedTarget
        let resolved = AdaptivePhotographyTarget(
            luminance: targetLuminance,
            luminanceMinimum: (targetLuminance - 0.055).clamped(to: 0.18...0.66),
            luminanceMaximum: (targetLuminance + 0.060).clamped(to: 0.30...0.76),
            contrast: targetContrast,
            shadowRatio: base.shadowRatio,
            highlightRatio: base.highlightRatio,
            saturation: (base.saturation - ambientDesaturationStrength * 0.05)
                .clamped(to: 0.08...0.48),
            atmosphereProtection: base.atmosphereProtection,
            rationale: String(
                format: "正式 B 摄影母版由本图测量：结构=%@、影调深度 %.3f、层级证据 %.3f、暖色重点 %.3f、中性环境 %.3f、语义区域 %.3f、范围/空间证据 %.3f。",
                tonalStructure.rawValue,
                midtoneDepth,
                hierarchyEvidence,
                warmAccentEvidence,
                neutralEnvironmentEvidence,
                semanticRegionalEvidence,
                rangeAndSpatialEvidence
            )
        )
        return PhotographyTargetProfile(
            hypothesisIdentifier: "B-production-photographic-master-v2",
            baselineTarget: continuity.baselineTarget,
            resolvedTarget: resolved,
            referenceMatch: .unavailable("正式 B 只读取当前照片；不读取 T、反求参数或场景预设。"),
            referenceInfluence: 0,
            localContrastTarget: (
                source.contrastRange
                    + 0.018
                    + tonalOrganizationOpportunity * 0.18 * noiseHeadroom
                    + reliableCoverage * 0.012
            ).clamped(to: source.contrastRange...(source.contrastRange + 0.07)),
            regionalColorSeparationTarget: max(warmAccentStrength, warmCoolSeparation),
            subjectBackgroundDeltaTarget: continuity.subjectBackgroundDeltaTarget,
            regionalIntent: intent,
            rationale: [
                resolved.rationale,
                "PT-PRODUCTION-001：影调、颜色和区域目标分别由证据驱动；颜色证据不足不会清零已成立的影调目标。",
                "对象区域执行仍要求真实可用语义蒙版；缺少蒙版时只使用如实记录的亮度范围、颜色范围和空间梯度。人物只允许摄影光色调整并保留原始肤色与纹理。"
            ],
            preservedProperties: continuity.preservedProperties
        )
    }

    /// PT-AUTOCOLOR-002: production explores three independently solved target
    /// relationships.  These are not user-visible looks and they are not scene
    /// presets.  Every value is recomputed from the current photo's percentiles,
    /// hue coverage, neutral evidence, noise/detail headroom and reliable masks.
    /// The pipeline must render and re-measure every returned profile before a
    /// technical candidate can be selected.
    static func measuredProductionCandidates(
        analysis source: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> [PhotographyTargetProfile] {
        let base = measuredProduction(analysis: source, problems: problems)
        guard let baseIntent = base.regionalIntent else { return [base] }

        let percentile = source.luminancePercentiles
        let noiseHeadroom = (1 - source.noiseEstimate * 2.7).clamped(to: 0.24...1)
        let detailHeadroom = (source.detailScore / 0.24).clamped(to: 0.30...1)
        let shadowHeadroom = ((percentile.p10 - 0.025) / 0.19).clamped(to: 0...1)
        let highlightHeadroom = ((0.985 - percentile.p90) / 0.30).clamped(to: 0...1)
        let midtoneSpan = max(0, percentile.p90 - percentile.p10)
        let midtonePlacement = percentile.p50
        let spatialEvidence = (
            source.spatialLuminanceVariance * 3.2
                + max(0, midtoneSpan - 0.34) * 0.70
        ).clamped(to: 0...1)

        let hue = source.hueDistribution
        let warmCoverage = hue.red * 0.35 + hue.orange + hue.yellow
        let coolCoverage = hue.cyan + hue.blue + hue.purple * 0.35
        let greenMagentaBalance = (hue.green - hue.magenta - hue.purple * 0.35)
            .clamped(to: -0.45...0.45)
        let warmCoolBalance = (warmCoverage - coolCoverage).clamped(to: -0.55...0.55)
        let chromaticEvidence = hue.chromaticCoverage.clamped(to: 0...0.85)
        let neutralEvidence = source.neutralColorStatistics.map {
            ($0.isReliable ? $0.confidence : $0.confidence * 0.35).clamped(to: 0...1)
        } ?? ((0.24 - source.averageSaturation) / 0.24).clamped(to: 0...0.48)
        let portraitScale: Float = source.containsPersonEvidence ? 0.16 : 1
        let colorDirectionEvidence = (
            abs(warmCoolBalance) * 1.15
                + abs(greenMagentaBalance) * 0.55
                + chromaticEvidence * 0.30
                + neutralEvidence * 0.18
        ).clamped(to: 0...1) * portraitScale

        // The environment direction is the measured counter-balance to the
        // source palette, not a universal teal shadow.  A warm-dominant source
        // gets a cooler opposing direction; a cool-dominant source gets the
        // inverse.  Green/magenta imbalance contributes independently.
        let shadowDirection = TonalColorVector(
            red: (-warmCoolBalance * 0.075 + greenMagentaBalance * 0.012)
                .clamped(to: -0.065...0.065),
            green: (-greenMagentaBalance * 0.045).clamped(to: -0.045...0.045),
            blue: (warmCoolBalance * 0.075 + greenMagentaBalance * 0.010)
                .clamped(to: -0.065...0.065),
            amount: colorDirectionEvidence
        ).clamped()
        let midtoneDirection = TonalColorVector(
            red: shadowDirection.red * 0.62,
            green: shadowDirection.green * 0.62,
            blue: shadowDirection.blue * 0.62,
            amount: colorDirectionEvidence * 0.68
        ).clamped()
        let highlightDirection = TonalColorVector(
            red: (warmCoolBalance * 0.050 - greenMagentaBalance * 0.006)
                .clamped(to: -0.045...0.045),
            green: (greenMagentaBalance * 0.018).clamped(to: -0.025...0.025),
            blue: (-warmCoolBalance * 0.050 - greenMagentaBalance * 0.004)
                .clamped(to: -0.045...0.045),
            amount: (colorDirectionEvidence * 0.52 * highlightHeadroom).clamped(to: 0...0.52)
        ).clamped()

        func intent(
            structure: AestheticTonalStructure,
            ground: Float?,
            vegetation: Float?,
            sky: Float?,
            architecture: Float?,
            midtoneDepth: Float,
            selectiveColor: Float,
            colorScale: Float,
            softHighlight: Float
        ) -> AestheticRegionalTargetIntent {
            let shadow = TonalColorVector(
                red: shadowDirection.red,
                green: shadowDirection.green,
                blue: shadowDirection.blue,
                amount: shadowDirection.amount * colorScale
            ).clamped()
            let midtone = TonalColorVector(
                red: midtoneDirection.red,
                green: midtoneDirection.green,
                blue: midtoneDirection.blue,
                amount: midtoneDirection.amount * colorScale
            ).clamped()
            let highlight = TonalColorVector(
                red: highlightDirection.red,
                green: highlightDirection.green,
                blue: highlightDirection.blue,
                amount: highlightDirection.amount * colorScale
            ).clamped()
            return AestheticRegionalTargetIntent(
                tonalStructure: structure,
                groundLuminanceTarget: ground,
                vegetationLuminanceTarget: vegetation,
                skyLuminanceTarget: sky,
                architectureLuminanceTarget: architecture,
                groundVegetationDeltaTarget: (ground != nil && vegetation != nil)
                    ? ground! - vegetation! : nil,
                selectiveColorStrength: selectiveColor,
                midtoneDepth: midtoneDepth,
                environmentCoolStrength: max(abs(warmCoolBalance), abs(greenMagentaBalance))
                    * colorScale * portraitScale,
                warmAccentStrength: max(0, warmCoolBalance) * colorScale * portraitScale,
                ambientDesaturationStrength: (
                    max(0, chromaticEvidence - 0.42) * 0.18 * colorScale * portraitScale
                ).clamped(to: 0...0.16),
                shadowCoolTarget: shadow.amount,
                midtoneCoolTarget: midtone.amount,
                highlightWarmTarget: highlight.amount * 0.12,
                neutralHighlightProtectionTarget: baseIntent.neutralHighlightProtectionTarget,
                warmCoolSeparationTarget: colorDirectionEvidence * colorScale,
                softHighlightTarget: softHighlight,
                shadowColorVectorTarget: shadow,
                midtoneColorVectorTarget: midtone,
                highlightColorVectorTarget: highlight
            )
        }

        func profile(
            identifier: String,
            target: AdaptivePhotographyTarget,
            intent: AestheticRegionalTargetIntent,
            localContrast: Float,
            colorSeparation: Float,
            rationale: String
        ) -> PhotographyTargetProfile {
            PhotographyTargetProfile(
                hypothesisIdentifier: identifier,
                baselineTarget: base.baselineTarget,
                resolvedTarget: target,
                referenceMatch: .unavailable("正式 B 候选只读取当前照片测量；不读取 T、文件名、哈希或场景预设。"),
                referenceInfluence: 0,
                localContrastTarget: localContrast,
                regionalColorSeparationTarget: colorSeparation,
                subjectBackgroundDeltaTarget: base.subjectBackgroundDeltaTarget,
                regionalIntent: intent,
                rationale: base.rationale + [rationale, "PT-AUTOCOLOR-002：该目标必须真实渲染并复测；工程代理不是审美结论。"],
                preservedProperties: base.preservedProperties
            )
        }

        // Candidate 1: organize black, midtone and shoulder placement. Existing
        // source contrast does not cancel the opportunity; endpoint/noise/detail
        // headroom controls how far the midtones may move.
        let tonalDepth = (
            0.045
                + max(0, midtonePlacement - 0.40) * 0.16
                + spatialEvidence * 0.055
                + shadowHeadroom * 0.035
        ) * noiseHeadroom * detailHeadroom
        let tonalLuminance = (
            base.resolvedTarget.luminance - tonalDepth * 0.48
        ).clamped(to: 0.20...0.70)
        let tonalIntent = intent(
            structure: .restrainedDepth,
            ground: baseIntent.groundLuminanceTarget,
            vegetation: baseIntent.vegetationLuminanceTarget,
            sky: baseIntent.skyLuminanceTarget,
            architecture: baseIntent.architectureLuminanceTarget,
            midtoneDepth: tonalDepth.clamped(to: 0.035...0.16),
            selectiveColor: baseIntent.selectiveColorStrength * 0.38,
            colorScale: 0.36,
            softHighlight: (
                0.38 + (1 - highlightHeadroom) * 0.30 + source.highlightRatio * 0.45
            ).clamped(to: 0.36...0.82)
        )
        let tonalTarget = AdaptivePhotographyTarget(
            luminance: tonalLuminance,
            luminanceMinimum: (tonalLuminance - 0.070).clamped(to: 0.16...0.64),
            luminanceMaximum: (tonalLuminance + 0.060).clamped(to: 0.30...0.76),
            contrast: (
                source.contrastRange
                    + max(0, 0.74 - midtoneSpan) * 0.16 * noiseHeadroom
                    - max(0, source.contrastRange - 0.78) * 0.10
            ).clamped(to: 0.42...0.84),
            shadowRatio: (source.shadowRatio + tonalDepth * 0.18)
                .clamped(to: source.blackRatio...0.68),
            highlightRatio: max(
                source.whiteRatio,
                source.highlightRatio - tonalDepth * 0.10
            ),
            saturation: base.resolvedTarget.saturation,
            atmosphereProtection: base.resolvedTarget.atmosphereProtection,
            rationale: "影调结构候选：由 P10/P50/P90、端点、噪声与细节余量重组黑位、中间调及高光肩部。"
        )

        // Candidate 2: organize measured colour density and opposing tonal
        // directions. It deliberately keeps global luminance near the measured
        // baseline so its effect cannot be reduced to a darker copy of candidate 1.
        let colorIntent = intent(
            structure: .continuity,
            ground: baseIntent.groundLuminanceTarget,
            vegetation: baseIntent.vegetationLuminanceTarget,
            sky: baseIntent.skyLuminanceTarget,
            architecture: baseIntent.architectureLuminanceTarget,
            midtoneDepth: max(0.026, baseIntent.midtoneDepth * 0.62),
            selectiveColor: max(baseIntent.selectiveColorStrength, colorDirectionEvidence * 0.28),
            colorScale: 1,
            softHighlight: (0.32 + source.highlightRatio * 0.85).clamped(to: 0.32...0.68)
        )
        let colorTarget = AdaptivePhotographyTarget(
            luminance: base.resolvedTarget.luminance,
            luminanceMinimum: base.resolvedTarget.luminanceMinimum,
            luminanceMaximum: base.resolvedTarget.luminanceMaximum,
            contrast: base.resolvedTarget.contrast,
            shadowRatio: base.resolvedTarget.shadowRatio,
            highlightRatio: base.resolvedTarget.highlightRatio,
            saturation: (
                source.averageSaturation
                    - max(0, chromaticEvidence - 0.52) * 0.045
                    + max(0, 0.24 - source.averageSaturation) * 0.10
            ).clamped(to: 0.08...0.48),
            atmosphereProtection: base.resolvedTarget.atmosphereProtection,
            rationale: "颜色关系候选：由八色域覆盖、低色度中性证据与当前综合色偏生成逐图分级方向；不使用固定冷阴影暖高光向量。"
        )

        // Candidate 3: build spatial hierarchy only where reliable masks exist.
        // Without them, the candidate remains a declared luminance/range/spatial
        // hypothesis and does not pretend that a semantic object was identified.
        let safeRegionalFloor = max(
            0.11,
            percentile.p05 + source.noiseEstimate * 0.12
        ).clamped(to: 0.11...0.25)
        let ground = source.groundMask?.qualityAssessment.isUsable == true
            ? source.groundStatistics : nil
        let vegetation = source.vegetationMask?.qualityAssessment.isUsable == true
            ? source.vegetationStatistics : nil
        let hierarchyDemand = (
            0.045 + spatialEvidence * 0.085 + shadowHeadroom * 0.055
        ) * noiseHeadroom * detailHeadroom
        let hasSemanticHierarchy = ground != nil || vegetation != nil
        // When no object mask is trustworthy, "spatial hierarchy" is executed
        // as an explicitly recorded luminance-range treatment.  A source with
        // many recoverable shadows gets an open-shadow / held-highlight target
        // instead of a second, slightly darker copy of the tonal candidate.
        // These ratios are measured from the current pixels and never imply an
        // object identity.
        let recoverableShadowCoverage = max(0, source.shadowRatio - source.blackRatio)
        let recoverableHighlightCoverage = max(0, source.highlightRatio - source.whiteRatio)
        let rangeOpeningDemand = (
            max(0, recoverableShadowCoverage - 0.055) * 0.58 * noiseHeadroom
        ).clamped(to: 0...0.12)
        let rangeHighlightDemand = (
            max(0, recoverableHighlightCoverage - 0.035) * 0.42
        ).clamped(to: 0...0.10)
        let spatialGround = ground.map {
            ($0.averageLuminance - hierarchyDemand).clamped(to: safeRegionalFloor...0.68)
        }
        let spatialVegetation = vegetation.map {
            let colorLift = max(0, $0.averageSaturation - (ground?.averageSaturation ?? source.averageSaturation))
            return ($0.averageLuminance + colorLift * 0.055)
                .clamped(to: safeRegionalFloor...0.70)
        }
        let spatialIntent = intent(
            structure: .spatialHierarchy,
            ground: spatialGround,
            vegetation: spatialVegetation,
            sky: baseIntent.skyLuminanceTarget,
            architecture: baseIntent.architectureLuminanceTarget,
            midtoneDepth: hasSemanticHierarchy
                ? hierarchyDemand.clamped(to: 0.040...0.17)
                : max(0.018, hierarchyDemand * 0.28),
            selectiveColor: max(baseIntent.selectiveColorStrength, colorDirectionEvidence * 0.16),
            colorScale: 0.64,
            softHighlight: (0.40 + source.highlightRatio * 0.90).clamped(to: 0.40...0.76)
        )
        let spatialLuminance = (
            hasSemanticHierarchy
                ? base.resolvedTarget.luminance - hierarchyDemand * 0.24
                : base.resolvedTarget.luminance + rangeOpeningDemand * 0.18
        ).clamped(to: 0.19...0.70)
        let spatialTarget = AdaptivePhotographyTarget(
            luminance: spatialLuminance,
            luminanceMinimum: (spatialLuminance - 0.065).clamped(to: 0.15...0.64),
            luminanceMaximum: (spatialLuminance + 0.065).clamped(to: 0.30...0.76),
            contrast: (
                source.contrastRange + max(0, 0.70 - midtoneSpan) * 0.12 * noiseHeadroom
            ).clamped(to: 0.42...0.84),
            shadowRatio: hasSemanticHierarchy
                ? base.resolvedTarget.shadowRatio
                : max(source.blackRatio, source.shadowRatio - rangeOpeningDemand),
            highlightRatio: hasSemanticHierarchy
                ? base.resolvedTarget.highlightRatio
                : max(source.whiteRatio, source.highlightRatio - rangeHighlightDemand),
            saturation: base.resolvedTarget.saturation,
            atmosphereProtection: base.resolvedTarget.atmosphereProtection,
            rationale: spatialGround == nil
                ? "空间层次候选：没有可靠对象蒙版，仅使用真实亮度范围与空间梯度，不声称识别道路或主体。"
                : "空间层次候选：可靠区域目标由当前蒙版内亮度、色度、噪声与安全端点求得。"
        )

        return [
            profile(
                identifier: "B-production-tonal-architecture",
                target: tonalTarget,
                intent: tonalIntent,
                localContrast: (source.contrastRange + 0.045 + spatialEvidence * 0.055 * noiseHeadroom)
                    .clamped(to: source.contrastRange...(source.contrastRange + 0.12)),
                colorSeparation: colorDirectionEvidence * 0.18,
                rationale: "候选目标=影调结构；不因原图技术曝光正常或已有反差而取消摄影曲线。"
            ),
            profile(
                identifier: "B-production-color-relationship",
                target: colorTarget,
                intent: colorIntent,
                localContrast: (source.contrastRange + 0.020 * noiseHeadroom)
                    .clamped(to: source.contrastRange...(source.contrastRange + 0.06)),
                colorSeparation: colorDirectionEvidence,
                rationale: "候选目标=色彩主次；分级向量和 HSL 由本图八色域关系连续求得。"
            ),
            profile(
                identifier: "B-production-spatial-hierarchy",
                target: spatialTarget,
                intent: spatialIntent,
                localContrast: (source.contrastRange + 0.035 + spatialEvidence * 0.065 * noiseHeadroom)
                    .clamped(to: source.contrastRange...(source.contrastRange + 0.13)),
                colorSeparation: colorDirectionEvidence * 0.58,
                rationale: "候选目标=空间层次；可靠语义区域优先，缺少时只执行如实标记的范围/空间操作。"
            )
        ]
    }

    /// Rollback baseline for non-internal builds while the photographic master
    /// is undergoing real-image review. This is the exact former production
    /// target selection logic.
    static func measuredProductionLegacy(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> PhotographyTargetProfile {
        let baseline = measuredBaseline(analysis: analysis, problems: problems)
        let reliableSubjectMask = !analysis.containsPersonEvidence
            && analysis.salientSubjectPriorityConfidence >= 0.58
            ? analysis.salientSubjectMask : nil
        let usableMasks = [
            analysis.groundMask,
            analysis.vegetationMask,
            analysis.skyMask,
            analysis.architectureMask,
            analysis.waterMask,
            reliableSubjectMask
        ].compactMap { mask in
            mask?.qualityAssessment.isUsable == true ? mask : nil
        }
        let regionalEvidence = (Float(usableMasks.count) / 3).clamped(to: 0...1)
        let vegetation = analysis.vegetationMask?.qualityAssessment.isUsable == true
            ? analysis.vegetationStatistics : nil
        let warmAccentRegion = vegetation ?? analysis.nonPersonPrimarySubjectStatistics
        let warmAccentEvidence: Float = warmAccentRegion.map { statistics in
            let yellowPresence = (statistics.yellowColorRatio / 0.34).clamped(to: 0...1)
            let yellowSeparation = (
                (statistics.yellowColorRatio - statistics.greenColorRatio * 0.45) / 0.30
            ).clamped(to: 0...1)
            let colorHeadroom = ((0.55 - statistics.averageSaturation) / 0.55)
                .clamped(to: 0.20...1)
            return (yellowPresence * 0.58 + yellowSeparation * 0.42) * colorHeadroom
        } ?? 0
        let lowChromaRegions = [
            analysis.groundMask?.qualityAssessment.isUsable == true
                ? analysis.groundStatistics : nil,
            analysis.skyMask?.qualityAssessment.isUsable == true
                ? analysis.skyStatistics : nil,
            analysis.architectureMask?.qualityAssessment.isUsable == true
                ? analysis.architectureStatistics : nil
        ].compactMap { $0 }
        let neutralEnvironmentEvidence: Float = {
            guard !lowChromaRegions.isEmpty else {
                return ((0.24 - analysis.averageSaturation) / 0.24).clamped(to: 0...0.45)
            }
            let measured = lowChromaRegions.map {
                ((0.30 - $0.averageSaturation) / 0.30).clamped(to: 0...1)
            }.reduce(0, +) / Float(lowChromaRegions.count)
            return measured
        }()
        let mixedLightEvidence = (
            analysis.mixedLightScore * (analysis.highlightSourceCount > 0 ? 1 : 0.35)
        ).clamped(to: 0...1)
        let portraitScale: Float = analysis.containsPersonEvidence ? 0.16 : 1
        let colorSeparationEvidence = (
            warmAccentEvidence * 0.48
                + neutralEnvironmentEvidence * 0.27
                + regionalEvidence * 0.17
                + mixedLightEvidence * 0.08
        ) * portraitScale

        guard colorSeparationEvidence >= 0.34,
              warmAccentEvidence >= 0.34,
              neutralEnvironmentEvidence >= 0.22,
              usableMasks.count >= 2 else {
            return PhotographyTargetProfile(
                hypothesisIdentifier: "B-production-measured-natural",
                baselineTarget: baseline.baselineTarget,
                resolvedTarget: baseline.resolvedTarget,
                referenceMatch: .unavailable("正式 B 不读取摄影参考；自然目标来自当前照片测量。"),
                referenceInfluence: 0,
                localContrastTarget: baseline.localContrastTarget,
                regionalColorSeparationTarget: 0,
                subjectBackgroundDeltaTarget: baseline.subjectBackgroundDeltaTarget,
                regionalIntent: nil,
                rationale: baseline.rationale + [String(
                    format: "PT-PRODUCTION-001 选择测量自然目标：暖色重点证据 %.3f、中性环境 %.3f、可靠区域 %.3f、综合色彩分离证据 %.3f；证据不足时不强套电影色彩。",
                    warmAccentEvidence,
                    neutralEnvironmentEvidence,
                    regionalEvidence,
                    colorSeparationEvidence
                )],
                preservedProperties: baseline.preservedProperties
            )
        }

        let separated = measuredCinematicDiagnostic(analysis: analysis, problems: problems)
        return PhotographyTargetProfile(
            hypothesisIdentifier: "B-production-measured-color-separation",
            baselineTarget: separated.baselineTarget,
            resolvedTarget: separated.resolvedTarget,
            referenceMatch: .unavailable("正式 B 不读取摄影参考；冷暖分离方向来自当前照片的色彩与区域关系。"),
            referenceInfluence: 0,
            localContrastTarget: separated.localContrastTarget,
            regionalColorSeparationTarget: separated.regionalColorSeparationTarget,
            subjectBackgroundDeltaTarget: separated.subjectBackgroundDeltaTarget,
            regionalIntent: separated.regionalIntent,
            rationale: separated.rationale + [String(
                format: "PT-PRODUCTION-001 选择测量冷暖分离目标：暖色重点证据 %.3f、中性环境 %.3f、可靠区域 %.3f、综合色彩分离证据 %.3f；并非按场景名称加载预设。",
                warmAccentEvidence,
                neutralEnvironmentEvidence,
                regionalEvidence,
                colorSeparationEvidence
            )],
            preservedProperties: separated.preservedProperties
        )
    }

    /// PT-AESTHETIC-011: measured balanced cool-cinematic target. The
    /// aesthetic direction is a product constraint, while every magnitude and
    /// every regional target is recomputed from this image's measured pixels.
    /// It never reads a scene name, reference target T or inverse-solved values.
    static func measuredCinematicDiagnostic(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> PhotographyTargetProfile {
        let continuity = measuredBaseline(analysis: analysis, problems: problems)
        let source = analysis
        let noiseHeadroom = (1 - source.noiseEstimate * 2.8).clamped(to: 0.28...1)
        let ground = source.groundMask?.qualityAssessment.isUsable == true
            ? source.groundStatistics : nil
        let vegetation = source.vegetationMask?.qualityAssessment.isUsable == true
            ? source.vegetationStatistics : nil
        let sky = source.skyMask?.qualityAssessment.isUsable == true
            ? source.skyStatistics : nil
        let architecture = source.architectureMask?.qualityAssessment.isUsable == true
            ? source.architectureStatistics : nil
        let reliableCoverage = [
            source.groundMask?.qualityAssessment.isUsable == true ? source.groundMask?.activeCoverage : nil,
            source.vegetationMask?.qualityAssessment.isUsable == true ? source.vegetationMask?.activeCoverage : nil,
            source.skyMask?.qualityAssessment.isUsable == true ? source.skyMask?.activeCoverage : nil,
            source.architectureMask?.qualityAssessment.isUsable == true ? source.architectureMask?.activeCoverage : nil
        ].compactMap { $0 }.reduce(0, +).clamped(to: 0...0.92)
        let hierarchyEvidence: Float = {
            guard let ground, let vegetation else { return 0 }
            let luminanceDominance = ((ground.averageLuminance - vegetation.averageLuminance) / 0.25)
                .clamped(to: 0...1)
            let saturationAdvantage = ((vegetation.averageSaturation - ground.averageSaturation) / 0.24)
                .clamped(to: 0...1)
            return (luminanceDominance * 0.48 + saturationAdvantage * 0.52) * noiseHeadroom
        }()
        let warmAccentEvidence: Float = {
            guard let vegetation else { return 0 }
            let yellowPresence = (vegetation.yellowColorRatio / 0.38).clamped(to: 0...1)
            let yellowDominance = ((vegetation.yellowColorRatio - vegetation.greenColorRatio * 0.42) / 0.34)
                .clamped(to: 0...1)
            let saturationHeadroom = ((0.48 - vegetation.averageSaturation) / 0.48)
                .clamped(to: 0...1)
            return ((yellowPresence * 0.52 + yellowDominance * 0.48) * saturationHeadroom * noiseHeadroom)
                .clamped(to: 0...1)
        }()
        let globalNeutralEvidence = ((0.28 - source.averageSaturation) / 0.28)
            .clamped(to: 0...1) * 0.38
        let groundNeutralEvidence: Float = ground.map { statistics in
            ((0.24 - statistics.averageSaturation) / 0.24).clamped(to: 0...1) * 0.32
        } ?? 0
        let skyNeutralEvidence: Float = sky.map { statistics in
            ((0.18 - statistics.averageSaturation) / 0.18).clamped(to: 0...1) * 0.18
        } ?? 0
        let coverageNeutralEvidence = reliableCoverage * 0.12
        let neutralEnvironmentEvidence = (
            globalNeutralEvidence
                + groundNeutralEvidence
                + skyNeutralEvidence
                + coverageNeutralEvidence
        ).clamped(to: 0...1)
        let portraitScale: Float = source.containsPersonEvidence ? 0.24 : 1
        let balancedDepth = (
            0.018
                + max(0, source.averageLuminance - 0.46) * 0.16
                + hierarchyEvidence * 0.025
        ).clamped(to: 0.018...0.068) * noiseHeadroom
        let targetLuminance = (continuity.resolvedTarget.luminance - balancedDepth)
            .clamped(to: 0.25...0.68)
        let vegetationTarget = vegetation.map {
            ($0.averageLuminance + warmAccentEvidence * 0.008).clamped(to: 0.23...0.63)
        }
        let groundTarget = ground.map { statistics in
            // Balanced D darkens the plane without forcing it below the
            // vegetation. Stronger subject/background re-ordering belongs to
            // E1, which keeps the three diagnostic intentions independent.
            (statistics.averageLuminance - (0.055 + hierarchyEvidence * 0.055))
                .clamped(to: 0.22...0.61)
        }
        let skyTarget = sky.map {
            ($0.averageLuminance - min(0.035, max(0, $0.highlightRatio - 0.08) * 0.08))
                .clamped(to: 0.62...0.9)
        }
        let architectureTarget = architecture.map {
            ($0.averageLuminance - neutralEnvironmentEvidence * 0.012)
                .clamped(to: 0.22...0.69)
        }
        let coolStrength = (0.12 + neutralEnvironmentEvidence * 0.30)
            .clamped(to: 0.12...0.42) * portraitScale
        let warmStrength = (warmAccentEvidence * 0.24)
            .clamped(to: 0...0.24) * portraitScale
        let desaturationStrength = (0.025 + neutralEnvironmentEvidence * 0.075)
            .clamped(to: 0.025...0.10) * portraitScale
        let neutralProtection = source.neutralColorStatistics.map {
            ($0.isReliable ? 0.58 + $0.confidence * 0.34 : 0.48)
                .clamped(to: 0.48...0.92)
        } ?? 0.52
        let tonalCoolScale = portraitScale * noiseHeadroom
        let intent = AestheticRegionalTargetIntent(
            tonalStructure: .continuity,
            groundLuminanceTarget: groundTarget,
            vegetationLuminanceTarget: vegetationTarget,
            skyLuminanceTarget: skyTarget,
            architectureLuminanceTarget: architectureTarget,
            groundVegetationDeltaTarget: (groundTarget != nil && vegetationTarget != nil)
                ? groundTarget! - vegetationTarget! : nil,
            selectiveColorStrength: warmStrength,
            midtoneDepth: balancedDepth,
            environmentCoolStrength: coolStrength,
            warmAccentStrength: warmStrength,
            ambientDesaturationStrength: desaturationStrength,
            shadowCoolTarget: (coolStrength * (0.72 + hierarchyEvidence * 0.18) * tonalCoolScale)
                .clamped(to: 0...0.48),
            midtoneCoolTarget: (coolStrength * (0.48 + neutralEnvironmentEvidence * 0.18) * tonalCoolScale)
                .clamped(to: 0...0.36),
            highlightWarmTarget: (warmStrength * 0.18 * portraitScale).clamped(to: 0...0.045),
            neutralHighlightProtectionTarget: neutralProtection,
            warmCoolSeparationTarget: (warmAccentEvidence * neutralEnvironmentEvidence * portraitScale)
                .clamped(to: 0...0.32),
            softHighlightTarget: (0.32 + max(0, source.highlightRatio - source.whiteRatio) * 1.6)
                .clamped(to: 0.32...0.72)
        )
        let base = continuity.resolvedTarget
        let resolved = AdaptivePhotographyTarget(
            luminance: targetLuminance,
            luminanceMinimum: (targetLuminance - 0.045).clamped(to: 0.20...0.66),
            luminanceMaximum: (targetLuminance + 0.050).clamped(to: 0.30...0.74),
            contrast: max(base.contrast, source.contrastRange - 0.025).clamped(to: 0.48...0.82),
            shadowRatio: base.shadowRatio,
            highlightRatio: base.highlightRatio,
            saturation: (base.saturation - desaturationStrength * 0.025)
                .clamped(to: 0.10...0.45),
            atmosphereProtection: base.atmosphereProtection,
            rationale: String(
                format: "D 平衡冷调电影感由本图实测求得：层级证据 %.3f、暖色证据 %.3f、中性环境证据 %.3f、噪声余量 %.3f；目标亮度 %.3f。",
                hierarchyEvidence, warmAccentEvidence, neutralEnvironmentEvidence,
                noiseHeadroom, targetLuminance
            )
        )
        return PhotographyTargetProfile(
            hypothesisIdentifier: "D-balanced-cool-cinematic",
            baselineTarget: continuity.baselineTarget,
            resolvedTarget: resolved,
            referenceMatch: .unavailable("D 不读取参考目标 T 或反求参数；只使用当前照片测量。"),
            referenceInfluence: 0,
            localContrastTarget: (source.contrastRange + 0.012 + reliableCoverage * 0.018 * noiseHeadroom)
                .clamped(to: source.contrastRange...(source.contrastRange + 0.04)),
            regionalColorSeparationTarget: warmStrength,
            subjectBackgroundDeltaTarget: continuity.subjectBackgroundDeltaTarget,
            regionalIntent: intent,
            rationale: [resolved.rationale, "PT-AESTHETIC-011：冷灰环境、暖色重点和中性色保护是统一目标约束；幅度全部由当前照片测量。区域目标=\(intent.traceSummary)。"],
            preservedProperties: continuity.preservedProperties
        )
    }
}

/// PT-AESTHETIC-005: diagnostic-only, source-measured alternatives to the D
/// continuity target. These are target hypotheses, not looks or scene presets:
/// every value is recomputed from this image's endpoints, noise, reliable masks
/// and regional colour relationships. Human preference remains unknown until a
/// blind comparison is recorded.
enum AestheticTargetHypothesisKind: String, Equatable, Sendable {
    case spatialEmphasis = "E1-spatial-emphasis"
    case restrainedDepth = "E2-restrained-depth"
}

struct AestheticTargetHypothesis: Equatable, Sendable {
    let kind: AestheticTargetHypothesisKind
    let displayName: String
    let profile: PhotographyTargetProfile
    let targetQualityStatus: String
    let evidenceConfidence: Float
    let rationale: [String]
}

struct AestheticTargetHypothesisGenerator {
    func makeHypotheses(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> [AestheticTargetHypothesis] {
        let continuity = PhotographyTargetProfile.measuredCinematicDiagnostic(
            analysis: analysis,
            problems: problems
        )
        let source = analysis
        let noiseHeadroom = (1 - source.noiseEstimate * 2.7).clamped(to: 0.25...1)
        let atmosphereHeadroom = (1 - continuity.resolvedTarget.atmosphereProtection * 0.72)
            .clamped(to: 0.25...1)
        let usableRegionalCoverage = [
            source.groundMask?.qualityAssessment.isUsable == true ? source.groundMask?.activeCoverage : nil,
            source.vegetationMask?.qualityAssessment.isUsable == true ? source.vegetationMask?.activeCoverage : nil,
            source.architectureMask?.qualityAssessment.isUsable == true ? source.architectureMask?.activeCoverage : nil
        ]
            .compactMap { $0 }
            .reduce(0, +)
            .clamped(to: 0...0.9)
        let regionEvidenceConfidence = (
            0.24
                + usableRegionalCoverage * 0.44
                + max(source.sceneRecognitionDiagnostics.topConfidence, source.subjectPriorityProfile.confidence) * 0.22
        ).clamped(to: 0.18...0.82)
        let colorSeparationEvidence: Float = {
            guard
                source.vegetationMask?.qualityAssessment.isUsable == true,
                let vegetation = source.vegetationStatistics
            else { return 0 }
            let yellowEvidence = (vegetation.yellowColorRatio / 0.42).clamped(to: 0...1)
            let greenEvidence = (vegetation.greenColorRatio / 0.30).clamped(to: 0...1)
            let coexistence = min(yellowEvidence, greenEvidence)
            let yellowDominance = max(0, yellowEvidence - greenEvidence * 0.35)
            let saturationHeadroom = ((0.46 - vegetation.averageSaturation) / 0.46)
                .clamped(to: 0...1)
            return (max(coexistence * 0.72, yellowDominance * 0.48) * saturationHeadroom * 0.15)
                .clamped(to: 0...0.13)
        }()
        let portraitColorProtection: Float = source.containsPersonEvidence ? 0.25 : 1
        // Global saturation stays deliberately small. The expressive colour
        // difference is a mask-backed relationship, not a whole-image boost.
        let e1SaturationLift = min(0.012, colorSeparationEvidence * 0.12) * portraitColorProtection
        let e2SaturationLift = min(0.006, colorSeparationEvidence * 0.06) * portraitColorProtection

        let recoverableHighlight = max(0, source.highlightRatio - source.whiteRatio)
        let endpointPressure = (
            recoverableHighlight * 0.14 + max(0, source.whiteRatio - 0.035) * 0.10
        ).clamped(to: 0...0.035)
        let spatialDepthOpportunity = (
            max(0, source.averageLuminance - 0.42) * 0.22
                + usableRegionalCoverage * 0.035
        ) * noiseHeadroom * atmosphereHeadroom
        let e1LuminanceShift = -(endpointPressure + spatialDepthOpportunity)
            .clamped(to: 0.018...0.095)
        let e1Luminance = (continuity.resolvedTarget.luminance + e1LuminanceShift)
            .clamped(to: 0.25...0.68)
        let e1Contrast = max(
            continuity.resolvedTarget.contrast,
            source.contrastRange - max(0, source.contrastRange - 0.70) * 0.24
        ).clamped(to: 0.50...0.82)

        let reliableGround = source.groundMask?.qualityAssessment.isUsable == true
            ? source.groundStatistics : nil
        let reliableVegetation = source.vegetationMask?.qualityAssessment.isUsable == true
            ? source.vegetationStatistics : nil
        let reliableSky = source.skyMask?.qualityAssessment.isUsable == true
            ? source.skyStatistics : nil
        let reliableArchitecture = source.architectureMask?.qualityAssessment.isUsable == true
            ? source.architectureStatistics : nil
        let hierarchyEvidence: Float = {
            guard let ground = reliableGround, let vegetation = reliableVegetation else { return 0 }
            let luminanceDominance = max(0, ground.averageLuminance - vegetation.averageLuminance)
                .clamped(to: 0...0.28) / 0.28
            let colorAdvantage = max(0, vegetation.averageSaturation - ground.averageSaturation)
                .clamped(to: 0...0.28) / 0.28
            let coverageBalance = min(
                source.groundMask?.activeCoverage ?? 0,
                source.vegetationMask?.activeCoverage ?? 0
            ) / max(0.001, max(
                source.groundMask?.activeCoverage ?? 0,
                source.vegetationMask?.activeCoverage ?? 0
            ))
            return (luminanceDominance * 0.42 + colorAdvantage * 0.38 + coverageBalance * 0.20)
                .clamped(to: 0...1) * noiseHeadroom
        }()
        let spatialHierarchyDepth = (0.055 + hierarchyEvidence * 0.115 + colorSeparationEvidence * 0.20)
            .clamped(to: 0.055...0.18)
        let e1VegetationTarget = reliableVegetation.map { statistics in
            (statistics.averageLuminance + 0.012 + hierarchyEvidence * 0.018)
                .clamped(to: 0.24...0.64)
        }
        let e1GroundTarget = reliableGround.map { ground in
            let relationship = e1VegetationTarget.map { $0 - spatialHierarchyDepth }
            let measuredDepth = ground.averageLuminance - (0.045 + hierarchyEvidence * 0.08)
            return min(relationship ?? measuredDepth, measuredDepth).clamped(to: 0.20...0.60)
        }
        let e1SkyTarget = reliableSky.map { statistics in
            min(statistics.averageLuminance, max(e1Luminance + 0.17, 0.69))
                .clamped(to: 0.62...0.90)
        }
        let e1ArchitectureTarget = reliableArchitecture.map { statistics in
            (statistics.averageLuminance - hierarchyEvidence * 0.018)
                .clamped(to: 0.22...0.68)
        }
        let e1RegionalIntent = AestheticRegionalTargetIntent(
            tonalStructure: .spatialHierarchy,
            groundLuminanceTarget: e1GroundTarget,
            vegetationLuminanceTarget: e1VegetationTarget,
            skyLuminanceTarget: e1SkyTarget,
            architectureLuminanceTarget: e1ArchitectureTarget,
            groundVegetationDeltaTarget: (e1GroundTarget != nil && e1VegetationTarget != nil)
                ? -spatialHierarchyDepth : nil,
            selectiveColorStrength: colorSeparationEvidence * portraitColorProtection,
            midtoneDepth: max(0.055, spatialDepthOpportunity).clamped(to: 0.055...0.13),
            environmentCoolStrength: (0.32 + hierarchyEvidence * 0.30)
                .clamped(to: 0.32...0.62) * portraitColorProtection,
            warmAccentStrength: (0.08 + colorSeparationEvidence * 1.55)
                .clamped(to: 0.08...0.27) * portraitColorProtection,
            ambientDesaturationStrength: (0.07 + hierarchyEvidence * 0.07)
                .clamped(to: 0.07...0.14) * portraitColorProtection,
            shadowCoolTarget: (0.22 + hierarchyEvidence * 0.22)
                .clamped(to: 0.22...0.44) * portraitColorProtection,
            midtoneCoolTarget: (0.15 + hierarchyEvidence * 0.16)
                .clamped(to: 0.15...0.31) * portraitColorProtection,
            highlightWarmTarget: (0.012 + colorSeparationEvidence * 0.10)
                .clamped(to: 0.012...0.04) * portraitColorProtection,
            neutralHighlightProtectionTarget: 0.78,
            warmCoolSeparationTarget: (0.10 + colorSeparationEvidence * 1.1)
                .clamped(to: 0.10...0.32) * portraitColorProtection,
            softHighlightTarget: (0.40 + recoverableHighlight * 1.2).clamped(to: 0.40...0.74)
        )
        let e1Target = AdaptivePhotographyTarget(
            luminance: e1Luminance,
            luminanceMinimum: (e1Luminance - 0.040).clamped(to: 0.20...0.66),
            luminanceMaximum: (e1Luminance + 0.045).clamped(to: 0.30...0.73),
            contrast: e1Contrast,
            shadowRatio: continuity.resolvedTarget.shadowRatio,
            highlightRatio: continuity.resolvedTarget.highlightRatio,
            saturation: (continuity.resolvedTarget.saturation + e1SaturationLift)
                .clamped(to: 0.12...0.46),
            atmosphereProtection: continuity.resolvedTarget.atmosphereProtection,
            rationale: String(
                format: "E1 由本图区域覆盖 %.3f、源亮度 %.3f、源反差 %.3f、可恢复高光 %.3f、噪声余量 %.3f 求得；目标亮度 %.3f、反差 %.3f。",
                usableRegionalCoverage,
                source.averageLuminance,
                source.contrastRange,
                recoverableHighlight,
                noiseHeadroom,
                e1Luminance,
                e1Contrast
            )
        )
        let e1Profile = PhotographyTargetProfile(
            hypothesisIdentifier: AestheticTargetHypothesisKind.spatialEmphasis.rawValue,
            baselineTarget: continuity.baselineTarget,
            resolvedTarget: e1Target,
            referenceMatch: .unavailable("E1 不读取摄影参考；目标只来自当前照片测量。"),
            referenceInfluence: 0,
            localContrastTarget: (source.contrastRange + usableRegionalCoverage * 0.030 * noiseHeadroom)
                .clamped(to: source.contrastRange...(source.contrastRange + 0.055)),
            regionalColorSeparationTarget: colorSeparationEvidence,
            subjectBackgroundDeltaTarget: continuity.subjectBackgroundDeltaTarget,
            regionalIntent: e1RegionalIntent,
            rationale: [
                e1Target.rationale,
                "区域目标=\(e1RegionalIntent.traceSummary)。只重组本图已有空间与颜色关系，不创建光源、颜色或主体。"
            ],
            preservedProperties: continuity.preservedProperties
        )

        let lowKeyHeadroom = (
            max(0, source.averageLuminance - 0.38)
                * noiseHeadroom
                * atmosphereHeadroom
        ).clamped(to: 0...0.26)
        let e2AdditionalDepth = (0.045 + lowKeyHeadroom * 0.26 + usableRegionalCoverage * 0.022)
            .clamped(to: 0.045...0.125)
        let e2Luminance = (continuity.resolvedTarget.luminance - e2AdditionalDepth)
            .clamped(to: 0.24...0.63)
        let e2Contrast = max(
            continuity.resolvedTarget.contrast,
            source.contrastRange - max(0, source.contrastRange - 0.68) * 0.34
        ).clamped(to: 0.48...0.80)
        let restrainedDepthStrength = (
            0.035 + lowKeyHeadroom * 0.18 + usableRegionalCoverage * 0.025
        ).clamped(to: 0.035...0.11) * noiseHeadroom
        let e2VegetationTarget = reliableVegetation.map { statistics in
            (statistics.averageLuminance - restrainedDepthStrength * 0.38)
                .clamped(to: 0.22...0.58)
        }
        let e2GroundTarget = reliableGround.map { statistics in
            (statistics.averageLuminance - restrainedDepthStrength)
                .clamped(to: 0.20...0.57)
        }
        let e2SkyTarget = reliableSky.map { statistics in
            min(statistics.averageLuminance, max(e2Luminance + 0.20, 0.66))
                .clamped(to: 0.60...0.86)
        }
        let e2ArchitectureTarget = reliableArchitecture.map { statistics in
            (statistics.averageLuminance - restrainedDepthStrength * 0.55)
                .clamped(to: 0.20...0.62)
        }
        let e2Delta: Float? = {
            guard let ground = e2GroundTarget, let vegetation = e2VegetationTarget else { return nil }
            return ground - vegetation
        }()
        let e2RegionalIntent = AestheticRegionalTargetIntent(
            tonalStructure: .restrainedDepth,
            groundLuminanceTarget: e2GroundTarget,
            vegetationLuminanceTarget: e2VegetationTarget,
            skyLuminanceTarget: e2SkyTarget,
            architectureLuminanceTarget: e2ArchitectureTarget,
            groundVegetationDeltaTarget: e2Delta,
            selectiveColorStrength: colorSeparationEvidence * 0.46 * portraitColorProtection,
            midtoneDepth: max(0.09, restrainedDepthStrength).clamped(to: 0.09...0.16),
            environmentCoolStrength: (0.48 + lowKeyHeadroom * 0.85)
                .clamped(to: 0.48...0.72) * portraitColorProtection,
            warmAccentStrength: (0.055 + colorSeparationEvidence * 1.05)
                .clamped(to: 0.055...0.19) * portraitColorProtection,
            ambientDesaturationStrength: (0.11 + lowKeyHeadroom * 0.22)
                .clamped(to: 0.11...0.17) * portraitColorProtection,
            shadowCoolTarget: (0.30 + lowKeyHeadroom * 0.72)
                .clamped(to: 0.30...0.50) * portraitColorProtection,
            midtoneCoolTarget: (0.22 + lowKeyHeadroom * 0.50)
                .clamped(to: 0.22...0.38) * portraitColorProtection,
            highlightWarmTarget: (0.008 + colorSeparationEvidence * 0.07)
                .clamped(to: 0.008...0.03) * portraitColorProtection,
            neutralHighlightProtectionTarget: 0.84,
            warmCoolSeparationTarget: (0.08 + colorSeparationEvidence * 0.88)
                .clamped(to: 0.08...0.25) * portraitColorProtection,
            softHighlightTarget: (0.48 + recoverableHighlight * 1.35).clamped(to: 0.48...0.78)
        )
        let e2Target = AdaptivePhotographyTarget(
            luminance: e2Luminance,
            luminanceMinimum: (e2Luminance - 0.045).clamped(to: 0.19...0.61),
            luminanceMaximum: (e2Luminance + 0.050).clamped(to: 0.28...0.70),
            contrast: e2Contrast,
            shadowRatio: max(source.blackRatio, continuity.resolvedTarget.shadowRatio - lowKeyHeadroom * 0.018),
            highlightRatio: continuity.resolvedTarget.highlightRatio,
            saturation: (continuity.resolvedTarget.saturation + e2SaturationLift)
                .clamped(to: 0.12...0.44),
            atmosphereProtection: continuity.resolvedTarget.atmosphereProtection,
            rationale: String(
                format: "E2 由本图暗调余量 %.3f、区域覆盖 %.3f、噪声余量 %.3f 求得；目标亮度 %.3f、反差 %.3f，并保持源黑位为硬边界。",
                lowKeyHeadroom,
                usableRegionalCoverage,
                noiseHeadroom,
                e2Luminance,
                e2Contrast
            )
        )
        let e2Profile = PhotographyTargetProfile(
            hypothesisIdentifier: AestheticTargetHypothesisKind.restrainedDepth.rawValue,
            baselineTarget: continuity.baselineTarget,
            resolvedTarget: e2Target,
            referenceMatch: .unavailable("E2 不读取摄影参考；目标只来自当前照片测量。"),
            referenceInfluence: 0,
            localContrastTarget: (source.contrastRange + usableRegionalCoverage * 0.020 * noiseHeadroom)
                .clamped(to: source.contrastRange...(source.contrastRange + 0.040)),
            regionalColorSeparationTarget: colorSeparationEvidence * 0.82,
            subjectBackgroundDeltaTarget: continuity.subjectBackgroundDeltaTarget,
            regionalIntent: e2RegionalIntent,
            rationale: [
                e2Target.rationale,
                "区域目标=\(e2RegionalIntent.traceSummary)。暗调假设只有技术可行性，不代表自动审美优胜；必须盲测。"
            ],
            preservedProperties: continuity.preservedProperties
        )

        return [
            AestheticTargetHypothesis(
                kind: .spatialEmphasis,
                displayName: "E1 动态空间层次",
                profile: e1Profile,
                targetQualityStatus: "uncertain_pending_render_and_human_review",
                evidenceConfidence: regionEvidenceConfidence,
                rationale: e1Profile.rationale
            ),
            AestheticTargetHypothesis(
                kind: .restrainedDepth,
                displayName: "E2 动态克制暗调",
                profile: e2Profile,
                targetQualityStatus: "uncertain_pending_render_and_human_review",
                evidenceConfidence: min(regionEvidenceConfidence, 0.68),
                rationale: e2Profile.rationale
            )
        ]
    }
}

struct PhotographyReferenceTargetGenerator {
    func makeProfile(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        matchResult: PhotographyReferenceMatchResult
    ) -> PhotographyTargetProfile {
        let baseline = AdaptivePhotographyTargetGenerator().makeTarget(
            analysis: analysis,
            problems: problems
        )
        guard matchResult.isApplicable else {
            return PhotographyTargetProfile(
                hypothesisIdentifier: "C-reference-calibration",
                baselineTarget: baseline,
                resolvedTarget: baseline,
                referenceMatch: matchResult,
                referenceInfluence: 0,
                localContrastTarget: baseline.contrast,
                regionalColorSeparationTarget: 0,
                subjectBackgroundDeltaTarget: nil,
                rationale: [matchResult.fallbackReason ?? "参考适用性不足，未修改逐图目标。"],
                preservedProperties: defaultProtections(analysis: analysis)
            )
        }

        let weighted = weightedReferenceVector(matchResult.matches)
        let confidence = matchResult.confidence
        let atmosphereLimit = max(0.04, 1 - baseline.atmosphereProtection * 0.72)
        let portraitLimit: Float = analysis.faceCount > 0 ? 0.45 : 1
        let influence = min(0.16, max(0.04, (confidence - 0.48) * 0.30))
            * atmosphereLimit
            * portraitLimit

        let luminanceShift = bounded(
            (weighted.averageLuminance - baseline.luminance) * influence,
            -0.014...0.014
        )
        let contrastShift = bounded(
            (weighted.contrastRange - baseline.contrast) * influence,
            -0.014...0.014
        )
        let shadowShift = bounded(
            (weighted.shadowRatio - baseline.shadowRatio) * influence,
            -0.012...0.012
        )
        let highlightShift = bounded(
            (weighted.highlightRatio - baseline.highlightRatio) * influence,
            -0.010...0.010
        )
        let saturationShift = bounded(
            (weighted.averageSaturation - baseline.saturation) * influence,
            -0.012...0.012
        )
        let resolvedLuminance = bounded(baseline.luminance + luminanceShift, 0.27...0.54)
        let resolved = AdaptivePhotographyTarget(
            luminance: resolvedLuminance,
            luminanceMinimum: bounded(baseline.luminanceMinimum + luminanceShift, 0.22...0.52),
            luminanceMaximum: bounded(baseline.luminanceMaximum + luminanceShift, 0.34...0.62),
            contrast: bounded(baseline.contrast + contrastShift, 0.44...0.68),
            shadowRatio: bounded(baseline.shadowRatio + shadowShift, analysis.blackRatio...analysis.shadowRatio + 0.02),
            highlightRatio: bounded(baseline.highlightRatio + highlightShift, analysis.whiteRatio...analysis.highlightRatio + 0.02),
            saturation: bounded(baseline.saturation + saturationShift, 0.12...0.48),
            atmosphereProtection: baseline.atmosphereProtection,
            rationale: baseline.rationale + String(
                format: " 参考仅在诊断模式下以 %.1f%% 权重校准目标：亮度 %+.3f、反差 %+.3f、阴影 %+.3f、高光 %+.3f、饱和 %+.3f；不复制白平衡、HSL、曲线或局部参数。",
                influence * 100,
                luminanceShift,
                contrastShift,
                shadowShift,
                highlightShift,
                saturationShift
            )
        )
        let subjectDelta: Float?
        if analysis.salientSubjectPriorityConfidence >= 0.58,
           let statistics = analysis.salientSubjectStatistics {
            let currentDelta = statistics.averageLuminance - analysis.averageLuminance
            let correction = bounded(
                (weighted.centerLuminanceDelta - currentDelta) * influence,
                -0.035...0.035
            )
            subjectDelta = currentDelta + correction
        } else {
            subjectDelta = nil
        }
        return PhotographyTargetProfile(
            hypothesisIdentifier: "C-reference-calibration",
            baselineTarget: baseline,
            resolvedTarget: resolved,
            referenceMatch: matchResult,
            referenceInfluence: influence,
            localContrastTarget: bounded(
                baseline.contrast + (weighted.localContrast - 0.12) * influence * 0.4,
                0.44...0.68
            ),
            regionalColorSeparationTarget: 0,
            subjectBackgroundDeltaTarget: subjectDelta,
            rationale: [
                "先由当前照片测量生成基线，再用通过适用性门控的参考统计做有限校准。",
                "参考置信度 \(Int((confidence * 100).rounded()))%，实际影响权重 \(String(format: "%.1f", influence * 100))%。",
                "参考只提供目标关系，不提供可直接迁移的滑块参数。"
            ],
            preservedProperties: defaultProtections(analysis: analysis)
        )
    }

    private func weightedReferenceVector(
        _ matches: [PhotographyReferenceMatch]
    ) -> PhotographyReferenceFeatureVector {
        let selected = Array(matches.prefix(3))
        let total = max(0.0001, selected.reduce(Float(0)) { $0 + max(0.01, $1.similarity) })
        func value(_ keyPath: KeyPath<PhotographyReferenceFeatureVector, Float>) -> Float {
            selected.reduce(Float(0)) { partial, match in
                partial + match.record.vector[keyPath: keyPath] * max(0.01, match.similarity) / total
            }
        }
        return PhotographyReferenceFeatureVector(
            averageLuminance: value(\.averageLuminance),
            contrastRange: value(\.contrastRange),
            shadowRatio: value(\.shadowRatio),
            highlightRatio: value(\.highlightRatio),
            averageSaturation: value(\.averageSaturation),
            redAverage: value(\.redAverage),
            greenAverage: value(\.greenAverage),
            blueAverage: value(\.blueAverage),
            neutralCoverage: value(\.neutralCoverage),
            warmPixelRatio: value(\.warmPixelRatio),
            coolPixelRatio: value(\.coolPixelRatio),
            localContrast: value(\.localContrast),
            gradientEnergy: value(\.gradientEnergy),
            centerLuminanceDelta: value(\.centerLuminanceDelta),
            centerSaturationDelta: value(\.centerSaturationDelta)
        )
    }

    private func defaultProtections(analysis: PhotoAnalysis) -> [String] {
        var items = [
            "原始现场冷暖氛围",
            "真实光源与已剪切高光",
            "未被可靠蒙版覆盖的区域",
            "参考图的绝对白平衡、HSL、曲线和内容特征"
        ]
        if analysis.faceCount > 0 {
            items.append("人物身份、五官、肤色色相、皮肤纹理与体型")
        }
        return items
    }

    private func bounded(_ value: Float, _ range: ClosedRange<Float>) -> Float {
        min(range.upperBound, max(range.lowerBound, value))
    }
}
