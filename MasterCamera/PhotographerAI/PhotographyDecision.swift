import Foundation

struct PhotographyDecision: Equatable, Sendable {
    let targetProfileIdentifier: String
    let sceneStrategy: SceneStrategy
    let context: PhotographyContext
    let aestheticTarget: AestheticTarget
    let adaptiveTarget: AdaptivePhotographyTarget
    let intent: String
    let actions: [PhotographyAction]
    let treatmentPlan: PhotographyTreatmentPlan
    let recipe: AutomaticEditingRecipe
    let parameterEvidence: [PhotographyParameterEvidence]
    let recipeLifecycle: [PhotographyRecipeLifecycleSnapshot]
    let aestheticPlan: AestheticPhotographyPlan?
    /// Measurement-derived regional tone controls. Production B and diagnostics
    /// share this one plan; every caller must pass it to the Core Image render
    /// that produces the corresponding pixels.
    let adaptiveRegionalTonePlan: AdaptiveRegionalTonePlan?

    var summaryText: String {
        let actionText = actions.map(\.title).joined(separator: ", ")
        return "\(sceneStrategy.title): \(actionText)"
    }

    func replacingRecipe(
        with recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis
    ) -> PhotographyDecision {
        replacingRecipe(
            with: recipe,
            analysis: analysis,
            adaptiveRegionalTonePlan: adaptiveRegionalTonePlan
        )
    }

    /// Carries the exact regional plan selected by render feedback into the
    /// final production decision.  Keeping the old two-argument overload makes
    /// existing callers preserve their original plan explicitly.
    func replacingRecipe(
        with recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis,
        adaptiveRegionalTonePlan regionalTonePlan: AdaptiveRegionalTonePlan?
    ) -> PhotographyDecision {
        let refreshedTreatments = treatmentPlan.regionalTreatments.compactMap { treatment -> RegionalTreatment? in
            guard [.subject, .ground, .vegetation, .water, .architecture].contains(treatment.region) else {
                if treatment.region == .sky {
                    let requested = abs(recipe.skyExposureEV) > 0.001
                        || recipe.skyHighlightAmount < 0.999
                        || abs(recipe.skySaturation - 1) > 0.001
                    guard requested else { return nil }
                    return RegionalTreatment(
                        region: .sky,
                        objective: treatment.objective,
                        reason: treatment.reason,
                        parameters: String(
                            format: "sky EV=%+.3f highlights=%.3f saturation=%.3f",
                            recipe.skyExposureEV,
                            recipe.skyHighlightAmount,
                            recipe.skySaturation
                        ),
                        maximumSafeAdjustment: treatment.maximumSafeAdjustment,
                        confidence: treatment.confidence,
                        fallback: treatment.fallback
                    )
                }
                return treatment
            }
            guard let adjustment = RegionalPixelAdjustment.make(
                region: treatment.region,
                analysis: analysis,
                recipe: recipe
            ) else { return nil }
            return RegionalTreatment(
                region: treatment.region,
                objective: treatment.objective,
                reason: adjustment.reason,
                parameters: adjustment.traceSummary,
                maximumSafeAdjustment: treatment.maximumSafeAdjustment,
                confidence: adjustment.confidence,
                fallback: adjustment.fallback
            )
        }
        return PhotographyDecision(
            targetProfileIdentifier: targetProfileIdentifier,
            sceneStrategy: sceneStrategy,
            context: context,
            aestheticTarget: aestheticTarget,
            adaptiveTarget: adaptiveTarget,
            intent: intent,
            actions: actions,
            treatmentPlan: PhotographyTreatmentPlan(
                finalLook: treatmentPlan.finalLook,
                lightingDesign: treatmentPlan.lightingDesign,
                regionalTreatments: refreshedTreatments,
                portraitProtection: treatmentPlan.portraitProtection
            ),
            recipe: recipe,
            parameterEvidence: parameterEvidence.map { $0.refreshingActualValue(from: recipe) },
            recipeLifecycle: recipeLifecycle,
            aestheticPlan: aestheticPlan,
            adaptiveRegionalTonePlan: regionalTonePlan
        )
    }
}

/// A per-image destination expressed as measurable relationships.  It is not a
/// scene preset: every value is derived from the current image statistics and is
/// carried into candidate evaluation so the renderer can be judged against the
/// same target that produced its parameters.
struct AdaptivePhotographyTarget: Equatable, Sendable {
    let luminance: Float
    let luminanceMinimum: Float
    let luminanceMaximum: Float
    let contrast: Float
    let shadowRatio: Float
    let highlightRatio: Float
    let saturation: Float
    let atmosphereProtection: Float
    let rationale: String

    var summaryText: String {
        String(
            format: "亮度 %.3f（%.3f...%.3f）· 反差 %.3f · 阴影 %.3f · 高光 %.3f · 饱和度 %.3f · 氛围保护 %.0f%%",
            luminance,
            luminanceMinimum,
            luminanceMaximum,
            contrast,
            shadowRatio,
            highlightRatio,
            saturation,
            atmosphereProtection * 100
        )
    }
}

enum PhotographyParameterDecisionStatus: String, Equatable, Sendable {
    case planned
    case notNeeded
    case disabledBySafety
}

/// Stable links from executable decisions to the persistent photography
/// knowledge base in `PhotographyKnowledge`.
enum PhotographyKnowledgeRuleID: String, Equatable, Hashable, Sendable {
    case toneHistogramRegions = "PT-TONE-001"
    case noiseAwareShadowRecovery = "PT-TONE-002"
    case measuredToneCurve = "PT-TONE-003"
    case neutralEvidenceWhiteBalance = "PT-COLOR-001"
    case mixedLightPreservation = "PT-COLOR-002"
    case colorSpaceIntegrity = "PT-COLOR-003"
    case reliableSemanticMask = "PT-LOCAL-001"
    case luminanceMaskFallback = "PT-LOCAL-002"
    case saliencyIsNotIdentity = "PT-LOCAL-003"
    case noiseAwareDetail = "PT-DETAIL-001"
    case edgeAwareSharpening = "PT-DETAIL-002"
    case portraitSourceRelativeProtection = "PT-PORTRAIT-001"
    case skinIsNotNeutralReference = "PT-PORTRAIT-002"
    case technicalAndPreferenceLayers = "PT-QA-001"
    case explainableFallback = "PT-QA-002"
    case referenceApplicabilityGate = "PT-REF-001"
    case referenceTargetCalibration = "PT-REF-002"
    case referenceValidationIsolation = "PT-REF-003"
    case semanticEvidenceBoundary = "PT-UNDERSTANDING-001"
    case structuredRegionEvidence = "PT-UNDERSTANDING-002"
    case evidenceBasedPhotographyDiagnosis = "PT-DIAGNOSIS-001"
    case measuredVisualHierarchy = "PT-AESTHETIC-001"
    case regionalColorHarmony = "PT-AESTHETIC-002"
    case atmospherePreservation = "PT-AESTHETIC-003"
    case renderMeasureFeedback = "PT-AESTHETIC-004"
    case measuredTargetHypotheses = "PT-AESTHETIC-005"
    case separatedAestheticAssessment = "PT-AESTHETIC-006"
    case measuredRegionalToneExpression = "PT-AESTHETIC-007"
    case measuredRegionalRenderFeedback = "PT-AESTHETIC-008"
    case measuredIntentSelection = "PT-AESTHETIC-009"
    case renderedTargetExploration = "PT-AESTHETIC-010"
    case measuredCoolCinematicStandard = "PT-AESTHETIC-011"
    case productionMeasuredAutomaticEdit = "PT-PRODUCTION-001"
    case parameterFreedom = "PT-PARAMETER-FREEDOM-001"
    case autonomousJointOptimization = "PT-AUTOPHOTOGRAPHY-003"
    case independentParameterOptimization = "PT-INDEPENDENT-SOLVER-004"
    case protectedRegionalBlend = "PT-QA-003"
    case parameterLifecycleAudit = "PT-QA-004"
    case attributedNeutralProtection = "PT-QA-005"
    case humanPreferenceCalibration = "PT-PREF-001"
    case candidateGenerationSelectionSeparation = "PT-PREF-002"
    case v2MeasuredIntent = "PT-V2-INTENT-001"
    case v2AdaptiveLook = "PT-V2-LOOK-001"
    case v2ProvisionalSelection = "PT-V2-SELECT-001"
}

/// PT-QA-005 is deliberately a small shared contract: the app performs pixel
/// sampling, while this policy assigns samples and applies the unchanged
/// protected-neutral threshold.
enum NeutralToneSafetyBucket: Equatable, Sendable {
    case protected
    case intentionalTone
}

struct NeutralToneSafetyAttribution: Sendable {
    static let minimumProtectedCoverage: Float = 0.015
    static let protectedLuminanceLossThreshold: Float = -0.065

    static func bucket(
        isHardProtected: Bool,
        isIntentionalTone: Bool
    ) -> NeutralToneSafetyBucket {
        isIntentionalTone && !isHardProtected ? .intentionalTone : .protected
    }

    static func hasProtectedLuminanceLoss(
        coverage: Float,
        luminanceShift: Float
    ) -> Bool {
        coverage >= minimumProtectedCoverage
            && luminanceShift < protectedLuminanceLossThreshold
    }
}

/// A plan is deliberately separate from the global recipe: it records the
/// exact mask-backed controls that D will send to the pixel renderer.  Values
/// are solved from the current image's measured regions, never from a scene
/// label or a stored look.
struct AdaptiveRegionalTonePlan: Equatable, Sendable {
    let adjustments: [ManualRegionalToneAdjustment]
    let evidence: [String]

    var traceSummary: String {
        guard !adjustments.isEmpty else { return "无可靠区域需要增强影调" }
        return evidence.joined(separator: " | ")
    }

    /// Neutral pixels inside these regions are intentionally being reorganised
    /// by a measured tone plan. They are still checked for clipping, detail loss
    /// and mask-boundary artefacts, but must not be mixed with protected white or
    /// grey objects when evaluating neutral luminance preservation.
    var intentionalNeutralToneRegions: [TreatmentRegion] {
        adjustments.compactMap { adjustment in
            let hasIntentionalDepth = adjustment.exposureEV < -0.08
                || adjustment.lowerMidtoneLift < -0.03
                || adjustment.midtoneBias < -0.03
                || adjustment.blackPoint > 0.008
            return hasIntentionalDepth ? adjustment.region : nil
        }
    }
}

/// The source image and analysis are constant within one chooseFinalEdit call.
/// A formatted trace omits controls and rounds others, so only the full inputs
/// can establish that a previously measured preview is reusable.
struct PhotographyPreviewInput: Equatable, Sendable {
    let recipe: AutomaticEditingRecipe
    let regionalPlan: AdaptiveRegionalTonePlan?
}

/// Records where a dynamically solved recipe was changed before rendering.
/// These snapshots are diagnostic evidence only; they never provide a second
/// parameter source. The final entry is the exact global recipe sent to the
/// Core Image renderer.
struct PhotographyRecipeLifecycleSnapshot: Codable, Equatable, Sendable {
    let stage: String
    let recipeSummary: String
    let changes: [String]
}

/// Pure export policy shared by the iOS ZIP exporter and decision-core tests.
/// An image is exportable only when the same candidate record says that its
/// exact stage executed. This prevents stale previews from impersonating an
/// unavailable or rejected candidate.
struct DiagnosticCandidateExportPolicy {
    static func resolvedStageName(
        stateNames: [String],
        unavailableReasons: [String],
        imageStageName: String?
    ) -> String? {
        guard
            stateNames.contains("executed"),
            !stateNames.contains("unavailable"),
            unavailableReasons.isEmpty,
            let imageStageName,
            !imageStageName.isEmpty
        else { return nil }
        return imageStageName
    }
}

/// Metadata-only representation for future licensed reference pairs. It does
/// not contain a preset and is not consumed as a scene-to-recipe lookup.
struct PhotographyReferenceRecord: Codable, Equatable, Sendable {
    let id: String
    let license: PhotographyReferenceLicense
    let originalPath: String
    let editedPath: String
    let adjustmentRecordPath: String?
    let photographerNotes: String?
    let sceneAnalysis: PhotographyReferenceSceneAnalysis?
    let goals: [String]
    let protectedRegions: [String]
    let validation: PhotographyReferenceValidation
}

struct PhotographyReferenceLicense: Codable, Equatable, Sendable {
    let owner: String
    let grant: String
    let evidencePath: String
}

struct PhotographyReferenceSceneAnalysis: Codable, Equatable, Sendable {
    let lighting: String
    let subjects: [String]
    let background: String
}

struct PhotographyReferenceValidation: Codable, Equatable, Sendable {
    let reviewer: String?
    let date: String?
    let decision: PhotographyReferenceValidationDecision
    let notes: String?
}

enum PhotographyReferenceValidationDecision: String, Codable, Equatable, Sendable {
    case pending
    case accepted
    case rejected
}

/// V9 keeps the reason for every important pixel parameter beside the executable
/// recipe. This is intentionally typed data instead of a free-form prompt so the
/// diagnostic UI can show measurement -> target -> bounded value without claiming
/// that a generated plan was rendered when it was not.
enum PhotographyParameterKey: String, Equatable, Hashable, Sendable {
    case exposure
    case brightness
    case highlights
    case shadows
    case contrast
    case toneCurve
    case whitePoint
    case blackPoint
    case temperature
    case tint
    case hue
    case saturation
    case vibrance
    case localContrast
    case midtoneContrast
    case shadowColor
    case midtoneColor
    case highlightColor
    case localExposure
    case localHighlights
    case localShadows
    case localColor
    case localTexture
    case noiseReduction
    case sharpening
    case luminanceMask
    case orangeHSL
    case yellowHSL
    case greenHSL
    case blueHSL
}

struct PhotographyParameterEvidence: Equatable, Sendable {
    let key: PhotographyParameterKey
    let purpose: String
    let inputEvidence: String
    let target: String
    let minimumValue: Float
    let maximumValue: Float
    let actualValue: Float
    let expectedResult: String
    let fallbackBehavior: String
    let affectedRegion: TreatmentRegion
    let decisionStatus: PhotographyParameterDecisionStatus
    let knowledgeRuleIDs: [PhotographyKnowledgeRuleID]

    func appendingKnowledgeRules(
        _ additionalRules: [PhotographyKnowledgeRuleID]
    ) -> PhotographyParameterEvidence {
        PhotographyParameterEvidence(
            key: key,
            purpose: purpose,
            inputEvidence: inputEvidence,
            target: target,
            minimumValue: minimumValue,
            maximumValue: maximumValue,
            actualValue: actualValue,
            expectedResult: expectedResult,
            fallbackBehavior: fallbackBehavior,
            affectedRegion: affectedRegion,
            decisionStatus: decisionStatus,
            knowledgeRuleIDs: Array(Set(knowledgeRuleIDs + additionalRules)).sorted {
                $0.rawValue < $1.rawValue
            }
        )
    }

    func refreshingActualValue(from recipe: AutomaticEditingRecipe) -> PhotographyParameterEvidence {
        let refreshedValue = Self.actualValue(for: key, recipe: recipe)
        let refreshedStatus: PhotographyParameterDecisionStatus
        if decisionStatus == .disabledBySafety {
            refreshedStatus = .disabledBySafety
        } else {
            refreshedStatus = abs(refreshedValue - Self.neutralValue(for: key)) > 0.0005
                ? .planned
                : .notNeeded
        }
        return PhotographyParameterEvidence(
            key: key,
            purpose: purpose,
            inputEvidence: inputEvidence,
            target: target,
            minimumValue: minimumValue,
            maximumValue: maximumValue,
            actualValue: refreshedValue,
            expectedResult: expectedResult,
            fallbackBehavior: fallbackBehavior,
            affectedRegion: affectedRegion,
            decisionStatus: refreshedStatus,
            knowledgeRuleIDs: knowledgeRuleIDs
        )
    }

    static func actualValue(
        for key: PhotographyParameterKey,
        recipe: AutomaticEditingRecipe
    ) -> Float {
        switch key {
        case .exposure: return recipe.exposureEV
        case .brightness: return recipe.brightness
        case .highlights: return recipe.highlightAmount
        case .shadows: return recipe.shadowAmount
        case .contrast: return recipe.contrast
        case .toneCurve: return max(recipe.toneCurveAmount, recipe.rgbCurves.intensity)
        case .whitePoint: return recipe.whitePoint
        case .blackPoint: return recipe.blackPoint
        case .temperature: return recipe.temperatureShift
        case .tint: return recipe.tintShift
        case .hue:
            return [
                abs(recipe.hsl.redHue),
                abs(recipe.hsl.orangeHue),
                abs(recipe.hsl.yellowHue),
                abs(recipe.hsl.greenHue),
                abs(recipe.hsl.cyanHue),
                abs(recipe.hsl.blueHue),
                abs(recipe.hsl.purpleHue),
                abs(recipe.hsl.magentaHue)
            ].max() ?? 0
        case .saturation: return recipe.saturation
        case .vibrance: return recipe.vibrance
        case .localContrast: return recipe.localContrastAmount
        case .midtoneContrast: return recipe.upperMidtoneSeparation
        case .shadowColor:
            return max(recipe.shadowCoolAmount, recipe.tonalColorGrade.shadows.amount)
        case .midtoneColor:
            return max(
                max(recipe.midtoneCoolAmount, recipe.midtoneWarmAmount),
                recipe.tonalColorGrade.midtones.amount
            )
        case .highlightColor:
            return max(recipe.highlightWarmAmount, recipe.tonalColorGrade.highlights.amount)
        case .localExposure: return recipe.subjectExposureEV
        case .localHighlights: return abs(recipe.highlightZoneExposureEV)
        case .localShadows: return recipe.shadowZoneExposureEV
        case .localColor:
            return [
                abs(recipe.hsl.redSaturation),
                abs(recipe.hsl.orangeSaturation),
                abs(recipe.hsl.yellowSaturation),
                abs(recipe.hsl.greenSaturation),
                abs(recipe.hsl.cyanSaturation),
                abs(recipe.hsl.blueSaturation),
                abs(recipe.hsl.purpleSaturation),
                abs(recipe.hsl.magentaSaturation)
            ].max() ?? 0
        case .localTexture: return recipe.localContrastAmount
        case .noiseReduction: return recipe.noiseReductionAmount
        case .sharpening: return recipe.sharpeningAmount
        case .luminanceMask: return recipe.luminanceMaskStrength
        case .orangeHSL: return recipe.hsl.orangeSaturation
        case .yellowHSL: return recipe.hsl.yellowSaturation
        case .greenHSL: return recipe.hsl.greenSaturation
        case .blueHSL: return recipe.hsl.blueSaturation
        }
    }

    private static func neutralValue(for key: PhotographyParameterKey) -> Float {
        switch key {
        case .highlights, .whitePoint, .contrast, .saturation:
            return 1
        default:
            return 0
        }
    }
}

/// 摄影总监给渲染链路的可审计制作计划。它不是提示词或独立 JSON：
/// `recipe` 仍是实际执行的像素参数，而本计划记录每个参数服务的摄影目标和硬保护边界。
struct PhotographyTreatmentPlan: Equatable, Sendable {
    let finalLook: String
    let lightingDesign: String
    let regionalTreatments: [RegionalTreatment]
    let portraitProtection: PortraitProtectionPolicy
}

struct RegionalTreatment: Equatable, Sendable {
    let region: TreatmentRegion
    let objective: String
    let reason: String
    let parameters: String
    let maximumSafeAdjustment: String
    let confidence: Float
    let fallback: String

    init(
        region: TreatmentRegion,
        objective: String,
        reason: String = "由当前照片实测数据触发。",
        parameters: String = "见最终像素配方。",
        maximumSafeAdjustment: String = "受配方安全范围限制。",
        confidence: Float = 1,
        fallback: String = "证据不足时跳过该区域。"
    ) {
        self.region = region
        self.objective = objective
        self.reason = reason
        self.parameters = parameters
        self.maximumSafeAdjustment = maximumSafeAdjustment
        self.confidence = confidence
        self.fallback = fallback
    }
}

enum TreatmentRegion: String, Equatable, Sendable {
    case global
    case sky
    case person
    case background
    case subject
    case ground
    case vegetation
    case water
    case architecture
}

/// 人物保护是决策层的硬约束，不由某个风格或场景配方覆盖。
struct PortraitProtectionPolicy: Equatable, Sendable {
    let isActive: Bool
    let allowsFaceSpecificRelighting: Bool
    let allowsGeometryChanges: Bool
    let allowsGenerativeChanges: Bool
    let preservesSkinTexture: Bool

    static let inactive = PortraitProtectionPolicy(
        isActive: false,
        allowsFaceSpecificRelighting: false,
        allowsGeometryChanges: false,
        allowsGenerativeChanges: false,
        preservesSkinTexture: false
    )

    static let strict = PortraitProtectionPolicy(
        isActive: true,
        allowsFaceSpecificRelighting: false,
        allowsGeometryChanges: false,
        allowsGenerativeChanges: false,
        preservesSkinTexture: true
    )
}

enum AestheticTarget: String, Equatable, Sendable {
    case naturalPortrait
    case protectedBacklightPortrait
    case luminousLandscape
    case cinematicNight
    case cinematicStreet
    case cinematicOutdoor
    case appetizingNatural
    case architecturalClarity
    case warmSunset
    case balancedIndoor
    case workspaceClarity
    case neutral
    case measuredHarmony

    var title: String {
        switch self {
        case .naturalPortrait: return "自然人像"
        case .protectedBacklightPortrait: return "保留环境的逆光人像"
        case .luminousLandscape: return "通透且有层次的风景"
        case .cinematicNight: return "保留氛围的夜景"
        case .cinematicStreet: return "冷暖分离的街头电影感"
        case .cinematicOutdoor: return "明亮自然的户外电影感"
        case .appetizingNatural: return "自然诱人的食物色彩"
        case .architecturalClarity: return "清晰克制的建筑质感"
        case .warmSunset: return "保护暖色与太阳高光"
        case .balancedIndoor: return "色温自然的室内观感"
        case .workspaceClarity: return "保留黑位与材质的桌面质感"
        case .neutral: return "忠实自然"
        case .measuredHarmony: return "逐图测量的摄影协调"
        }
    }
}

struct PhotographyAction: Equatable, Sendable {
    let title: String
    let reason: String
}

enum PhotographyCandidateIntent: String, CaseIterable, Equatable, Hashable, Sendable {
    case natural = "动态求解基线"
    case dimensional = "影调残差修正"
    case targeted = "局部残差修正"
}

enum PhotographyAdjustmentType: String, Equatable, Sendable {
    case globalExposure
    case localExposure
    case highlightRecovery
    case shadowRecovery
    case tonalCurve
    case whiteBalance
    case saturation
    case vibrance
    case localContrast
    case texture
    case noiseReduction
    case sharpening
    case dodgeAndBurn
    case filmGrain
}

struct PhotographyPlannedAdjustment: Equatable, Sendable {
    let targetRegion: TreatmentRegion
    let adjustmentType: PhotographyAdjustmentType
    let intensity: Float
    let confidence: Float
    let reason: String
    let minimumValue: Float
    let maximumValue: Float
    let expectedEffect: String
    let fallbackBehavior: String
}

struct PhotographyEditPlan: Equatable, Sendable {
    let id: String
    let intent: PhotographyCandidateIntent
    let adjustments: [PhotographyPlannedAdjustment]
    let recipe: AutomaticEditingRecipe
    let rationale: String
    let parameterEvidence: [PhotographyParameterEvidence]
}

enum CandidateEvaluationStatus: String, Equatable, Sendable {
    case passed
    case warning
    case rejected
    case skipped
}

/// Technical safety and an engineering proxy score are not evidence of human
/// photographic preference.  Keep this status explicit in every diagnostic
/// candidate so a high automatic score cannot be presented as an aesthetic
/// endorsement.
enum PhotographyPreferenceEvidenceStatus: String, Equatable, Sendable {
    case notEvaluated
    case humanSupported
    case humanRejected
    case inconclusive
}

enum PhotographySelectionBasis: String, Equatable, Sendable {
    case engineeringProxyOnly
    case humanPreferenceCalibrated
}

/// The labeled evidence page may show AUTO, while the blind page must never
/// reveal or duplicate the provisional automatic selection. Keeping this in
/// the decision core makes the privacy/experimental boundary contract-testable.
enum DiagnosticBatchComparisonPolicy {
    static let blindCandidateIdentifiers: Set<String> = ["B", "V2-1", "V2-2", "V2-3"]
    static let labeledComparisonIdentifiers = ["A", "B", "V2-1", "V2-2", "V2-3", "V2-AUTO"]
}

/// PT-PREF-002: candidate generation and candidate selection are different
/// failure modes.  Technical safety can reject a candidate, but it cannot say
/// that a photograph is aesthetically worthwhile.  Likewise, a high engineering
/// proxy score is not evidence that the preferred candidate was selected.
enum PhotographyCandidateGenerationOutcome: String, Equatable, Sendable {
    case incompleteRenderEvidence
    case candidateGenerationFailedTechnical
    case candidateGenerationFailedInsufficientExploration
    case candidateGenerationFailedHumanReview
    case preferencePending
    case humanSupportedCandidateAvailable
}

struct PhotographyCandidatePairDifference: Equatable, Sendable {
    let firstIdentifier: String
    let secondIdentifier: String
    let rgbMeanAbsoluteDifference: Float
    let changedPixelRatio: Float
    let maximumRegionalLuminanceDifference: Float
    let maximumRegionalColorDifference: Float

    var isSubstantivelyDistinct: Bool {
        rgbMeanAbsoluteDifference >= 0.018
            || maximumRegionalLuminanceDifference >= 0.035
            || maximumRegionalColorDifference >= 0.025
    }

    var traceSummary: String {
        String(
            format: "%@/%@{rgbMAE=%.4f,changed=%.3f,maxRegionLuma=%.4f,maxRegionColor=%.4f,distinct=%@}",
            firstIdentifier,
            secondIdentifier,
            rgbMeanAbsoluteDifference,
            changedPixelRatio,
            maximumRegionalLuminanceDifference,
            maximumRegionalColorDifference,
            isSubstantivelyDistinct ? "true" : "false"
        )
    }
}

enum PhotographyTargetExplorationStatus: String, Equatable, Sendable {
    case effectivePendingHumanReview
    case invalidInsufficientRenderedDifference
    case incompleteRenderEvidence
}

struct PhotographyTargetExplorationAssessment: Equatable, Sendable {
    let status: PhotographyTargetExplorationStatus
    let pairDifferences: [PhotographyCandidatePairDifference]
    let reason: String

    var detailLine: String {
        "[TARGET_EXPLORATION] rule=PT-AESTHETIC-010 status=\(status.rawValue) pairs=[\(pairDifferences.map(\.traceSummary).joined(separator: " | "))] reason=\(reason)"
    }
}

struct PhotographyTargetExplorationValidator {
    func assess(
        expectedIdentifiers: [String],
        pairDifferences: [PhotographyCandidatePairDifference],
        minimumDistinctPairCount: Int = 2,
        requiredDistinctPairs: [[String]] = [["E1", "E2"]]
    ) -> PhotographyTargetExplorationAssessment {
        let expectedPairs = max(0, expectedIdentifiers.count * (expectedIdentifiers.count - 1) / 2)
        guard pairDifferences.count == expectedPairs else {
            return PhotographyTargetExplorationAssessment(
                status: .incompleteRenderEvidence,
                pairDifferences: pairDifferences,
                reason: "缺少同源真实渲染配对；不得判断目标空间是否有效。"
            )
        }
        let distinctPairs = pairDifferences.filter(\.isSubstantivelyDistinct)
        let requiredPairsAreDistinct = requiredDistinctPairs.allSatisfy { requiredPair in
            guard requiredPair.count == 2 else { return false }
            return pairDifferences.first {
                Set([$0.firstIdentifier, $0.secondIdentifier]) == Set(requiredPair)
            }?.isSubstantivelyDistinct == true
        }
        guard distinctPairs.count >= minimumDistinctPairCount, requiredPairsAreDistinct else {
            return PhotographyTargetExplorationAssessment(
                status: .invalidInsufficientRenderedDifference,
                pairDifferences: pairDifferences,
                reason: "真实 Core Image 候选仍高度相似，属于 candidate_generation_failed；技术通过不能冒充三种摄影表达。"
            )
        }
        return PhotographyTargetExplorationAssessment(
            status: .effectivePendingHumanReview,
            pairDifferences: pairDifferences,
            reason: "真实像素达到目标探索差异门槛；仅证明候选不同，是否具有专业摄影价值仍需人工盲测。"
        )
    }
}

enum PhotographyCandidateSelectionOutcome: String, Equatable, Sendable {
    case selectionNotRun
    case preferencePending
    case candidateSelectionFailed
    case humanSupportedSelection
}

struct PhotographyCandidateReviewEvidence: Equatable, Sendable {
    let identifier: String
    let rendered: Bool
    let technicalStatus: CandidateEvaluationStatus
    let preferenceStatus: PhotographyPreferenceEvidenceStatus
    let automaticallySelected: Bool
}

struct PhotographyCandidateSetAssessment: Equatable, Sendable {
    let expectedCandidateIdentifiers: [String]
    let renderedCandidateIdentifiers: [String]
    let technicallyEligibleCandidateIdentifiers: [String]
    let humanSupportedCandidateIdentifiers: [String]
    let generationOutcome: PhotographyCandidateGenerationOutcome
    let selectionOutcome: PhotographyCandidateSelectionOutcome
    let reason: String
}

struct PhotographyCandidateSetAssessor {
    func assess(
        expectedCandidateIdentifiers: [String],
        evidence: [PhotographyCandidateReviewEvidence],
        explorationAssessment: PhotographyTargetExplorationAssessment? = nil
    ) -> PhotographyCandidateSetAssessment {
        var seen = Set<String>()
        let expected = expectedCandidateIdentifiers.filter { seen.insert($0).inserted }
        let expectedSet = Set(expected)
        let relevant = evidence.filter { expectedSet.contains($0.identifier) }
        let rendered = relevant.filter(\.rendered).map(\.identifier)
        let eligible = relevant.filter {
            $0.rendered && $0.technicalStatus != .rejected && $0.technicalStatus != .skipped
        }
        let supported = eligible.filter { $0.preferenceStatus == .humanSupported }
        let selected = eligible.first(where: \.automaticallySelected)

        let generation: PhotographyCandidateGenerationOutcome
        let selection: PhotographyCandidateSelectionOutcome
        let reason: String

        if Set(rendered) != expectedSet {
            generation = .incompleteRenderEvidence
            selection = .selectionNotRun
            let missing = expected.filter { !Set(rendered).contains($0) }
            reason = "缺少真实渲染候选：\(missing.joined(separator: ","))；不得判断生成或选择能力。"
        } else if explorationAssessment?.status == .invalidInsufficientRenderedDifference {
            generation = .candidateGenerationFailedInsufficientExploration
            selection = .selectionNotRun
            reason = explorationAssessment?.reason
                ?? "真实候选差异不足；属于 candidate_generation_failed。"
        } else if eligible.isEmpty {
            generation = .candidateGenerationFailedTechnical
            selection = .selectionNotRun
            reason = "全部真实候选被技术质检拒绝；属于候选生成技术失败，不能交给排序器。"
        } else if eligible.allSatisfy({ $0.preferenceStatus == .humanRejected }) {
            generation = .candidateGenerationFailedHumanReview
            selection = .selectionNotRun
            reason = "技术可用候选均被真实人工评价拒绝；属于 candidate_generation_failed。"
        } else if supported.isEmpty {
            generation = .preferencePending
            selection = selected == nil ? .selectionNotRun : .preferencePending
            reason = "存在技术可用候选，但没有真实人工偏好证据；不得声称生成成功或排序成功。"
        } else if let selected {
            generation = .humanSupportedCandidateAvailable
            if selected.preferenceStatus == .humanSupported {
                selection = .humanSupportedSelection
                reason = "至少一个候选获人工支持，且自动选择命中了获支持候选。"
            } else {
                selection = .candidateSelectionFailed
                reason = "存在人工支持候选，但自动选择未命中；属于 candidate_selection_failed。"
            }
        } else {
            generation = .humanSupportedCandidateAvailable
            selection = .selectionNotRun
            reason = "至少一个候选获人工支持，但当前诊断候选集合没有执行自动排序。"
        }

        return PhotographyCandidateSetAssessment(
            expectedCandidateIdentifiers: expected,
            renderedCandidateIdentifiers: rendered,
            technicallyEligibleCandidateIdentifiers: eligible.map(\.identifier),
            humanSupportedCandidateIdentifiers: supported.map(\.identifier),
            generationOutcome: generation,
            selectionOutcome: selection,
            reason: reason
        )
    }
}

struct PhotographyCandidateEvaluation: Equatable, Sendable {
    let planID: String
    let title: String
    let status: CandidateEvaluationStatus
    let score: Float
    let problemImprovement: Float
    let targetAttainmentScore: Float
    let preservationScore: Float
    let subjectPriorityScore: Float
    let harmonyScore: Float
    let issues: [String]
    let regionImpacts: [PhotographyRegionImpact]
    let reason: String
    let durationMilliseconds: Int
    let selected: Bool
    let preferenceEvidenceStatus: PhotographyPreferenceEvidenceStatus
    let selectionBasis: PhotographySelectionBasis

    init(
        planID: String,
        title: String,
        status: CandidateEvaluationStatus,
        score: Float,
        problemImprovement: Float,
        targetAttainmentScore: Float = 0,
        preservationScore: Float,
        subjectPriorityScore: Float = 0,
        harmonyScore: Float = 0,
        issues: [String],
        regionImpacts: [PhotographyRegionImpact] = [],
        reason: String,
        durationMilliseconds: Int,
        selected: Bool,
        preferenceEvidenceStatus: PhotographyPreferenceEvidenceStatus = .notEvaluated,
        selectionBasis: PhotographySelectionBasis = .engineeringProxyOnly
    ) {
        self.planID = planID
        self.title = title
        self.status = status
        self.score = score
        self.problemImprovement = problemImprovement
        self.targetAttainmentScore = targetAttainmentScore
        self.preservationScore = preservationScore
        self.subjectPriorityScore = subjectPriorityScore
        self.harmonyScore = harmonyScore
        self.issues = issues
        self.regionImpacts = regionImpacts
        self.reason = reason
        self.durationMilliseconds = durationMilliseconds
        self.selected = selected
        self.preferenceEvidenceStatus = preferenceEvidenceStatus
        self.selectionBasis = selectionBasis
    }

    func markingSelected() -> PhotographyCandidateEvaluation {
        PhotographyCandidateEvaluation(
            planID: planID,
            title: title,
            status: status,
            score: score,
            problemImprovement: problemImprovement,
            targetAttainmentScore: targetAttainmentScore,
            preservationScore: preservationScore,
            subjectPriorityScore: subjectPriorityScore,
            harmonyScore: harmonyScore,
            issues: issues,
            regionImpacts: regionImpacts,
            reason: reason,
            durationMilliseconds: durationMilliseconds,
            selected: true,
            preferenceEvidenceStatus: preferenceEvidenceStatus,
            selectionBasis: selectionBasis
        )
    }
}

struct PhotographyRegionImpact: Equatable, Sendable {
    let region: TreatmentRegion
    let maskCoverage: Float
    let luminanceDelta: Float
    let colorDelta: Float
    let contrastDelta: Float
    let changedPixelRatio: Float
    let sourceShadowRatio: Float
    let editedShadowRatio: Float
    let sourceHighlightRatio: Float
    let editedHighlightRatio: Float
    let detailEnergyRatio: Float

    init(
        region: TreatmentRegion,
        maskCoverage: Float,
        luminanceDelta: Float,
        colorDelta: Float,
        contrastDelta: Float,
        changedPixelRatio: Float,
        sourceShadowRatio: Float = 0,
        editedShadowRatio: Float = 0,
        sourceHighlightRatio: Float = 0,
        editedHighlightRatio: Float = 0,
        detailEnergyRatio: Float = 1
    ) {
        self.region = region
        self.maskCoverage = maskCoverage
        self.luminanceDelta = luminanceDelta
        self.colorDelta = colorDelta
        self.contrastDelta = contrastDelta
        self.changedPixelRatio = changedPixelRatio
        self.sourceShadowRatio = sourceShadowRatio
        self.editedShadowRatio = editedShadowRatio
        self.sourceHighlightRatio = sourceHighlightRatio
        self.editedHighlightRatio = editedHighlightRatio
        self.detailEnergyRatio = detailEnergyRatio
    }
}

struct PhotographyCandidateSelector {
    func select(from evaluations: [PhotographyCandidateEvaluation]) -> PhotographyCandidateEvaluation? {
        let rendered = evaluations.filter { $0.status != .skipped }
        guard !rendered.isEmpty else { return nil }
        let acceptable = rendered.filter { $0.status != .rejected }
        guard !acceptable.isEmpty else { return nil }
        return acceptable.max { left, right in
            if abs(left.score - right.score) > 0.001 {
                return left.score < right.score
            }
            return left.durationMilliseconds > right.durationMilliseconds
        }
    }
}

/// Measures whether rendered pixels moved toward the per-photo destination. This
/// complements problem flags and prevents the selector from winning merely by
/// producing the smallest change.
struct AdaptiveTargetAttainmentScorer {
    func score(
        target: AdaptivePhotographyTarget,
        source: PhotoAnalysis,
        edited: PhotoAnalysis
    ) -> Float {
        let luminance = rangeAttainment(
            edited.averageLuminance,
            minimum: target.luminanceMinimum,
            maximum: target.luminanceMaximum,
            scale: 0.16
        )
        let contrast = pointAttainment(edited.contrastRange, target: target.contrast, scale: 0.18)
        let shadows = pointAttainment(edited.shadowRatio, target: target.shadowRatio, scale: 0.16)
        let highlights = pointAttainment(edited.highlightRatio, target: target.highlightRatio, scale: 0.12)
        let saturation = pointAttainment(edited.averageSaturation, target: target.saturation, scale: 0.2)
        let sourceDistance = abs(source.averageLuminance - target.luminance)
            + abs(source.contrastRange - target.contrast)
        let editedDistance = abs(edited.averageLuminance - target.luminance)
            + abs(edited.contrastRange - target.contrast)
        let directionBonus: Float = editedDistance < sourceDistance ? 0.08 : 0
        return min(
            1,
            luminance * 0.28
                + contrast * 0.24
                + shadows * 0.18
                + highlights * 0.18
                + saturation * 0.12
                + directionBonus
        )
    }

    private func pointAttainment(_ value: Float, target: Float, scale: Float) -> Float {
        max(0, 1 - abs(value - target) / max(0.001, scale))
    }

    private func rangeAttainment(
        _ value: Float,
        minimum: Float,
        maximum: Float,
        scale: Float
    ) -> Float {
        if (minimum...maximum).contains(value) { return 1 }
        let distance = value < minimum ? minimum - value : value - maximum
        return max(0, 1 - distance / max(0.001, scale))
    }
}

/// Scores only measured improvement. An unchanged image earns zero rather than a
/// neutral-looking default score, so candidate selection cannot claim progress
/// merely because a render completed.
struct PhotographyProblemImprovementScorer {
    func score(
        problems: PhotoProblemReport,
        source: PhotoAnalysis,
        edited: PhotoAnalysis,
        regionImpacts: [PhotographyRegionImpact]
    ) -> Float {
        guard !problems.isEmpty else { return 0 }
        var total: Float = 0
        var weight: Float = 0
        for problem in problems.problems {
            let itemWeight = Float(problem.severity.rawValue) * problem.confidence
            let improvement: Float
            switch problem.kind {
            case .underexposed:
                improvement = normalizedImprovement(
                    edited.averageLuminance - source.averageLuminance,
                    scale: 0.09
                )
            case .overexposed:
                improvement = normalizedImprovement(
                    source.averageLuminance - edited.averageLuminance,
                    scale: 0.09
                )
            case .clippedHighlights:
                improvement = normalizedImprovement(
                    source.highlightRatio - edited.highlightRatio,
                    scale: 0.07
                )
            case .blockedShadows:
                improvement = normalizedImprovement(
                    source.shadowRatio - edited.shadowRatio,
                    scale: 0.1
                )
            case .flatContrast:
                improvement = normalizedImprovement(
                    edited.contrastRange - source.contrastRange,
                    scale: 0.12
                )
            case .harshContrast:
                improvement = normalizedImprovement(
                    source.contrastRange - edited.contrastRange,
                    scale: 0.12
                )
            case .oversaturated:
                improvement = normalizedImprovement(
                    source.averageSaturation - edited.averageSaturation,
                    scale: 0.1
                )
            case .noiseRisk:
                improvement = normalizedImprovement(
                    source.noiseEstimate - edited.noiseEstimate,
                    scale: 0.05
                )
            case .coolCast, .warmCast, .greenCast:
                improvement = colorNeutralityImprovement(source: source, edited: edited)
            case .backlitSubject:
                improvement = personRelightingImprovement(regionImpacts)
            case .regionalUnderexposure:
                improvement = regionalImprovement(
                    for: problem,
                    impacts: regionImpacts,
                    keyPath: \.luminanceDelta,
                    scale: 0.06
                )
            case .regionalFlatness:
                improvement = regionalImprovement(
                    for: problem,
                    impacts: regionImpacts,
                    keyPath: \.contrastDelta,
                    scale: 0.025
                )
            case .regionalHighlightRisk:
                improvement = regionalImprovement(
                    for: problem,
                    impacts: regionImpacts,
                    keyPath: \.luminanceDelta,
                    scale: -0.05
                )
            }
            total += improvement * itemWeight
            weight += itemWeight
        }
        return weight > 0 ? min(1, max(0, total / weight)) : 0
    }

    private func normalizedImprovement(_ value: Float, scale: Float) -> Float {
        min(1, max(0, value / max(0.001, scale)))
    }

    private func regionalImprovement(
        for problem: PhotoProblem,
        impacts: [PhotographyRegionImpact],
        keyPath: KeyPath<PhotographyRegionImpact, Float>,
        scale: Float
    ) -> Float {
        guard
            let region = problem.affectedRegions.first,
            let impact = impacts.first(where: { $0.region == region })
        else { return 0 }
        let directionalValue = impact[keyPath: keyPath] * (scale < 0 ? -1 : 1)
        return normalizedImprovement(directionalValue, scale: abs(scale))
    }

    private func personRelightingImprovement(
        _ impacts: [PhotographyRegionImpact]
    ) -> Float {
        guard let impact = impacts.first(where: { $0.region == .person })
            ?? impacts.first(where: { $0.region == .subject })
        else { return 0 }
        return normalizedImprovement(impact.luminanceDelta, scale: 0.05)
    }

    private func colorNeutralityImprovement(
        source: PhotoAnalysis,
        edited: PhotoAnalysis
    ) -> Float {
        let sourceSpread = max(source.redAverage, max(source.greenAverage, source.blueAverage))
            - min(source.redAverage, min(source.greenAverage, source.blueAverage))
        let editedSpread = max(edited.redAverage, max(edited.greenAverage, edited.blueAverage))
            - min(edited.redAverage, min(edited.greenAverage, edited.blueAverage))
        return normalizedImprovement(sourceSpread - editedSpread, scale: 0.06)
    }
}

struct PhotographyAestheticProgress: Equatable, Sendable {
    let subjectPriority: Float
    let regionalHarmony: Float

    var hasMeaningfulProgress: Bool {
        max(subjectPriority, regionalHarmony) >= 0.14
    }
}

/// Candidate-level evidence that complements technical quality gates. It never
/// rewards raw pixel difference by itself: direction, relative subject separation,
/// regional balance and bounded magnitudes must all agree.
struct PhotographyAestheticProgressScorer {
    func score(
        source: PhotoAnalysis,
        regionImpacts: [PhotographyRegionImpact]
    ) -> PhotographyAestheticProgress {
        let subjectScore = scoreSubject(source: source, impacts: regionImpacts)
        let harmonyScore = scoreHarmony(source: source, impacts: regionImpacts)
        return PhotographyAestheticProgress(
            subjectPriority: subjectScore,
            regionalHarmony: harmonyScore
        )
    }

    private func scoreSubject(
        source: PhotoAnalysis,
        impacts: [PhotographyRegionImpact]
    ) -> Float {
        guard
            source.salientSubjectPriorityConfidence >= 0.54,
            let subject = impacts.first(where: { $0.region == .subject })
        else { return 0 }

        let background = impacts.filter { $0.region != .subject && $0.region != .person }
        let backgroundLuminance = background.isEmpty
            ? 0
            : background.map(\.luminanceDelta).reduce(0, +) / Float(background.count)
        let relativeLift = normalized(subject.luminanceDelta - backgroundLuminance, scale: 0.035)
        let contrast = normalized(subject.contrastDelta, scale: 0.018)
        let colorSeparation = min(1, max(0, subject.colorDelta / 0.035))
        let executionEvidence = min(1, max(0, subject.changedPixelRatio / 0.35))
        let overProcessingPenalty = max(0, abs(subject.luminanceDelta) - 0.11) * 5
            + max(0, subject.colorDelta - 0.09) * 5
        return min(
            1,
            max(
                0,
                relativeLift * 0.38
                    + contrast * 0.27
                    + colorSeparation * 0.2
                    + executionEvidence * 0.15
                    - overProcessingPenalty
            )
        )
    }

    private func scoreHarmony(
        source: PhotoAnalysis,
        impacts: [PhotographyRegionImpact]
    ) -> Float {
        let profile = source.photographyContext.sceneProfile
        let reliable = impacts.filter {
            [.sky, .ground, .vegetation, .water, .architecture].contains($0.region)
        }
        guard !reliable.isEmpty else { return 0 }

        var total: Float = 0
        var weight: Float = 0
        for impact in reliable {
            let regionWeight: Float
            let directional: Float
            switch impact.region {
            case .sky:
                regionWeight = max(0.2, profile.skyPresence)
                if (source.skyStatistics?.highlightRatio ?? 0) > 0.16 {
                    directional = normalized(-impact.luminanceDelta, scale: 0.045)
                } else {
                    directional = min(1, impact.changedPixelRatio / 0.28)
                }
            case .vegetation:
                regionWeight = max(0.25, profile.vegetationDominant)
                let luminanceNeed = (source.vegetationStatistics?.averageLuminance ?? 0.4) < 0.38
                let luminance = luminanceNeed
                    ? normalized(impact.luminanceDelta, scale: 0.045)
                    : min(1, abs(impact.luminanceDelta) / 0.025)
                directional = luminance * 0.5
                    + normalized(impact.contrastDelta, scale: 0.016) * 0.5
            case .ground:
                regionWeight = max(0.2, profile.groundOrRoadPresence)
                let luminanceNeed = (source.groundStatistics?.averageLuminance ?? 0.4) < 0.3
                directional = (luminanceNeed
                    ? normalized(impact.luminanceDelta, scale: 0.045)
                    : min(1, impact.changedPixelRatio / 0.32)) * 0.55
                    + normalized(impact.contrastDelta, scale: 0.018) * 0.45
            case .architecture:
                regionWeight = max(0.12, profile.architecturePresence)
                if profile.urbanArchitectureTendency < 0.45 {
                    directional = min(1, max(0, 0.04 - impact.luminanceDelta) / 0.04)
                } else {
                    directional = normalized(impact.contrastDelta, scale: 0.018)
                }
            case .water:
                regionWeight = max(0.2, profile.waterPresence)
                directional = min(1, impact.changedPixelRatio / 0.3)
            default:
                continue
            }
            let naturalityPenalty = max(0, abs(impact.luminanceDelta) - 0.12) * 4
                + max(0, impact.colorDelta - 0.1) * 4
            let executionEvidence = min(1, impact.changedPixelRatio / 0.3)
            total += max(0, directional * 0.72 + executionEvidence * 0.28 - naturalityPenalty) * regionWeight
            weight += regionWeight
        }
        guard weight > 0 else { return 0 }
        let coordinatedRegions = Float(reliable.filter { $0.changedPixelRatio >= 0.08 }.count)
            / Float(reliable.count)
        return min(1, max(0, (total / weight) * 0.82 + coordinatedRegions * 0.18))
    }

    private func normalized(_ value: Float, scale: Float) -> Float {
        min(1, max(0, value / max(0.001, scale)))
    }
}

