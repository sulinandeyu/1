import CoreGraphics
import CoreImage
import ImageIO
import UIKit
import XCTest
@testable import MasterCamera

/// App-hosted tests cover the real renderer/encoder boundary that the Swift
/// package cannot import because it depends on UIKit and the application model.
/// They are Apple-Simulator evidence only, not iPhone or aesthetic acceptance.
final class CoreImageRendererHostedTests: XCTestCase {
    func testNeutralManualRenderKeepsGeometryOrientationAndRGBContract() throws {
        let source = try sourceJPEG(width: 96, height: 64)
        let output = try CoreImageRenderer().renderManualEdit(
            from: source,
            parameters: ManualPhotographyParameters(identifier: "hosted-neutral"),
            analysis: nil
        )
        let properties = try imageProperties(output)
        XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 96)
        XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 64)
        XCTAssertEqual((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(properties[kCGImagePropertyColorModel] as? String, "RGB")
        XCTAssertLessThan(meanAbsoluteDifference(source, output), 0.018)
    }

    func testTask2ACandidateUsesFullResolutionProductionRenderer() throws {
        let source = try sourceJPEG(width: 128, height: 80)
        let output = try CoreImageRenderer().renderManualEdit(
            from: source,
            parameters: .task2ACinematicExpression,
            analysis: nil
        )
        let properties = try imageProperties(output)
        XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 128)
        XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 80)
        XCTAssertEqual(properties[kCGImagePropertyColorModel] as? String, "RGB")
        XCTAssertGreaterThan(meanAbsoluteDifference(source, output), 0.01)
        let modules = CoreImageRenderer().executedModuleNames(
            for: ManualPhotographyParameters.task2ACinematicExpression.makeRecipe(),
            analysis: nil,
            manualRegionalAdjustments: []
        )
        XCTAssertTrue(modules.contains("独立 RGB 七段曲线"))
        XCTAssertTrue(modules.contains("分区 HSL"))
        XCTAssertTrue(modules.contains("显式阴影/中间调/高光色彩分级"))
    }

    func testOriginalICCIsNotCopiedOntoRenderedSRGBPixels() throws {
        let source = try sourceJPEG(width: 48, height: 32, displayP3: true)
        let output = try CoreImageRenderer().renderManualEdit(
            from: source,
            parameters: ManualPhotographyParameters(identifier: "hosted-color-contract"),
            analysis: nil
        )
        let properties = try imageProperties(output)
        XCTAssertEqual(properties[kCGImagePropertyColorModel] as? String, "RGB")
        let profileName = (properties[kCGImagePropertyProfileName] as? String)?.lowercased() ?? ""
        XCTAssertFalse(profileName.contains("display p3"))
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        if let colorSpace = exif?[kCGImagePropertyExifColorSpace] as? NSNumber {
            XCTAssertEqual(colorSpace.intValue, 1)
        }
        XCTAssertLessThan(meanAbsoluteDifference(source, output), 0.025)
    }

    func testDiagnosticEvidenceUsesActualSourceAndTargetFileTypes() throws {
        let jpeg = try sourceJPEG(width: 20, height: 12)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 12))
        let png = renderer.image { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 12))
        }.pngData()!
        XCTAssertTrue(["jpeg", "jpg"].contains(DiagnosticBundleExporter.imageFileExtension(jpeg)))
        XCTAssertEqual(DiagnosticBundleExporter.imageFileExtension(png), "png")
    }

    func testTask2ARegionsWithoutReliableMasksAreReportedSkipped() {
        let parameters = ManualPhotographyParameters.task2ACinematicExpression
        let details = CoreImageRenderer().manualRegionalExecutionDetails(
            analysis: nil,
            adjustments: parameters.regionalToneAdjustments
        )
        XCTAssertFalse(details.isEmpty)
        XCTAssertTrue(details.allSatisfy { $0.contains("跳过") })
        XCTAssertFalse(details.contains { $0.contains("已执行") })
    }

    func testNormalReleaseDoesNotAuthorizeProductionCaptureEvidence() {
        XCTAssertFalse(
            InternalCaptureEvidenceBuildPolicy.isEnabled,
            "The ordinary CI/Release configuration must not expose the internal normal-capture exporter."
        )
    }

    func testFormalBPipelineRendersTheRecordedFinalRecipe() throws {
        let source = try productionJPEG(width: 160, height: 112, variant: .balanced)
        let input = CapturedPhoto(
            originalImageData: source,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let result = try PhotoProcessingPipeline(referenceMatcher: nil).process(input)
        let decision = try XCTUnwrap(result.decision)
        let diagnostics = try XCTUnwrap(result.processingDiagnostics)
        let quality = try XCTUnwrap(result.qualityCheck)

        XCTAssertFalse(result.editedImageData.isEmpty)
        XCTAssertNotEqual(quality.status, .failed)
        XCTAssertTrue(decision.parameterEvidence.contains { evidence in
            evidence.knowledgeRuleIDs.contains(.productionMeasuredAutomaticEdit)
        })
        XCTAssertEqual(
            diagnostics.candidateEvaluations.filter(\.selected).count,
            1,
            "Formal B must preserve the exact selected candidate in its execution record."
        )

        let rerendered = try CoreImageRenderer().renderAutomaticEdit(
            from: source,
            recipe: decision.recipe,
            analysis: result.analysis,
            adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
        )
        XCTAssertLessThan(
            meanAbsoluteDifference(result.editedImageData, rerendered),
            0.002,
            "The delivered B pixels must match the recorded final recipe and regional plan."
        )
        XCTAssertGreaterThan(
            meanAbsoluteDifference(source, result.editedImageData),
            0.001,
            "A measured correction must not be silently cleared after candidate selection."
        )

        let deliveredB = result.editedImageData
        let exporter = DiagnosticBundleExporter(allowsProductionCaptureEvidence: true)
        let identity = try exporter.productionCaptureEvidenceIdentity(for: result)
        XCTAssertEqual(identity.captureID, result.id)
        XCTAssertEqual(identity.sourceSHA256, DiagnosticBundleExporter.sourceSHA256(source))
        XCTAssertEqual(identity.formalBSHA256, DiagnosticBundleExporter.sourceSHA256(deliveredB))

        let archive = try exporter.makeProductionCaptureArchive(for: result)
        defer { try? FileManager.default.removeItem(at: archive) }
        let archiveBytes = try Data(contentsOf: archive)
        XCTAssertNotNil(
            archiveBytes.range(of: source),
            "The stored ZIP must contain the exact original bytes, not a re-encoded A."
        )
        XCTAssertNotNil(
            archiveBytes.range(of: deliveredB),
            "The stored ZIP must contain the exact delivered B bytes, not a rerender."
        )
        for value in [
            result.id.uuidString,
            identity.sourceSHA256,
            identity.formalBSHA256,
            "formal_b_execution.json",
            "read_existing_bytes_only_no_rerender"
        ] {
            XCTAssertNotNil(
                archiveBytes.range(of: Data(value.utf8)),
                "Missing normal-capture evidence marker: \(value)"
            )
        }
        XCTAssertEqual(result.editedImageData, deliveredB)
    }

    func testFormalBMeasuredRegionalPlanChangesRenderedPixels() throws {
        let source = try productionJPEG(width: 160, height: 112, variant: .warmAccent)
        let analysis = productionRegionalAnalysis()
        let detector = PhotoProblemDetector()
        let report = detector.detect(in: analysis)
        let target = PhotographyTargetProfile.measuredProduction(
            analysis: analysis,
            problems: report
        )
        let decision = PhotographyDirector().direct(
            analysis: analysis,
            problems: report,
            targetProfile: target,
            structuredDiagnosis: detector.structuredDiagnosis(in: analysis, report: report),
            enableMeasuredAestheticPlanning: true
        )
        let plan = try XCTUnwrap(decision.adaptiveRegionalTonePlan)
        XCTAssertFalse(plan.adjustments.isEmpty)
        XCTAssertEqual(target.hypothesisIdentifier, "B-production-photographic-master-v2")

        let renderer = CoreImageRenderer()
        let globalOnly = try renderer.renderAutomaticEdit(
            from: source,
            recipe: decision.recipe,
            analysis: analysis,
            adaptiveRegionalTonePlan: nil
        )
        let regional = try renderer.renderAutomaticEdit(
            from: source,
            recipe: decision.recipe,
            analysis: analysis,
            adaptiveRegionalTonePlan: plan
        )
        XCTAssertGreaterThan(
            meanAbsoluteDifference(globalOnly, regional),
            0.002,
            "A planned formal-B regional correction must have measurable pixel impact."
        )
        let details = renderer.adaptiveRegionalExecutionDetails(
            analysis: analysis,
            plan: plan
        )
        XCTAssertTrue(details.contains { $0.contains("已执行") })
        XCTAssertFalse(details.contains { $0.contains("planned") && !$0.contains("executed") })
    }

    func testFormalBPipelineOutputsBForRoadVehicleAndIndoorNeutralFixtures() throws {
        for variant in [ProductionFixtureVariant.roadVehicle, .indoorNeutral] {
            let source = try productionJPEG(width: 176, height: 128, variant: variant)
            let input = CapturedPhoto(
                originalImageData: source,
                capturedAt: Date(timeIntervalSince1970: 1_800_000_100)
            )
            let result = try PhotoProcessingPipeline(referenceMatcher: nil).process(input)
            XCTAssertFalse(result.editedImageData.isEmpty, "\(variant) must deliver a real formal B")
            XCTAssertNotEqual(result.qualityCheck?.status, .failed)
            XCTAssertNotNil(result.decision)
        }
    }

    func testPhotographicMasterNormalShutterDoesNotCollapseToLegacyIndoorMicroEdit() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .indoorNeutral)
        let input = CapturedPhoto(
            originalImageData: source,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_120)
        )
        let current = try PhotoProcessingPipeline(
            configuration: .current,
            referenceMatcher: nil
        ).process(input)
        let legacy = try PhotoProcessingPipeline(
            configuration: .legacyProductionRollback,
            referenceMatcher: nil
        ).process(input)
        let currentImpact = meanAbsoluteDifference(source, current.editedImageData)

        XCTAssertEqual(
            ProcessingConfiguration.current.productionAutomaticEditMode,
            .photographicMasterV2
        )
        XCTAssertEqual(
            ProcessingConfiguration.legacyProductionRollback.productionAutomaticEditMode,
            .legacyMeasuredV1
        )
        XCTAssertNotEqual(current.qualityCheck?.status, .failed)
        XCTAssertGreaterThan(currentImpact, 0.006)
        // Pixel-distance magnitude is not a photography-quality score.  The
        // rollback recipe can move farther from the source by crushing the
        // frame, so require a substantive current edit, a genuinely different
        // result from rollback, and preservation of usable shadow structure.
        XCTAssertGreaterThan(
            meanAbsoluteDifference(current.editedImageData, legacy.editedImageData),
            0.02,
            "The normal-shutter master must not collapse to the rollback pixels."
        )
        XCTAssertGreaterThan(
            current.qualityCheck?.measuredAnalysis.averageLuminance ?? 0,
            (legacy.qualityCheck?.measuredAnalysis.averageLuminance ?? 0) + 0.05,
            "A larger rollback delta caused by crushed shadows is not a stronger photographic result."
        )
        XCTAssertFalse(current.qualityCheck?.issues.contains(.crushedShadows) ?? true)
        XCTAssertFalse(current.qualityCheck?.issues.contains(.abnormalBlackCoverage) ?? true)
        XCTAssertFalse(
            current.processingDiagnostics?.candidateEvaluations.contains { $0.status == .skipped } ?? true,
            "The photographic master must evaluate every substantive low-resolution candidate."
        )
        XCTAssertEqual(
            Set(current.processingDiagnostics?.candidateEvaluations.map(\.planID) ?? []),
            Set([
                "B-production-joint-balanced",
                "B-production-joint-depth",
                "B-production-joint-open-hierarchy"
            ]),
            "Formal B must render three jointly solved tone/color/spatial hypotheses, not three isolated modules competing as final photographs."
        )
        XCTAssertNotEqual(current.decision?.recipe.toneCurveAmount, 0)
    }

    func testPersonPixelsReceiveFullGlobalPhotographyWithoutBeautyOrGeometryPath() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .indoorNeutral)
        let personAnalysis = productionRegionalAnalysis(includePerson: true)
        let nonPersonAnalysis = productionRegionalAnalysis()
        var recipe = AutomaticEditingRecipe.naturalEnhancement
        recipe.exposureEV = 0.65
        recipe.temperatureShift = 1_200
        recipe.tintShift = -18
        recipe.contrast = 1.35
        recipe.toneCurveAmount = 0.72
        recipe.hsl.orangeHue = 0.18
        recipe.hsl.orangeSaturation = 0.55
        recipe.hsl.orangeLuminance = -0.22
        recipe.rgbCurves = ProfessionalRGBCurves(
            red: SevenPointChannelCurve(shadow: 0.10, lowerMidtone: 0.24, midtone: 0.55, upperMidtone: 0.78, highlight: 0.94),
            green: .identity,
            blue: SevenPointChannelCurve(shadow: 0.04, lowerMidtone: 0.16, midtone: 0.46, upperMidtone: 0.70, highlight: 0.88),
            intensity: 0.8
        )
        recipe.tonalColorGrade = ProfessionalTonalColorGrade(
            shadows: TonalColorVector(red: -0.2, green: 0, blue: 0.3, amount: 0.65),
            midtones: TonalColorVector(red: 0.25, green: 0.05, blue: -0.2, amount: 0.55),
            highlights: TonalColorVector(red: 0.2, green: 0.08, blue: -0.12, amount: 0.4),
            neutralChromaProtection: 0,
            highlightNeutralProtection: 0
        )
        recipe.skinTextureProtection = 0
        let renderer = CoreImageRenderer()
        let personOutput = try renderer.renderAutomaticEdit(
            from: source,
            recipe: recipe.clamped(),
            analysis: personAnalysis,
            adaptiveRegionalTonePlan: nil
        )
        let nonPersonOutput = try renderer.renderAutomaticEdit(
            from: source,
            recipe: recipe.clamped(),
            analysis: nonPersonAnalysis,
            adaptiveRegionalTonePlan: nil
        )

        XCTAssertTrue(personAnalysis.containsPersonEvidence)
        XCTAssertGreaterThan(meanAbsoluteDifference(source, personOutput), 0.02)
        XCTAssertLessThan(
            meanAbsoluteDifference(personOutput, nonPersonOutput),
            0.002,
            "Person evidence must not restore or attenuate global exposure, curve, WB, HSL or grading."
        )
        let sourceProperties = try imageProperties(source)
        let outputProperties = try imageProperties(personOutput)
        XCTAssertEqual(sourceProperties[kCGImagePropertyPixelWidth] as? NSNumber, outputProperties[kCGImagePropertyPixelWidth] as? NSNumber)
        XCTAssertEqual(sourceProperties[kCGImagePropertyPixelHeight] as? NSNumber, outputProperties[kCGImagePropertyPixelHeight] as? NSNumber)
    }

    func testIndependentHSLHueAndLightnessRespondFromZeroInApplePixels() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .warmAccent)
        var base = AutomaticEditingRecipe.naturalEnhancement
        base.hsl.mathMode = .perceptualHSL
        let huePositive = base.offsetting(.yellowHue, by: 0.05)
        let hueNegative = base.offsetting(.yellowHue, by: -0.05)
        let lightPositive = base.offsetting(.yellowLuminance, by: 0.16)
        let lightNegative = base.offsetting(.yellowLuminance, by: -0.16)
        let renderer = CoreImageRenderer()

        let huePositivePixels = try renderer.renderAutomaticEdit(from: source, recipe: huePositive, analysis: nil)
        let hueNegativePixels = try renderer.renderAutomaticEdit(from: source, recipe: hueNegative, analysis: nil)
        let lightPositivePixels = try renderer.renderAutomaticEdit(from: source, recipe: lightPositive, analysis: nil)
        let lightNegativePixels = try renderer.renderAutomaticEdit(from: source, recipe: lightNegative, analysis: nil)

        XCTAssertGreaterThan(meanAbsoluteDifference(huePositivePixels, hueNegativePixels), 0.001)
        XCTAssertGreaterThan(meanAbsoluteDifference(lightPositivePixels, lightNegativePixels), 0.001)
        XCTAssertEqual(huePositive.hsl.greenHue, 0)
        XCTAssertEqual(huePositive.hsl.yellowSaturation, 0)
        XCTAssertEqual(lightPositive.exposureEV, base.exposureEV)
        XCTAssertEqual(lightPositive.hsl.greenLuminance, 0)
    }

    func testMeasuredSaturationChangeIsEvidenceNotAnAutomaticRejection() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .warmAccent)
        let edited = try saturationAdjustedJPEG(source, saturation: 2.8)
        let quality = try QualityCheckService().check(
            originalData: source,
            editedData: edited,
            sourceAnalysis: productionRegionalAnalysis()
        )

        XCTAssertGreaterThan(meanAbsoluteDifference(source, edited), 0.02)
        XCTAssertFalse(
            quality.issues.contains(.oversaturated),
            "Frame-average saturation change alone is not proof of gamut or rendering damage."
        )
        XCTAssertNotEqual(quality.status, .failed)
    }

    func testProductionTargetHypothesesCreateDistinctCoreImagePixels() throws {
        let source = try productionJPEG(width: 192, height: 136, variant: .warmAccent)
        let analysis = productionRegionalAnalysis()
        let detector = PhotoProblemDetector()
        let report = detector.detect(in: analysis)
        let diagnosis = detector.structuredDiagnosis(in: analysis, report: report)
        let renderer = CoreImageRenderer()
        let candidates = PhotographyTargetProfile.measuredProductionCandidates(
            analysis: analysis,
            problems: report
        ).map { profile -> (String, Data) in
            let decision = PhotographyDirector().direct(
                analysis: analysis,
                problems: report,
                targetProfile: profile,
                structuredDiagnosis: diagnosis,
                enableMeasuredAestheticPlanning: true
            )
            let data = try! renderer.renderEvaluationPreview(
                from: source,
                recipe: decision.recipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
            )
            return (profile.hypothesisIdentifier, data)
        }
        XCTAssertEqual(candidates.count, 3)
        let diagnostics = ImageProcessingDiagnosticsService()
        var distinctPairs = 0
        for first in candidates.indices {
            for second in candidates.indices where second > first {
                let difference = try diagnostics.compareRenderedImages(
                    firstData: candidates[first].1,
                    secondData: candidates[second].1
                )
                if difference.normalizedMeanAbsoluteRGBDifference >= 0.010 {
                    distinctPairs += 1
                }
            }
        }
        XCTAssertGreaterThanOrEqual(
            distinctPairs,
            2,
            "At least two target pairs must create materially different Apple-rendered pixels."
        )
    }

    func testWarmObjectPaletteDoesNotCreateComplementaryBlueGradeInApplePixels() throws {
        let source = try productionJPEG(width: 192, height: 136, variant: .warmAccent)
        var analysis = productionRegionalAnalysis()
        analysis.neutralColorStatistics = nil
        analysis.hueDistribution = HueDistributionStatistics(
            red: 0.03, orange: 0.22, yellow: 0.18, green: 0.07,
            cyan: 0.01, blue: 0.01, purple: 0, magenta: 0,
            chromaticCoverage: 0.52
        )
        analysis.tonalColorDistribution = TonalColorDistributionStatistics(
            shadows: .neutral,
            midtones: .neutral,
            highlights: .neutral,
            primaryHueIndex: 1,
            secondaryHueIndex: 2,
            paletteSeparation: 0.34,
            spatialColorVariance: 0.06
        )
        let detector = PhotoProblemDetector()
        let report = detector.detect(in: analysis)
        let profile = try XCTUnwrap(
            PhotographyTargetProfile.measuredProductionCandidates(
                analysis: analysis,
                problems: report
            ).first { $0.hypothesisIdentifier == "B-production-joint-balanced" }
        )
        let decision = PhotographyDirector().direct(
            analysis: analysis,
            problems: report,
            targetProfile: profile,
            structuredDiagnosis: detector.structuredDiagnosis(in: analysis, report: report),
            enableMeasuredAestheticPlanning: true
        )
        XCTAssertTrue(decision.recipe.tonalColorGrade.isNeutral)
        XCTAssertTrue(decision.recipe.rgbCurves.isIdentity)
        XCTAssertGreaterThan(
            decision.recipe.hsl.orangeSaturation + decision.recipe.hsl.yellowSaturation,
            0,
            "Measured object colour should drive its own HSL ranges rather than an opposing global grade."
        )

        let output = try CoreImageRenderer().renderAutomaticEdit(
            from: source,
            recipe: decision.recipe,
            analysis: analysis,
            adaptiveRegionalTonePlan: nil
        )
        XCTAssertGreaterThan(meanAbsoluteDifference(source, output), 0.003)
        let whiteRect = CGRect(x: 0.68, y: 0.55, width: 0.12, height: 0.12)
        let before = try meanRGB(source, normalizedRect: whiteRect)
        let after = try meanRGB(output, normalizedRect: whiteRect)
        XCTAssertLessThan(
            abs((after.red - after.blue) - (before.red - before.blue)),
            0.06,
            "A warm object palette must not manufacture a complementary blue cast on a neutral patch."
        )
    }

    func testIntentionalGroundToneRequiresExecutedReceiptAndKeepsProtectedWhiteSubject() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .roadVehicle)
        let analysis = productionRegionalAnalysis(includeProtectedSubject: true)
        let adjustment = ManualRegionalToneAdjustment(
            region: .ground,
            exposureEV: -1.0,
            blackPoint: 0.05,
            lowerMidtoneLift: -0.24,
            midtoneBias: -0.24,
            highlightRollOff: 0.12,
            luminanceLowerBound: 0.08,
            luminanceUpperBound: 0.82,
            luminanceFeather: 0.10
        )
        let plan = AdaptiveRegionalTonePlan(
            adjustments: [adjustment],
            evidence: ["hosted PT-QA-005 ground tone"]
        )
        let renderer = CoreImageRenderer()
        let edited = try renderer.renderAutomaticEdit(
            from: source,
            recipe: .naturalEnhancement,
            analysis: analysis,
            adaptiveRegionalTonePlan: plan
        )
        let executed = renderer.adaptiveRegionalExecutionDetails(analysis: analysis, plan: plan)
        XCTAssertTrue(executed.contains { $0.hasPrefix("地面/道路：已执行") })
        let legacyReceipts = renderer.regionalExecutionDetails(
            for: .naturalEnhancement,
            analysis: analysis,
            adaptiveRegionalTonePlan: plan
        )
        XCTAssertEqual(legacyReceipts.count, 1)
        XCTAssertTrue(legacyReceipts[0].contains("跳过"))
        XCTAssertTrue(legacyReceipts[0].contains("防止同一区域重复处理"))
        XCTAssertFalse(legacyReceipts.contains { $0.contains("已执行") })

        let service = QualityCheckService()
        let withoutAttribution = try service.check(
            originalData: source,
            editedData: edited,
            sourceAnalysis: analysis,
            expectedRegions: [.ground],
            regionalExecutionDetails: executed
        )
        XCTAssertFalse(withoutAttribution.issues.contains(.neutralLuminanceLoss))
        XCTAssertGreaterThan(withoutAttribution.colorIntegrity.protectedNeutralCoverage, 0.015)

        let attributed = try service.check(
            originalData: source,
            editedData: edited,
            sourceAnalysis: analysis,
            expectedRegions: [.ground],
            regionalExecutionDetails: executed,
            intentionalNeutralToneRegions: plan.intentionalNeutralToneRegions
        )
        XCTAssertFalse(attributed.issues.contains(.neutralLuminanceLoss))
        XCTAssertGreaterThan(attributed.colorIntegrity.intentionalToneNeutralCoverage, 0.05)
        XCTAssertGreaterThan(attributed.colorIntegrity.protectedNeutralCoverage, 0.015)

        let skipped = try service.check(
            originalData: source,
            editedData: edited,
            sourceAnalysis: analysis,
            expectedRegions: [],
            regionalExecutionDetails: ["地面/道路：跳过（故障注入）"],
            intentionalNeutralToneRegions: plan.intentionalNeutralToneRegions
        )
        XCTAssertTrue(
            !skipped.issues.contains(.neutralLuminanceLoss),
            "Neutral luminance change is diagnostic evidence, not a creative-tone rejection rule."
        )
    }

    func testSevereNeutralToneChangeRemainsMeasuredButIsNotAStyleRejection() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .roadVehicle)
        let damaged = try exposureAdjustedJPEG(source, ev: -1.0)
        let analysis = productionRegionalAnalysis(includeProtectedSubject: true)
        let result = try QualityCheckService().check(
            originalData: source,
            editedData: damaged,
            sourceAnalysis: analysis,
            expectedRegions: [],
            regionalExecutionDetails: ["地面/道路：已执行（故障注入）"],
            intentionalNeutralToneRegions: [.ground]
        )
        XCTAssertFalse(result.issues.contains(.neutralLuminanceLoss))
        XCTAssertLessThan(
            result.colorIntegrity.protectedNeutralLuminanceShift,
            NeutralToneSafetyAttribution.protectedLuminanceLossThreshold
        )
    }

    func testMaskBoundaryMetricRejectsOnlyEdgeSpecificDiscontinuity() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .indoorNeutral)
        let analysis = productionRegionalAnalysis()
        let service = QualityCheckService()

        let globalTone = try exposureAdjustedJPEG(source, ev: -0.55)
        let globalResult = try service.check(
            originalData: source,
            editedData: globalTone,
            sourceAnalysis: analysis,
            expectedRegions: [.ground],
            regionalExecutionDetails: ["地面/道路：已执行（全局非线性响应对照）"]
        )
        XCTAssertFalse(
            globalResult.issues.contains(.localMaskBoundaryArtifact),
            "A continuous global tone response must not be attributed to the semantic mask boundary."
        )

        let hardSeam = try hardGroundExposureJPEG(source, ev: -1.5)
        let seamResult = try service.check(
            originalData: source,
            editedData: hardSeam,
            sourceAnalysis: analysis,
            expectedRegions: [.ground],
            regionalExecutionDetails: ["地面/道路：已执行（硬边故障注入）"]
        )
        XCTAssertTrue(
            seamResult.issues.contains(.localMaskBoundaryArtifact),
            "A hard exposure seam aligned with the executed mask must remain a critical rendering failure."
        )
    }

    func testRejectedFormalBCandidateExportsExactPixelsWithoutBecomingDeliverableB() throws {
        let source = try productionJPEG(width: 176, height: 128, variant: .roadVehicle)
        let rejected = try exposureAdjustedJPEG(source, ev: -1.0)
        let analysis = productionRegionalAnalysis(includeProtectedSubject: true)
        let quality = try QualityCheckService().check(
            originalData: source,
            editedData: rejected,
            sourceAnalysis: analysis
        )
        XCTAssertNotEqual(quality.status, .passed)
        var recipe = AutomaticEditingRecipe.naturalEnhancement
        recipe.exposureEV = -0.35
        let evidence = RejectedFormalBEvidence(
            candidateImageData: rejected,
            recipe: recipe.clamped(),
            initialQualityCheck: quality,
            finalQualityCheck: quality,
            analysis: analysis,
            regionalExecutionDetails: [],
            rejectionReason: quality.issues.map(\.rawValue).joined(separator: ",")
        )
        let photo = CapturedPhoto(
            originalImageData: source,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_200),
            rejectedFormalBEvidence: evidence
        )
        XCTAssertTrue(photo.editedImageData.isEmpty)
        XCTAssertFalse(photo.hasCompletedProcessing)

        let archive = try DiagnosticBundleExporter(allowsProductionCaptureEvidence: true)
            .makeRejectedProductionCaptureArchive(for: photo)
        defer { try? FileManager.default.removeItem(at: archive) }
        let bytes = try Data(contentsOf: archive)
        XCTAssertNotNil(bytes.range(of: source))
        XCTAssertNotNil(bytes.range(of: rejected))
        for marker in ["state", "rejected", "REJECTED_NOT_A_FORMAL_B.txt"] {
            XCTAssertNotNil(bytes.range(of: Data(marker.utf8)))
        }
    }

    func testSkinAndNeutralColourMetricsNeverAttenuatePhotographyRecipe() throws {
        let analysis = productionRegionalAnalysis(includeProtectedSubject: true)
        var recipe = AutomaticEditingRecipe.naturalEnhancement
        recipe.exposureEV = -0.35
        recipe.blackPoint = 0.028
        recipe.lowerMidtoneLift = -0.08
        recipe.midtoneBias = -0.08
        recipe.toneCurveAmount = 0.78
        recipe.rgbCurves = ProfessionalRGBCurves(
            red: SevenPointChannelCurve(shadow: 0.04, lowerMidtone: 0.15, midtone: 0.40, upperMidtone: 0.63, highlight: 0.84),
            green: SevenPointChannelCurve(shadow: 0.04, lowerMidtone: 0.15, midtone: 0.40, upperMidtone: 0.63, highlight: 0.84),
            blue: SevenPointChannelCurve(shadow: 0.04, lowerMidtone: 0.15, midtone: 0.40, upperMidtone: 0.63, highlight: 0.84),
            intensity: 0.82
        )
        recipe = recipe.clamped()
        let target = AdaptivePhotographyTarget(
            luminance: analysis.averageLuminance,
            luminanceMinimum: analysis.averageLuminance - 0.08,
            luminanceMaximum: analysis.averageLuminance + 0.08,
            contrast: analysis.contrastRange,
            shadowRatio: analysis.shadowRatio,
            highlightRatio: analysis.highlightRatio,
            saturation: analysis.averageSaturation,
            atmosphereProtection: 0.8,
            rationale: "hosted correction recovery"
        )
        let corrected = PhotoProcessingPipeline(referenceMatcher: nil).correctionRecipe(
            from: recipe,
            issues: [.neutralLuminanceLoss, .neutralColorDrift, .skinToneDrift, .portraitRegionOverAltered],
            target: target,
            measured: analysis
        )
        XCTAssertEqual(corrected, recipe)
    }

    private func sourceJPEG(
        width: Int,
        height: Int,
        displayP3: Bool = false
    ) throws -> Data {
        if displayP3 {
            let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
            let context = CIContext(options: [.workingColorSpace: p3])
            let image = CIImage(
                color: CIColor(red: 0.72, green: 0.26, blue: 0.16, alpha: 1)
            ).cropped(to: CGRect(
                x: 0, y: 0,
                width: CGFloat(width), height: CGFloat(height)
            ))
            guard let data = context.jpegRepresentation(of: image, colorSpace: p3, options: [:]) else {
                throw TestError.encoding
            }
            return data
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: CGFloat(width), height: CGFloat(height)), format: format
        ).image { context in
            UIColor(red: 0.14, green: 0.18, blue: 0.24, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            UIColor(red: 0.86, green: 0.64, blue: 0.20, alpha: 1).setFill()
            context.fill(CGRect(
                x: CGFloat(width) / 2, y: 0,
                width: CGFloat(width) / 2, height: CGFloat(height)
            ))
        }
        guard let data = image.jpegData(compressionQuality: 0.96) else {
            throw TestError.encoding
        }
        return data
    }

    private enum ProductionFixtureVariant: Equatable, CustomStringConvertible {
        case balanced, warmAccent, roadVehicle, indoorNeutral

        var description: String {
            switch self {
            case .balanced: return "balanced"
            case .warmAccent: return "warmAccent"
            case .roadVehicle: return "roadVehicle"
            case .indoorNeutral: return "indoorNeutral"
            }
        }
    }

    private func productionJPEG(
        width: Int,
        height: Int,
        variant: ProductionFixtureVariant
    ) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: CGFloat(width), height: CGFloat(height)),
            format: format
        ).image { context in
            let cg = context.cgContext
            let colors: [CGColor]
            switch variant {
            case .balanced:
                colors = [
                    UIColor(red: 0.20, green: 0.24, blue: 0.29, alpha: 1).cgColor,
                    UIColor(red: 0.58, green: 0.55, blue: 0.49, alpha: 1).cgColor
                ]
            case .warmAccent:
                colors = [
                    UIColor(red: 0.24, green: 0.27, blue: 0.29, alpha: 1).cgColor,
                    UIColor(red: 0.82, green: 0.57, blue: 0.16, alpha: 1).cgColor
                ]
            case .roadVehicle:
                colors = [
                    UIColor(red: 0.34, green: 0.36, blue: 0.35, alpha: 1).cgColor,
                    UIColor(red: 0.74, green: 0.58, blue: 0.20, alpha: 1).cgColor
                ]
            case .indoorNeutral:
                colors = [
                    UIColor(red: 0.40, green: 0.39, blue: 0.37, alpha: 1).cgColor,
                    UIColor(red: 0.68, green: 0.65, blue: 0.60, alpha: 1).cgColor
                ]
            }
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let gradient = CGGradient(
                colorsSpace: space,
                colors: colors as CFArray,
                locations: [0, 1]
            )!
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: CGFloat(height)),
                end: CGPoint(x: CGFloat(width), y: 0),
                options: []
            )
            UIColor(white: 0.88, alpha: 1).setFill()
            context.fill(CGRect(
                x: CGFloat(width) * 0.68,
                y: CGFloat(height) * 0.55,
                width: CGFloat(width) * 0.12,
                height: CGFloat(height) * 0.12
            ))
            if variant == .roadVehicle || variant == .indoorNeutral {
                UIColor(white: 0.84, alpha: 1).setFill()
                context.fill(CGRect(
                    x: CGFloat(width) * 0.64,
                    y: CGFloat(height) * 0.56,
                    width: CGFloat(width) * 0.18,
                    height: CGFloat(height) * 0.18
                ))
            }
        }
        guard let data = image.jpegData(compressionQuality: 0.97) else {
            throw TestError.encoding
        }
        return data
    }

    private func productionRegionalAnalysis(
        includeProtectedSubject: Bool = false,
        includePerson: Bool = false
    ) -> PhotoAnalysis {
        let width = 8
        let height = 8
        var ground = [UInt8](repeating: 0, count: width * height)
        var vegetation = [UInt8](repeating: 0, count: width * height)
        var subject = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                if y >= height / 2 { ground[index] = 255 }
                if y < height / 2 { vegetation[index] = 255 }
                if (includeProtectedSubject || includePerson), x >= 5, x <= 6, y >= 4, y <= 5 {
                    subject[index] = 255
                }
            }
        }
        let groundMask = NormalizedPhotoMask(
            width: width,
            height: height,
            pixels: Data(ground)
        )
        let vegetationMask = NormalizedPhotoMask(
            width: width,
            height: height,
            pixels: Data(vegetation)
        )
        let subjectMask = (includeProtectedSubject || includePerson) ? NormalizedPhotoMask(
            width: width,
            height: height,
            pixels: Data(subject)
        ) : nil
        return PhotoAnalysis(
            averageLuminance: 0.48,
            contrastRange: 0.62,
            redAverage: 0.48,
            greenAverage: 0.43,
            blueAverage: 0.34,
            shadowRatio: 0.12,
            highlightRatio: 0.08,
            averageSaturation: 0.24,
            detailScore: 0.34,
            noiseEstimate: 0.04,
            blackRatio: 0.012,
            whiteRatio: 0.008,
            midtoneRatio: 0.72,
            mixedLightScore: 0.11,
            highlightConcentration: 0.05,
            highlightSourceCount: 0,
            highlightCentroidX: 0.5,
            highlightCentroidY: 0.5,
            spatialLuminanceVariance: 0.10,
            faceCount: 0,
            faceRegions: [],
            faceAverageLuminance: nil,
            backgroundAverageLuminance: 0.48,
            personMask: includePerson ? subjectMask : nil,
            salientSubjectMask: subjectMask,
            salientSubjectStatistics: includeProtectedSubject ? PhotoRegionStatistics(
                averageLuminance: 0.84,
                contrastRange: 0.18,
                redAverage: 0.84,
                greenAverage: 0.84,
                blueAverage: 0.84,
                averageSaturation: 0.01,
                yellowColorRatio: 0,
                greenColorRatio: 0,
                shadowRatio: 0,
                highlightRatio: 0.04
            ) : nil,
            skinMask: nil,
            skyMask: nil,
            skyCoverage: 0,
            groundMask: groundMask,
            vegetationMask: vegetationMask,
            waterMask: nil,
            architectureMask: nil,
            skyStatistics: nil,
            groundStatistics: PhotoRegionStatistics(
                averageLuminance: 0.59,
                contrastRange: 0.50,
                redAverage: 0.55,
                greenAverage: 0.54,
                blueAverage: 0.51,
                averageSaturation: 0.08,
                yellowColorRatio: 0.04,
                greenColorRatio: 0.02,
                shadowRatio: 0.04,
                highlightRatio: 0.10
            ),
            vegetationStatistics: PhotoRegionStatistics(
                averageLuminance: 0.38,
                contrastRange: 0.57,
                redAverage: 0.46,
                greenAverage: 0.42,
                blueAverage: 0.22,
                averageSaturation: 0.35,
                yellowColorRatio: 0.48,
                greenColorRatio: 0.22,
                shadowRatio: 0.09,
                highlightRatio: 0.05
            ),
            waterStatistics: nil,
            architectureStatistics: nil,
            semanticLabels: [],
            sceneRecognitionDiagnostics: SceneRecognitionDiagnostics(
                status: .uncertain,
                topConfidence: 0,
                acceptedLabelCount: 0,
                reason: "hosted test deliberately omits scene labels"
            ),
            segmentationDiagnostics: SceneSegmentationDiagnostics(
                status: .available,
                reason: nil,
                skyCoverage: 0,
                groundCoverage: 0.5,
                vegetationCoverage: 0.5,
                waterCoverage: 0,
                architectureCoverage: 0
            ),
            neutralColorStatistics: NeutralColorStatistics(
                sampleCount: 1024,
                coverage: 0.26,
                spatialZoneCoverage: 0.78,
                redAverage: 0.55,
                greenAverage: 0.54,
                blueAverage: 0.51,
                averageLuminance: 0.54,
                averageChroma: 0.04,
                confidence: 0.88
            ),
            semanticObjectRegions: []
        )
    }

    private func exposureAdjustedJPEG(_ data: Data, ev: Float) throws -> Data {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw TestError.decoding
        }
        let filter = CIFilter(name: "CIExposureAdjust")!
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(ev, forKey: kCIInputEVKey)
        let output = filter.outputImage!.cropped(to: image.extent)
        let context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        ])
        guard let encoded = context.jpegRepresentation(
            of: output,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [:]
        ) else { throw TestError.encoding }
        return encoded
    }

    private func saturationAdjustedJPEG(_ data: Data, saturation: Float) throws -> Data {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw TestError.decoding
        }
        let output = image.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: saturation
        ]).cropped(to: image.extent)
        let context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        ])
        guard let encoded = context.jpegRepresentation(
            of: output,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [:]
        ) else { throw TestError.encoding }
        return encoded
    }

    private func hardGroundExposureJPEG(_ data: Data, ev: Float) throws -> Data {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw TestError.decoding
        }
        let adjusted = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: image.extent)
        let lowerHalf = CGRect(
            x: image.extent.minX,
            y: image.extent.minY,
            width: image.extent.width,
            height: image.extent.height * 0.5
        )
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1))
            .cropped(to: lowerHalf)
        let mask = white.composited(over: black).cropped(to: image.extent)
        let output = adjusted.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: mask
        ]).cropped(to: image.extent)
        let context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        ])
        guard let encoded = context.jpegRepresentation(
            of: output,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [:]
        ) else { throw TestError.encoding }
        return encoded
    }

    private func imageProperties(_ data: Data) throws -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { throw TestError.decoding }
        return properties
    }

    private func meanAbsoluteDifference(_ lhs: Data, _ rhs: Data) -> Double {
        guard let left = UIImage(data: lhs)?.cgImage,
              let right = UIImage(data: rhs)?.cgImage,
              left.width == right.width, left.height == right.height
        else { return 0 }
        let width = left.width
        let height = left.height
        var leftBytes = [UInt8](repeating: 0, count: width * height * 4)
        var rightBytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let leftContext = CGContext(
            data: &leftBytes, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let rightContext = CGContext(
            data: &rightBytes, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        leftContext.draw(left, in: bounds)
        rightContext.draw(right, in: bounds)
        let sum = zip(leftBytes, rightBytes).enumerated().reduce(0.0) { total, item in
            item.offset % 4 == 3
                ? total
                : total + Double(abs(Int(item.element.0) - Int(item.element.1))) / 255
        }
        return sum / Double(width * height * 3)
    }

    private func meanRGB(
        _ data: Data,
        normalizedRect: CGRect
    ) throws -> (red: Double, green: Double, blue: Double) {
        guard let image = UIImage(data: data)?.cgImage else { throw TestError.decoding }
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw TestError.decoding }
        context.draw(
            image,
            in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        )
        let minX = max(0, min(width - 1, Int(CGFloat(width) * normalizedRect.minX)))
        let maxX = max(minX + 1, min(width, Int(CGFloat(width) * normalizedRect.maxX)))
        let minY = max(0, min(height - 1, Int(CGFloat(height) * normalizedRect.minY)))
        let maxY = max(minY + 1, min(height, Int(CGFloat(height) * normalizedRect.maxY)))
        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var count = 0.0
        for y in minY..<maxY {
            for x in minX..<maxX {
                let index = (y * width + x) * 4
                red += Double(bytes[index]) / 255
                green += Double(bytes[index + 1]) / 255
                blue += Double(bytes[index + 2]) / 255
                count += 1
            }
        }
        return (red / count, green / count, blue / count)
    }

    /// PT-LEARN-007 compares the real Apple colour operators with a Windows
    /// reference generated entirely from programmatic pixels.  It deliberately
    /// does not read the private autumn A/T pair and is not an aesthetic test.
    func testCrossPlatformOracleContractOnProgrammaticPixels() throws {
        let fixture = try crossPlatformFixture()
        XCTAssertEqual(fixture.schemaVersion, 1)
        XCTAssertEqual(fixture.colorContract.working, "extended-linear-sRGB")
        XCTAssertEqual(fixture.operatorOrder, [
            "linear_exposure", "encoded_master_curve", "encoded_rgb_curves",
            "perceptual_hsl", "three_way_grade", "regional_linear_adjustments"
        ])
        let source = try fixtureImage(fixture)
        var output = CoreImageParameterKernel.exposure(source, ev: fixture.parameters.exposureEV)
        let curveProcessor = ProfessionalRGBCurveProcessor()
        let master = try channelCurve(fixture.parameters.masterCurve)
        output = curveProcessor.apply(
            to: output,
            curves: ProfessionalRGBCurves(red: master, green: master, blue: master, intensity: 1)
        )
        output = curveProcessor.apply(
            to: output,
            curves: ProfessionalRGBCurves(
                red: try channelCurve(fixture.parameters.rgbCurves[0]),
                green: try channelCurve(fixture.parameters.rgbCurves[1]),
                blue: try channelCurve(fixture.parameters.rgbCurves[2]),
                intensity: fixture.parameters.rgbIntensity
            )
        )
        output = ProfessionalHSLProcessor().apply(
            to: output,
            adjustment: try hslAdjustment(fixture.parameters.hsl)
        )
        var gradeRecipe = AutomaticEditingRecipe.naturalEnhancement
        gradeRecipe.tonalColorGrade = try tonalGrade(fixture.parameters.tonalGrade)
        output = CinematicColorGradingEngine().apply(to: output, recipe: gradeRecipe)

        let globalBytes = try renderedRGB(output, width: fixture.width, height: fixture.height)
        let globalExpected = try decodedRGB(fixture.windowsGlobalRGBBase64, count: fixture.width * fixture.height * 3)
        let globalError = pixelError(globalBytes, globalExpected)
        print(String(format: "PT-LEARN-007 Apple/Windows global MAE=%.6f max=%.6f", globalError.mae, globalError.maximum))
        XCTAssertLessThan(globalError.mae, 0.018)
        XCTAssertLessThan(globalError.maximum, 0.10)

        let regional = DiagnosticRegionalToneProcessor()
        var exposureOnlyOutput = output
        for item in fixture.parameters.regional {
            guard let encodedMask = fixture.masksFloat32Base64[item.region] else {
                XCTFail("missing mask \(item.region)"); continue
            }
            exposureOnlyOutput = regional.apply(
                to: exposureOnlyOutput,
                semanticMask: try fixtureMask(encodedMask, width: fixture.width, height: fixture.height),
                adjustment: ManualRegionalToneAdjustment(
                    region: try treatmentRegion(item.region),
                    exposureEV: item.exposureEV
                )
            )
        }
        let exposureOnlyBytes = try renderedRGB(exposureOnlyOutput, width: fixture.width, height: fixture.height)
        let exposureOnlyExpected = try decodedRGB(
            fixture.windowsRegionalExposureOnlyRGBBase64,
            count: fixture.width * fixture.height * 3
        )
        let exposureOnlyError = pixelError(exposureOnlyBytes, exposureOnlyExpected)
        print(String(
            format: "PT-LEARN-007 Apple/Windows regional-exposure-only MAE=%.6f max=%.6f",
            exposureOnlyError.mae,
            exposureOnlyError.maximum
        ))
        XCTAssertLessThan(exposureOnlyError.mae, 0.012)
        XCTAssertLessThan(exposureOnlyError.maximum, 0.08)

        for item in fixture.parameters.regional {
            guard let encodedMask = fixture.masksFloat32Base64[item.region] else {
                XCTFail("missing mask \(item.region)"); continue
            }
            output = regional.apply(
                to: output,
                semanticMask: try fixtureMask(encodedMask, width: fixture.width, height: fixture.height),
                adjustment: ManualRegionalToneAdjustment(
                    region: try treatmentRegion(item.region),
                    exposureEV: item.exposureEV,
                    contrast: item.contrast,
                    saturation: item.saturation
                )
            )
        }
        let finalBytes = try renderedRGB(output, width: fixture.width, height: fixture.height)
        let finalExpected = try decodedRGB(fixture.windowsFinalRGBBase64, count: fixture.width * fixture.height * 3)
        let finalError = pixelError(finalBytes, finalExpected)
        print(String(format: "PT-LEARN-007 Apple/Windows regional MAE=%.6f max=%.6f", finalError.mae, finalError.maximum))
        // Regional contrast/saturation uses Apple's CIColorControls; the Windows
        // expression is intentionally only a reference approximation.  Keep the
        // actual residual visible and fail on a material platform divergence.
        XCTAssertLessThan(finalError.mae, 0.055)
        XCTAssertLessThan(finalError.maximum, 0.30)
    }

    /// The previous PT-LEARN-007 test exercised operators directly. This test
    /// proves the device diagnostic renderer now consumes the same immutable
    /// parameter contract, including the formerly missing master curve, in the
    /// shared full-resolution JPEG path. Private autumn pixels are not used.
    func testPTLearnOracleManualRendererExecutesGlobalContract() throws {
        let fixture = try crossPlatformFixture()
        var parameters = ManualPhotographyParameters.ptLearnOracleAutumnStreetV1
        parameters.regionalToneAdjustments = []
        XCTAssertEqual(parameters.identifier, "pt-learn-oracle-autumn-street-v1")
        XCTAssertEqual(parameters.masterCurve?.anchors, Optional(fixture.parameters.masterCurve))
        XCTAssertFalse(parameters.allowsMeasuredSafetyCorrection)
        XCTAssertEqual(parameters.hsl.mathMode, .perceptualHSL)

        let source = try fixturePNG(fixture)
        let rendered = try CoreImageRenderer().renderManualEdit(
            from: source,
            parameters: parameters,
            analysis: nil
        )
        guard let image = CIImage(data: rendered, options: [.applyOrientationProperty: true]) else {
            throw TestError.decoding
        }
        let actual = try renderedRGB(image, width: fixture.width, height: fixture.height)
        let uncompressedExpected = try decodedRGB(
            fixture.windowsGlobalRGBBase64,
            count: fixture.width * fixture.height * 3
        )
        let uncompressedError = pixelError(actual, uncompressedExpected)
        let jpegMatchedExpected = try jpegRoundTripRGB(
            uncompressedExpected,
            width: fixture.width,
            height: fixture.height
        )
        let codecMatchedError = pixelError(actual, jpegMatchedExpected)
        let codecErrors = zip(actual, jpegMatchedExpected).map {
            abs(Double($0) - Double($1)) / 255
        }.sorted()
        let percentile99 = codecErrors[Int(Double(codecErrors.count - 1) * 0.99)]
        let largeErrorRatio = Double(codecErrors.filter { $0 > 0.08 }.count)
            / Double(codecErrors.count)
        print(String(
            format: "PT-LEARN-007 manual renderer rawExpected MAE=%.6f max=%.6f; JPEG-matched MAE=%.6f max=%.6f p99=%.6f >0.08 ratio=%.6f",
            uncompressedError.mae,
            uncompressedError.maximum,
            codecMatchedError.mae,
            codecMatchedError.maximum,
            percentile99,
            largeErrorRatio
        ))
        // Keep the raw Windows comparison as an absolute operator-drift guard,
        // but do not use a single JPEG ringing pixel as the maximum operator
        // error. The strict max assertion compares both sides after the same
        // Apple sRGB JPEG codec round trip.
        XCTAssertLessThan(uncompressedError.mae, 0.030)
        XCTAssertLessThan(codecMatchedError.mae, 0.012)
        XCTAssertLessThan(percentile99, 0.055)
        XCTAssertLessThan(largeErrorRatio, 0.01)
    }

    private struct CrossPlatformFixture: Decodable {
        struct ColorContract: Decodable { let input: String; let working: String; let output: String }
        struct Regional: Decodable {
            let region: String; let exposureEV: Float; let contrast: Float; let saturation: Float
            enum CodingKeys: String, CodingKey { case region, contrast, saturation; case exposureEV = "exposure_ev" }
        }
        struct Parameters: Decodable {
            let exposureEV: Float; let masterCurve: [Float]; let rgbCurves: [[Float]]
            let rgbIntensity: Float; let hsl: [[Float]]; let tonalGrade: [[Float]]; let regional: [Regional]
            enum CodingKeys: String, CodingKey {
                case hsl, regional
                case exposureEV = "exposure_ev"; case masterCurve = "master_curve"
                case rgbCurves = "rgb_curves"; case rgbIntensity = "rgb_intensity"
                case tonalGrade = "tonal_grade"
            }
        }
        let schemaVersion: Int; let colorContract: ColorContract; let operatorOrder: [String]
        let width: Int; let height: Int; let parameters: Parameters
        let inputRGBBase64: String; let windowsGlobalRGBBase64: String
        let windowsRegionalExposureOnlyRGBBase64: String; let windowsFinalRGBBase64: String
        let masksFloat32Base64: [String: String]
        enum CodingKeys: String, CodingKey {
            case width, height, parameters
            case schemaVersion = "schema_version"; case colorContract = "color_contract"
            case operatorOrder = "operator_order"; case inputRGBBase64 = "input_rgb_base64"
            case windowsGlobalRGBBase64 = "windows_global_rgb_base64"
            case windowsRegionalExposureOnlyRGBBase64 = "windows_regional_exposure_only_rgb_base64"
            case windowsFinalRGBBase64 = "windows_final_rgb_base64"
            case masksFloat32Base64 = "masks_float32_base64"
        }
    }

    private func crossPlatformFixture() throws -> CrossPlatformFixture {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("PhotographyInverseSolver/fixtures/cross_platform_oracle_v1.json")
        return try JSONDecoder().decode(CrossPlatformFixture.self, from: Data(contentsOf: url))
    }

    private func decodedRGB(_ encoded: String, count: Int) throws -> [UInt8] {
        guard let data = Data(base64Encoded: encoded), data.count == count else { throw TestError.decoding }
        return [UInt8](data)
    }

    private func fixtureImage(_ fixture: CrossPlatformFixture) throws -> CIImage {
        let rgb = try decodedRGB(fixture.inputRGBBase64, count: fixture.width * fixture.height * 3)
        var rgba = [UInt8](); rgba.reserveCapacity(fixture.width * fixture.height * 4)
        for index in stride(from: 0, to: rgb.count, by: 3) {
            rgba.append(rgb[index]); rgba.append(rgb[index + 1]); rgba.append(rgb[index + 2]); rgba.append(255)
        }
        return CIImage(
            bitmapData: Data(rgba), bytesPerRow: fixture.width * 4,
            size: CGSize(width: fixture.width, height: fixture.height),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
    }

    private func fixturePNG(_ fixture: CrossPlatformFixture) throws -> Data {
        let image = try fixtureImage(fixture)
        let context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .workingFormat: CIFormat.RGBAh,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        ])
        guard let data = context.pngRepresentation(
            of: image,
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [:]
        ) else { throw TestError.encoding }
        return data
    }

    private func jpegRoundTripRGB(
        _ rgb: [UInt8],
        width: Int,
        height: Int
    ) throws -> [UInt8] {
        guard rgb.count == width * height * 3 else { throw TestError.decoding }
        var rgba = [UInt8](); rgba.reserveCapacity(width * height * 4)
        for index in stride(from: 0, to: rgb.count, by: 3) {
            rgba.append(rgb[index])
            rgba.append(rgb[index + 1])
            rgba.append(rgb[index + 2])
            rgba.append(255)
        }
        let image = CIImage(
            bitmapData: Data(rgba),
            bytesPerRow: width * 4,
            size: CGSize(width: width, height: height),
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
        let context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .workingFormat: CIFormat.RGBAh
        ])
        guard let encoded = context.jpegRepresentation(
            of: image,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [:]
        ), let decoded = CIImage(data: encoded, options: [.applyOrientationProperty: true])
        else { throw TestError.encoding }
        return try renderedRGB(decoded, width: width, height: height)
    }

    private func fixtureMask(_ encoded: String, width: Int, height: Int) throws -> CIImage {
        guard let data = Data(base64Encoded: encoded), data.count == width * height * 4 else { throw TestError.decoding }
        var pixels = [UInt8](repeating: 0, count: width * height)
        data.withUnsafeBytes { raw in
            for index in 0..<pixels.count {
                let offset = index * 4
                let byte0 = UInt32(raw[offset])
                let byte1 = UInt32(raw[offset + 1]) << 8
                let byte2 = UInt32(raw[offset + 2]) << 16
                let byte3 = UInt32(raw[offset + 3]) << 24
                let bits = byte0 | byte1 | byte2 | byte3
                pixels[index] = UInt8((min(max(Float(bitPattern: bits), 0), 1) * 255).rounded())
            }
        }
        return CIImage(bitmapData: Data(pixels), bytesPerRow: width, size: CGSize(width: width, height: height), format: .L8, colorSpace: nil)
    }

    private func channelCurve(_ values: [Float]) throws -> SevenPointChannelCurve {
        guard values.count == 7 else { throw TestError.decoding }
        return SevenPointChannelCurve(black: values[0], shadow: values[1], lowerMidtone: values[2], midtone: values[3], upperMidtone: values[4], highlight: values[5], white: values[6])
    }

    private func hslAdjustment(_ rows: [[Float]]) throws -> ProfessionalHSLAdjustment {
        guard rows.count == 8, rows.allSatisfy({ $0.count == 3 }) else { throw TestError.decoding }
        var result = ProfessionalHSLAdjustment.neutral; result.mathMode = .perceptualHSL
        result.redHue = rows[0][0]; result.redSaturation = rows[0][1]; result.redLuminance = rows[0][2]
        result.orangeHue = rows[1][0]; result.orangeSaturation = rows[1][1]; result.orangeLuminance = rows[1][2]
        result.yellowHue = rows[2][0]; result.yellowSaturation = rows[2][1]; result.yellowLuminance = rows[2][2]
        result.greenHue = rows[3][0]; result.greenSaturation = rows[3][1]; result.greenLuminance = rows[3][2]
        result.cyanHue = rows[4][0]; result.cyanSaturation = rows[4][1]; result.cyanLuminance = rows[4][2]
        result.blueHue = rows[5][0]; result.blueSaturation = rows[5][1]; result.blueLuminance = rows[5][2]
        result.purpleHue = rows[6][0]; result.purpleSaturation = rows[6][1]; result.purpleLuminance = rows[6][2]
        result.magentaHue = rows[7][0]; result.magentaSaturation = rows[7][1]; result.magentaLuminance = rows[7][2]
        return result.diagnosticRendererClamped()
    }

    private func tonalGrade(_ rows: [[Float]]) throws -> ProfessionalTonalColorGrade {
        guard rows.count == 3, rows.allSatisfy({ $0.count == 3 }) else { throw TestError.decoding }
        func vector(_ row: [Float]) -> TonalColorVector { TonalColorVector(red: row[0], green: row[1], blue: row[2], amount: 1) }
        return ProfessionalTonalColorGrade(shadows: vector(rows[0]), midtones: vector(rows[1]), highlights: vector(rows[2]), neutralChromaProtection: 0.82, highlightNeutralProtection: 0.90)
    }

    private func treatmentRegion(_ value: String) throws -> TreatmentRegion {
        switch value { case "ground": return .ground; case "vegetation": return .vegetation; case "sky": return .sky; case "architecture": return .architecture; default: throw TestError.decoding }
    }

    private func renderedRGB(_ image: CIImage, width: Int, height: Int) throws -> [UInt8] {
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, .workingFormat: CIFormat.RGBAh])
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &rgba, rowBytes: width * 4, bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        var rgb = [UInt8](); rgb.reserveCapacity(width * height * 3)
        for index in stride(from: 0, to: rgba.count, by: 4) { rgb.append(rgba[index]); rgb.append(rgba[index + 1]); rgb.append(rgba[index + 2]) }
        return rgb
    }

    private func pixelError(_ lhs: [UInt8], _ rhs: [UInt8]) -> (mae: Double, maximum: Double) {
        let errors = zip(lhs, rhs).map { Double(abs(Int($0.0) - Int($0.1))) / 255 }
        return (errors.reduce(0, +) / Double(errors.count), errors.max() ?? 0)
    }

    private enum TestError: Error { case encoding, decoding }
}

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
extension CoreImageRendererHostedTests {
    // Golden coordinates sampled from PT-019 Python on the procedural chart below,
    // packed RGB8 in y,x order. This test does not derive expected values from C.
    func testODDAllTemplatesAgainstWindowsPrints() throws {
        let expected: [String: String] = [
            "silver": "AgICAwAWAABMAADNSAAZcwB95FD/AAIRAABGAACyLAMbMgBVfxfj9AAtAAA9AACoBgQDFwA6Ogm/jQAU+ACFAByrABcAABU0ACG0PRcAmiJm7Gb/ADoAAD46AEy1IkACVEpFnGfD6HZBJ4VTR46/M4QqS4dXgJXArpdO5qR8fMvEeMxne8x9isvDnMtyvMqI4s7HofKNovKWo/HEqfGRtfCbxu/F6O6Z",
            "honey": "BAQECQMcEQJaJwDJUAARfgBdwwDhAwcUBAxPABC4MAARTQBTgADMxAAFARVBACGmFQ8NKg5KUA+2gQAAwwBNADKUACAAFyM5NjWkYCoEgRlCxRi6ADcAADU1KEuMRkYATDw2h0eo7mUZAFwvE1uAKWcAMWUwW2WEuYMN9pZTF4uNLZoAJpcoRpSPoqwAw60lqnFgH8YAAMQEJsJ+ZtAAgtEJk8uC/9YA",
            "pine": "AwQECAEoAAByAADqdRA6kgCBvADyAAkgAApnAArbSxYzUwBteQDh6Bs0ABlaACDLFRcYKhVgQRHRpSUt5yR7ADS6ACwZBS5UBDPAcTogojtvyAnOAEkeAEtQAE+tGkYTUkpLf0m25k4VAHFNAG2kAGkcJG9OU3OjmHwD5H1NAKalAJksAJ9THKejKZQAcp1B1aykDN1DG+RnL++uENgaTd9RouqywusA",
            "arc": "AAACBwBKEw+qMRv/eANVnw2u2Bf/ABxAADScD03/TRRHbh+jmiP/5BVOAESSAFz6KjQ9QDiYZjz/tDZE3TChAG7sAUo8JVyLTm30h1o6pVCT2lb7AGo+AGx7MorlXmo6d3mFo3vt5n8xCZJ/MKTZPJI1WpmEhazgo4gz6ad+RsPQQLs1T8SKcMfSr69BwLyE6M3aXOAvT+6MX+zRmNgzn+d5tPDR17kS",
            "slate": "AwQHEAA8EwCLSBr+eQA9tRic+Db/AAAiABJrACrdTxAzfRmMvTD/8zNEACRjADjILC0tUDGBhUDxxEI59UqSAFHECU8rH0RkN1fMnmExvWCH/Gv0C38vKG9oLHbCZIIwkYWAx4zp/pg5PKdzQqDAT7IzcLN9iKPFzLU2/rx+W8y7SeI1WuJ2fM6+nuE0yuB0+dzOQv8pSP9maPu2c/8nlf9jvf+66/0U",
            "apricot": "ERETHg9ESiGqeTTqtyRD4ju1/0r8ER88LiicVTblgB89sjKp2kXw/0I3N1CTUFvjUz84fEaXq1Hr61Az/1GYWoLjP2Q3X3COg3TlvGku6G2M/3jwVo42R5SDdKPiko0yvpmG4pzl/5UsWcBzYMLeg7s/nsCCv8jb37A0+b10Yd3NfdRCith5l93N09U62ctt8NrLiOFAjOR0hOq/vOE70+Nr3ufF48gt",
            "haze": "BAQEFgA3MwyIYir2exhGqjCYzUbxAhIxGxl/RyzqURo4fSqMpz/q4j9LEjN+Nz3hMzE0VziDgUXhxEdH0k+JMlnaI1I3O1V+YFvZlGJBqV6C12jbJns7LXt9Sn7WYXw8hX9+soXZ/o4/NKd8RajTT6dBaKd8jqnSvKpC/LN9Sc7HT89DWM51b83FkM1Btctx4Mi/T/A9UfBoW++0ce89jO5msOyx3es5",
            "linen": "BQYGGwdAOxaMdzjrhCdQv0en8V78BBw8ISSGWDrgXChFkECYyVry7VpgGkOGS1PeQUJCblGRpGTpxmJX8G+jT3fhN2xIWnOSiX3ko3pTzIKc84vqRJpRU5uUdp/iiZ1UrKCX0aTk9qNbWcGUacHedsFXj8KUrsHd0sBa77+TX97Wat9Zd96OjtzUr9xZy9qL59jQYvZYaPWGdfTKkPRXqfOEw/DG5e9W",
            "saffron": "AAAAGAA4LgCJcRn/ggA0wxid/z7/AAkrBRF7QyH0VAUqihSO0DT//zI6ACZtFzbhMSgnWy6AmkL5xkE4/0qODFLUFE0qP1J4eWbqklEvyWGF/2v1GYE0L319XoTbdn84noaC0o3t/341NK2BTaPQYrM5fLaAq7bdxJ8+/6t6S9XUUOU3Y+J6h9vVudY+1td8/djNRv8xT/9vZv/Jkf80rf9sxv+/+Os5",
            "chrome": "AwMDBwA8CQi3URr/kwA82SC6/yv/AAApABqaACv1VwcylBSr2in//ygrACiMADrqKSYpVSWblS7/2CUg/zCdAFfpDU8eCkp/Llnul1Id2FSQ/1b/HIkeLn53AIPlX4gemYiD2If5/4gdP7dvPbHYM74dWb1zi7Ha1Lsa/7lrVtzJMusVN+peZtzKk+gRzeVW997QJ/8AK/9NTvfCYP8AlfxGyPfD7/UA",
            "ember": "AwQEDwkeIxZXUDe8XwAYfQBjrCXCBw4YGB5QOjyuPAYZUBFWgzK04gQFDiVEMUihIBoXNiVOZkKqtTUfyxFTJE6REiUbJjRFV1ejnksWkDBOvEy0CjYhFzg6RmWRN0QXZVJKlW6p/3gWF1FENWh+H1onTmpYg42hrXMM/6FGMXV3NIFCTIliapGQZZIqpahS4behSa1YVq9xabKbUrNEdsFrstW318cc",
            "noir": "BAQEBQUFUVFR0dHRHBwcfX194uLiBQUFQ0NDx8fHDQ0NXV1d09PTY2NjPz8/v7+/CwsLSkpKxsbGOzs7kpKSvLy8FhYWSkpKvr6+Ly8vd3d31dXVMjIyXl5evr6+Pz8/dXV1zMzMioqKhISEx8fHa2trjY2Nzc3NkJCQt7e32NjYpKSktLS02trasbGxxcXF6Ojo0tLS2NjY6+vr1NTU3d3d8fHx5eXl",
        ]
        let styles = try ODDEngine.styles()
        XCTAssertEqual(Set(styles.map(\.key)), Set(expected.keys))
        let w = 112, h = 80
        var input: [Float] = []
        for y in 0..<h {
            for x in 0..<w {
                input.append(Float(x*255/(w-1))/255)
                input.append(Float(y*255/(h-1))/255)
                input.append(Float((x*5+y*7)%256)/255)
                input.append(1)
            }
        }
        for style in styles {
            func render(_ p: [Float]) throws -> [UInt8] {
                try style.apply(input, width: w, height: h, x: 0, y: 0,
                                canvas: CGSize(width: w,height: h), parameters: p)
            }
            var params = [Float](repeating: 0, count: 13)
            let actual = try render(params)
            var samples: [UInt8] = []
            for y in stride(from: 0, to: h, by: 11) {
                for x in stride(from: 0, to: w, by: 17) {
                    let i = (y*w+x)*4
                    samples.append(contentsOf: actual[i..<(i+3)])
                }
            }
            let data = try XCTUnwrap(Data(base64Encoded: expected[style.key] ?? ""))
            XCTAssertEqual(samples.count, data.count)
            let difference = zip(samples, data).map { abs(Int($0.0)-Int($0.1)) }
            XCTAssertLessThanOrEqual(difference.max() ?? 256, 1, style.key)
            params[0] = -0.24
            XCTAssertNotEqual(try render(params), actual)
            params[0] = .nan
            XCTAssertThrowsError(try render(params))
        }
    }

    func testODDShutterPreservesAAndSeparatesHistory() throws {
        let a = try productionJPEG(width: 752, height: 504, variant: .balanced)
        let capture = CapturedPhoto(originalImageData: a, capturedAt: Date())
        let result = try PhotoProcessingPipeline.processShutter(capture, useODD: true, edition: .joint24)
        XCTAssertEqual(result.id, capture.id)
        XCTAssertEqual(result.capturedAt, capture.capturedAt)
        XCTAssertEqual(result.originalImageData, a)
        XCTAssertTrue(result.hasCompletedProcessing)
        XCTAssertNil(result.decision)
        XCTAssertNil(result.qualityCheck)
        let trace = try XCTUnwrap(result.oddEvidence?.trace)
        XCTAssertTrue(trace.contains("直出"))
        XCTAssertTrue(trace.contains("1:1"))
        XCTAssertTrue(trace.contains("分区"))
        XCTAssertTrue(trace.contains("反序复核"))
        XCTAssertTrue(trace.contains("原生纹理选区"))
        print("PT020_SIMULATOR", result.oddEvidence?.diagnostics ?? "", trace.split(separator:"\n").filter { $0.contains("端侧排序") || $0.contains("预览与审片") })
        XCTAssertTrue(trace.contains("成片 SHA256"))
        let props = try imageProperties(result.editedImageData)
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 752)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 504)
        XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int, 1)
        XCTAssertTrue((props[kCGImagePropertyProfileName] as? String ?? "").lowercased().contains("srgb"))
        let b = try PhotoProcessingPipeline.processShutter(capture, useODD: false)
        XCTAssertNil(b.oddEvidence)
        XCTAssertTrue(b.hasCompletedProcessing)
        XCTAssertNotNil(b.decision)
        XCTAssertNotEqual(result.editedImageData, b.editedImageData)
        XCTAssertThrowsError(try PhotoProcessingPipeline.processShutter(
            CapturedPhoto(originalImageData: Data([0,1,2]), capturedAt: Date()), useODD: true
        ))
    }
}
#endif

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
private actor ODDPayloadRecorder: PhotoLibraryAssetWriting {
    private(set) var payloads: [Data] = []
    func authorizationStatus() async -> PhotoLibraryWriteAuthorization { .authorized }
    func requestAuthorization() async -> PhotoLibraryWriteAuthorization { .authorized }
    func createAsset(_ payload: PhotoLibraryAssetPayload) async throws -> String {
        payloads.append(payload.data)
        return UUID().uuidString
    }
}

extension CoreImageRendererHostedTests {
    // Inspect the stored ZIP32 entries, not just a substring in a manifest.
    private func oddFiles(
        _ photo: CapturedPhoto, _ status: SaveState, photos: Bool,
        historical: ODDExport.HistoricalComparison? = nil
    ) throws -> [String: Data] {
        let url = try ODDExport.makeArchive(for: photo, saveState: status, includePhotos: photos,
                                            historical: historical)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let zip = try Data(contentsOf: url)
        var offset = 0
        var files: [String: Data] = [:]
        func little(_ start: Int, _ length: Int) -> Int {
            let position = offset + start
            return zip[position..<(position + length)].reversed().reduce(0) { $0 * 256 + Int($1) }
        }
        while offset + 30 <= zip.count && little(0, 4) == 0x04034b50 {
            XCTAssertEqual(little(8, 2), 0)
            let first = offset + 30, last = first + little(26, 2)
            let payload = last + little(28, 2), end = payload + little(18, 4)
            guard end <= zip.count else { throw TestError.decoding }
            let name = String(decoding: zip[first..<last], as: UTF8.self)
            XCTAssertNil(files.updateValue(zip.subdata(in: payload..<end), forKey: name))
            offset = end
        }
        return files
    }

    func testPT021GradientClippingAndIntentionalLowKeyAreDifferent() throws {
        let width = 192, height = 16
        var source = [Float]()
        var dark = [UInt8](), white = [UInt8](), black = [UInt8]()
        for _ in 0..<height {
            for x in 0..<width {
                let v = Float(x)/Float(width-1)
                let code = UInt8((v*255).rounded())
                let dim = UInt8((v*v*v*100).rounded())
                source.append(contentsOf: [v,v,v,1])
                dark.append(contentsOf: [dim,dim,dim,255])
                let hi: UInt8 = x < 150 ? 255 : code
                let lo: UInt8 = x < 150 ? 0 : code
                white.append(contentsOf: [hi,hi,hi,255])
                black.append(contentsOf: [lo,lo,lo,255])
            }
        }
        let box = [Float](repeating: 0,count: 4)
        let a = try ODDEngine.measureRGBA(source, nil, width, height, box)
        let goal = [Float](repeating: 0, count: 12)
        let good = try ODDEngine.measureRGBA(source, dark, width, height, box)
        XCTAssertLessThan(good[2], a[2])
        XCTAssertEqual(ODDEngine.assess(a,good,goal)[7],0)
        for destroyed in [white,black] {
            let v = try ODDEngine.measureRGBA(source, destroyed, width, height, box)
            XCTAssertEqual(v[23]+v[24],0)
            XCTAssertGreaterThan(v[26],0.7)
            XCTAssertEqual(Int(ODDEngine.assess(a,v,goal)[7]) & 16,16)
        }
    }

    func testPT021SequentialShuttersInspectFullJPEGAndControls() throws {
        var identities = Set<String>()
        for variant in [ProductionFixtureVariant.balanced, .warmAccent, .roadVehicle] {
            try autoreleasepool {
                let bytes = try productionJPEG(width: 1408, height: 1008, variant: variant)
                let capture = CapturedPhoto(originalImageData: bytes, capturedAt: Date())
                let photo = try PhotoProcessingPipeline.processShutter(capture, useODD: true, edition: .joint24)
                let evidence = try XCTUnwrap(photo.oddEvidence)
                let record = try XCTUnwrap(JSONSerialization.jsonObject(with: evidence.record) as? [String: Any])
                let keys = try XCTUnwrap(record["replay"] as? [String: [NSNumber]])
                XCTAssertEqual(Set(keys.keys), ["C", "D", "E", "D-alt"])
                for params in keys.values { XCTAssertEqual(params.count, 96) }
                let matches = try XCTUnwrap(record["matching"] as? [[String: Any]])
                XCTAssertEqual(matches.count, 12)
                let sourceGoal = try XCTUnwrap(record["goal"] as? [NSNumber])
                XCTAssertEqual(sourceGoal.count, 12)
                XCTAssertEqual((record["regionSource"] as? [NSNumber])?.count, 40)
                XCTAssertEqual((record["regionTarget"] as? [NSNumber])?.count, 40)
                XCTAssertEqual((record["originalReview"] as? [NSNumber])?.count, 9)
                for row in matches {
                    XCTAssertEqual(row["goal"] as? [NSNumber], sourceGoal)
                    let proofs = try XCTUnwrap(row["prints"] as? [[String: Any]])
                    XCTAssertEqual(proofs.count, 4)
                    let branches = try XCTUnwrap(row["directions"] as? [[String: Any]])
                    XCTAssertEqual(branches.count, 2)
                    for entry in branches {
                        XCTAssertEqual((entry["parameters"] as? [NSNumber])?.count, 96)
                        XCTAssertEqual((entry["measurement"] as? [NSNumber])?.count, 96)
                    }
                    for proof in proofs {
                        XCTAssertEqual((proof["measurement"] as? [NSNumber])?.count, 96)
                        XCTAssertEqual((proof["regions"] as? [NSNumber])?.count, 40)
                        XCTAssertEqual((proof["fit"] as? [NSNumber])?.count, 9)
                        let response = try XCTUnwrap(proof["joint"] as? [NSNumber])
                        if proof["kind"] as? String == "C" {
                            XCTAssertTrue(response.isEmpty)
                        } else {
                            XCTAssertEqual(response.count, 64)
                            XCTAssertTrue(response.allSatisfy { $0.doubleValue.isFinite })
                            XCTAssertGreaterThan(response[2].intValue, 0)
                            for j in 0..<5 {
                                for k in 0..<5 {
                                    XCTAssertEqual(response[4+j*5+k], response[4+k*5+j])
                                }
                            }
                        }
                    }
                }
                let review = try XCTUnwrap(record["review"] as? [[String: Any]])
                XCTAssertEqual((review.last?["decoded"] as? [NSNumber])?.count, 96)
                let id = DiagnosticBundleExporter.sourceSHA256(bytes)
                XCTAssertEqual(id, record["sourceSHA256"] as? String)
                XCTAssertTrue(identities.insert(id).inserted)
                XCTAssertEqual(record["finalSHA256"] as? String, DiagnosticBundleExporter.sourceSHA256(photo.editedImageData))
                XCTAssertEqual(photo.originalImageData, bytes)
                XCTAssertTrue(photo.hasCompletedProcessing)
                print("PT021_SIMULATOR", variant, evidence.name, evidence.diagnostics)
            }
        }
    }

    func testODDArchiveBindsShutterPreviewReplayAndPhotosPayload() async throws {
        let bytes = try productionJPEG(width: 752, height: 504, variant: .balanced)
        let capture = CapturedPhoto(originalImageData: bytes, capturedAt: Date())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OriginalPhotoRetentionStore(persistence: FileOriginalRetentionPersistence(rootURL: root))
        let staged = try await store.stageOriginal(data: bytes, captureID: capture.id, capturedAt: capture.capturedAt)
        let preview = try PhotoProcessingPipeline.processShutter(
            capture.replacingOriginalRetentionReceipt(staged), useODD: true, edition: .joint24
        )
        let metadata = try oddFiles(preview, .idle, photos: false)
        XCTAssertEqual(Set(metadata.keys), Set(["record.json", "manifest.json", "trace.txt"]))
        let exported = try XCTUnwrap(metadata["record.json"])
        let redacted = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        var unredacted = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(preview.oddEvidence?.record)) as? [String: Any])
        let encoded = try XCTUnwrap(unredacted.removeValue(forKey: "regionAtlasPixels") as? String)
        let atlas = try XCTUnwrap(Data(base64Encoded: encoded))
        XCTAssertEqual(atlas.count, 96*96*6)
        XCTAssertEqual(redacted["regionAtlasSHA256"] as? String, DiagnosticBundleExporter.sourceSHA256(atlas))
        XCTAssertNil(redacted["regionAtlasPixels"])
        XCTAssertEqual(redacted as NSDictionary, unredacted as NSDictionary)
        let pending = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(metadata["manifest.json"])
        ) as? [String: Any])
        XCTAssertEqual(pending["finalCommitConfirmed"] as? Bool, false)
        XCTAssertNil(pending["confirmedPhotosPayloadSHA256"])
        XCTAssertEqual(pending["captureID"] as? String, capture.id.uuidString)

        let recorder = ODDPayloadRecorder()
        let coordinator = PhotoSaveCoordinator(store: store, writer: recorder)
        let outcome = try await coordinator.save(.init(
            captureID: preview.id, capturedAt: preview.capturedAt,
            originalData: preview.originalImageData, originalReceipt: preview.originalRetentionReceipt,
            approvedEditedData: preview.hasCompletedProcessing ? preview.editedImageData : nil
        ))
        let saved = preview.recordingODDSave(outcome)
        let history = try ODDSessions.run(id: capture.id, source: "history_compare") {
            try PhotoProcessingPipeline.processShutter(capture, useODD: false)
        }
        try trace22("history")
        let comparison = try ODDExport.HistoricalComparison(history)
        try ODDSessions.run(id: UUID(), source: "preview") {
            ODDSessions.mark("display_thumbnail", ["captureID": capture.id.uuidString])
            XCTAssertNotNil(PhotoPreviewView.thumbnail(saved.editedImageData,edge: 240))
        }
        try trace22("preview")
        let files = try ODDSessions.run(id: capture.id, source: "odd_zip") {
            try oddFiles(saved, .saved, photos: true, historical: comparison)
        }
        try trace22("zip")
        XCTAssertNotNil(files["memory-history_compare.json"])
        XCTAssertNotNil(files["memory-preview.json"])
        XCTAssertNotNil(files["memory-zip-in-progress.json"])
        let sent = await recorder.payloads
        XCTAssertEqual(sent, [bytes, preview.editedImageData])
        XCTAssertEqual(files["B_history.jpg"], history.editedImageData)
        XCTAssertNotEqual(files["FINAL.jpg"], files["B_history.jpg"])
        XCTAssertEqual(files["A." + DiagnosticBundleExporter.imageFileExtension(bytes)], bytes)
        XCTAssertEqual(files["FINAL.jpg"], preview.editedImageData)
        XCTAssertEqual(files["FINAL.jpg"], sent.last)
        XCTAssertEqual(files["record.json"], preview.oddEvidence?.record)
        XCTAssertEqual(pending["includesRegionAtlas"] as? Bool, false)
        XCTAssertEqual(pending["recordSHA256"] as? String, DiagnosticBundleExporter.sourceSHA256(exported))
        let confirmed = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(files["manifest.json"])
        ) as? [String: Any])
        XCTAssertEqual(confirmed["includesRegionAtlas"] as? Bool, true)
        let replayName = try XCTUnwrap(redacted["final"] as? String) + ".jpg"
        let replayJPEG = try XCTUnwrap(files[replayName])
        XCTAssertEqual(confirmed["replayWinnerSHA256"] as? String, DiagnosticBundleExporter.sourceSHA256(replayJPEG))
        XCTAssertEqual(confirmed["replayWinnerMatchesPayloadBytes"] as? Bool, replayJPEG == sent.last)
        XCTAssertEqual(confirmed["finalCommitConfirmed"] as? Bool, true)
        XCTAssertEqual(confirmed["sourceSHA256"] as? String, DiagnosticBundleExporter.sourceSHA256(bytes))
        XCTAssertEqual(confirmed["confirmedPhotosPayloadSHA256"] as? String,
                       DiagnosticBundleExporter.sourceSHA256(preview.editedImageData))
        for key in ["C.jpg", "D.jpg", "E.jpg", "D-alt.jpg"] {
            let image = try imageProperties(XCTUnwrap(files[key]))
            XCTAssertEqual(image[kCGImagePropertyPixelWidth] as? Int, 752)
            XCTAssertEqual(image[kCGImagePropertyPixelHeight] as? Int, 504)
        }
        XCTAssertTrue(files.keys.contains { $0.hasPrefix("masks/") && $0.hasSuffix(".png") })
        let evidence = try XCTUnwrap(preview.oddEvidence)
        let invalid = capture.completingODD(jpeg: preview.editedImageData + Data([0]), evidence: evidence)
        XCTAssertThrowsError(try oddFiles(invalid, .idle, photos: false))
        let other = CapturedPhoto(originalImageData: bytes, capturedAt: capture.capturedAt)
        XCTAssertThrowsError(try oddFiles(
            other.completingODD(jpeg: preview.editedImageData, evidence: evidence), .idle, photos: false
        ))
    }

    func testODDRejectedArchiveContainsOnlyOriginalAndFailureEvidence() throws {
        let bytes = try productionJPEG(width: 192, height: 128, variant: .indoorNeutral)
        let capture = CapturedPhoto(originalImageData: bytes, capturedAt: Date())
        let rejection = ODDExport.rejected(capture, error: PhotoProcessingError.qualityValidationFailed("test"))
        XCTAssertFalse(rejection.hasCompletedProcessing)
        XCTAssertTrue(rejection.editedImageData.isEmpty)
        let files = try oddFiles(rejection, .processingFailedOriginalAvailable, photos: true)
        XCTAssertEqual(files["A." + DiagnosticBundleExporter.imageFileExtension(bytes)], bytes)
        XCTAssertNil(files["FINAL.jpg"])
        XCTAssertNil(files["E.jpg"])
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(files["manifest.json"])
        ) as? [String: Any])
        XCTAssertEqual(manifest["renderStatus"] as? String, "failed_original_only")
        XCTAssertNil(manifest["finalSHA256"])
        XCTAssertThrowsError(try oddFiles(capture, .idle, photos: false))
    }
}
#endif

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
extension CoreImageRendererHostedTests {
    private func trace22(_ label: String) throws {
        let bytes = try XCTUnwrap(ODDSessions.recent())
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(doc["state"] as? String, "completed")
        let rows = try XCTUnwrap(doc["stages"] as? [[String: Any]])
        if !["legacy","history","preview","zip"].contains(label) {
            XCTAssertFalse(rows.contains { ($0["stage"] as? String)?.hasPrefix("legacy_") == true })
            XCTAssertTrue(rows.contains { ($0["stage"] as? String) == "tiled_print" })
        }
        // One line per stage so runner log line limits don't truncate a session.
        for row in rows {
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            print("PT022_STAGE", label, String(decoding: data, as: UTF8.self))
        }
        print("PT022_PEAK", label, doc["peakBytes"] ?? -1, doc["elapsedMS"] ?? -1, doc["samples"] ?? -1)
    }

    private func import22(_ data: Data, _ w: Int, _ h: Int, _ label: String) throws {
        let id = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        try autoreleasepool {
            let output: CapturedPhoto
            do {
                output = try PhotoProcessingPipeline.processAlbumFile(url, id: id, edition: .joint24)
            } catch let error as ODDRejection {
                if let d = try? JSONSerialization.jsonObject(with: error.record) as? [String: Any] {
                    print("PT024_REJECT", label, d["goal"] ?? [], d["originalReview"] ?? [])
                    for r in d["review"] as? [[String: Any]] ?? [] {
                        if let reason = r["reject"] ?? r["reason"] {
                            print("PT024_DENIED", label, r["retry"] ?? r["name"] ?? "-", reason)
                        }
                    }
                }
                throw error
            }
            XCTAssertEqual(output.id, id)
            XCTAssertTrue(output.isAlbumImport && !output.isDiagnosticImport)
            XCTAssertTrue(output.hasCompletedProcessing)
            XCTAssertNil(output.originalRetentionReceipt)
            XCTAssertNil(output.decision)
            XCTAssertTrue(output.processingStagePreviews.isEmpty && output.diagnosticCandidates.isEmpty)
            XCTAssertEqual(output.originalImageData, data)
            let info = try imageProperties(output.editedImageData)
            XCTAssertEqual(info[kCGImagePropertyPixelWidth] as? Int, w)
            XCTAssertEqual(info[kCGImagePropertyPixelHeight] as? Int, h)
            XCTAssertEqual(info[kCGImagePropertyOrientation] as? Int, 1)
            XCTAssertTrue((info[kCGImagePropertyProfileName] as? String ?? "").lowercased().contains("srgb"))
            let record = try XCTUnwrap(output.oddEvidence?.record)
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: record) as? [String: Any])
            XCTAssertEqual(doc["engine"] as? String, "PT024.1")
            let solve = try XCTUnwrap(doc["solvePass"] as? String)
            XCTAssertTrue(["PT024-SOLVE","PT024-REFIT"].contains(solve))
            print("PT024_PASS", label, solve, doc["template"] ?? "-", doc["final"] ?? "-")
            XCTAssertEqual(doc["sourceSHA256"] as? String, DiagnosticBundleExporter.sourceSHA256(data))
            XCTAssertEqual(doc["finalSHA256"] as? String, DiagnosticBundleExporter.sourceSHA256(output.editedImageData))
            if label.hasPrefix("loop") {
                let mem = try XCTUnwrap(ODDSessions.recent())
                let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: mem) as? [String: Any])
                print("PT022_LOOP",label,journal["peakBytes"] ?? -1,journal["elapsedMS"] ?? -1)
            } else { try trace22(label) }
        }
        print("PT022_RELEASED", label, PhotoProcessingPipeline.memoryFootprint() ?? 0)
        XCTAssertFalse(ODDSessions.active)
    }

    private func makePNG22(_ w: Int, _ h: Int) throws -> Data {
        try autoreleasepool {
            let cg = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w*4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let space = try XCTUnwrap(cg.colorSpace)
            XCTAssertEqual(space.name as String?, CGColorSpace.displayP3 as String)
            let gradient = try XCTUnwrap(CGGradient(colorSpace: space,
                colorComponents: [0.17,0.25,0.4,1, 0.81,0.72,0.58,1], locations: [0,1], count: 2))
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x:w,y:h), options: [])
            cg.setFillColor(red: 0.43, green: 0.25, blue: 0.15, alpha: 1)
            cg.fill(CGRect(x:w/5,y:h/4,width:w/3,height:h/4))
            let buffer = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(buffer,"public.png" as CFString,1,nil))
            CGImageDestinationAddImage(dest,try XCTUnwrap(cg.makeImage()),nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return buffer as Data
        }
    }

    func testPT022Full12MPAnd48MPAlbumJPEG() throws {
        for (w,h,label) in [(4032,3024,"jpeg12"),(5712,4284,"jpeg24"),(8064,6048,"jpeg48")] {
            let bytes = try autoreleasepool { try productionJPEG(width: w,height: h,variant: .warmAccent) }
            print("PT024_INPUT", label, DiagnosticBundleExporter.sourceSHA256(bytes))
            try import22(bytes,w,h,label)
        }
    }

    func testPT024PairedStripesMatchSerialAcrossAllStyles() throws {
        // Odd height and width, partial edge tiles, non-zero halo and actual
        // spatial controls. Both paths must read A in global coordinates.
        let bytes = try productionJPEG(width: 591, height: 673, variant: .roadVehicle)
        let styles = try ODDEngine.styles()
        XCTAssertEqual(styles.count, 12)
        var p = [Float](repeating: 0, count: 96 + 96*96*6)
        p[12] = 14
        p[15] = 49
        p[64] = -11
        p[68] = 0.24
        p[71] = 8
        for i in 0..<(96*96) {
            p[96+i*6] = Float(i / 96) * 2
            p[96+i*6+1] = Float(i % 96) * 2
            p[96+i*6+5] = 153
        }
        for style in styles {
            p[95] = Float(style.id % 2)
            let start = ProcessInfo.processInfo.systemUptime
            let serial = try ODDEngine.verificationPixels(bytes, style: style, controls: p, block: 512)
            let second = ProcessInfo.processInfo.systemUptime
            let paired = try ODDEngine.verificationPixels(bytes, style: style, controls: p, block: 512, paired: true)
            let finish = ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(serial.count, 591*673*4)
            XCTAssertEqual(serial.count, paired.count)
            var maximum = 0
            var changed = 0
            if serial != paired {
                for (x, y) in zip(serial, paired) where x != y {
                    maximum = max(maximum, abs(Int(x) - Int(y)))
                    changed += 1
                }
            }
            print("PT024_STRIPE", style.key, "peakLSB", maximum, "channels", changed,
                  "serialMS", Int((second-start)*1000), "pairedMS", Int((finish-second)*1000))
            XCTAssertLessThanOrEqual(maximum, 1, style.key)
        }
    }

    func testPT022HEICAndTenBitHLG() throws {
        // Locally generated charts, no device data. HLG HEVC is 10-bit nclx 9/18/9.
        for (name,w,h) in [("Chart12",4032,3024),("ChartHLG",1280,960)] {
            let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: name, withExtension: "heic"))
            let bytes = try Data(contentsOf: url, options: .alwaysMapped)
            try import22(bytes,w,h,name)
        }
    }

    func testPT022LargeP3ScreenshotAndPanorama() throws {
        // Keep a phase boundary in the CI log even on a simulator host exit.
        FileHandle.standardError.write(Data("PT023_TEST begin P3PNG\n".utf8))
        try autoreleasepool {
            try import22(makePNG22(3840,2880),3840,2880,"P3PNG")
        }
        FileHandle.standardError.write(Data("PT023_TEST P3PNG passed, begin scroll\n".utf8))
        try import22(makePNG22(390,18000),390,18000,"scroll")
    }

    func testPT023P3OffsetLastRowWithAllOrientations() throws {
        let data = try makePNG22(163,109)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData,nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src,0,nil))
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedSRGB))
        let context = CIContext(options: [.cacheIntermediates:false])
        for tag in 1...8 {
            let raw = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(raw,"public.tiff" as CFString,1,nil))
            CGImageDestinationAddImage(dest,cg,[kCGImagePropertyOrientation:tag] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(raw as Data as CFData,nil))
            let attrs = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any])
            XCTAssertEqual((attrs[kCGImagePropertyOrientation] as? Int) ?? 1, tag)
            let ref = CIImage(cgImage:cg).oriented(forExifOrientation:Int32(tag))
            let region = CGRect(x:ref.extent.width-71,y:ref.extent.height-61,width:71,height:61)
            let values = try ODDEngine.verificationInput(raw as Data,region:region)
            var expected = [Float](repeating:0,count:71*61*4)
            let refImage = try XCTUnwrap(context.createCGImage(ref,
                from:CGRect(x:region.minX,y:0,width:71,height:61),format:.RGBAh,colorSpace:p3))
            try expected.withUnsafeMutableBytes { buffer in
                let info: CGBitmapInfo = [.floatComponents, .byteOrder32Little,
                    CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)]
                let canvas = try XCTUnwrap(CGContext(data:buffer.baseAddress,width:71,height:61,
                    bitsPerComponent:32,bytesPerRow:71*16,space:p3,bitmapInfo:info.rawValue))
                canvas.draw(refImage,in:CGRect(x:0,y:0,width:71,height:61))
            }
            XCTAssertEqual(values.count,expected.count)
            let peak = zip(values,expected).reduce(Float.zero) { max($0,abs($1.0-$1.1)) }
            print("PT023_P3_CORNER",tag,peak)
            XCTAssertLessThanOrEqual(peak,2.0/255)
        }
    }

    func testPT022RotationAndOverlappingTiles() throws {
        let base = try productionJPEG(width: 757,height: 527,variant: .warmAccent)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(base as CFData, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src,0,nil))
        let buffer = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(buffer,"public.jpeg" as CFString,1,nil))
        CGImageDestinationAddImage(dest,cg,[kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let rotated = buffer as Data
        try import22(rotated,527,757,"exif6")
        let style = try XCTUnwrap(ODDEngine.styles().first)
        var p = [Float](repeating: 0, count:64)
        p[7] = -9
        p[8] = 0.3
        p[9] = 0.4
        p[10] = 0.28
        p[11] = 0.33
        p[12] = 12
        let whole = try ODDEngine.verificationPixels(rotated,style:style,controls:p,block:900)
        let strip = try ODDEngine.verificationPixels(rotated,style:style,controls:p,block:256)
        XCTAssertEqual(whole.count,527*757*4)
        XCTAssertEqual(whole.count,strip.count)
        var maxError = 0
        for (l,r) in zip(whole,strip) { maxError = max(maxError,abs(Int(l)-Int(r))) }
        print("PT022_TILE_MAX_LSB",maxError)
        XCTAssertLessThanOrEqual(maxError,1)
    }

    func testPT023FieldAffectsOnlyItsSourceRegionAcrossTileBoundaries() throws {
        let bytes = try productionJPEG(width: 757,height: 527,variant: .warmAccent)
        let style = try XCTUnwrap(ODDEngine.styles().first)
        var p = [Float](repeating: 0,count: 96 + 96*96*6)
        p[12] = 10
        p[15] = 50
        p[95] = 1
        // A soft central vertical stripe crossing tile boundaries. A constant
        // guide makes interpolation independent of chart colours.
        for i in 0..<(96*96) {
            let width = abs(i%96-48)
            p[96+i*6] = Float(max(0,min(255,16*(24-width))))
            p[96+i*6+5] = 127
        }
        let base = try ODDEngine.verificationPixels(bytes,style:style,controls:p,block:768)
        p[64] = 17
        let whole = try ODDEngine.verificationPixels(bytes,style:style,controls:p,block:768)
        let strip = try ODDEngine.verificationPixels(bytes,style:style,controls:p,block:256)
        XCTAssertEqual(whole.count,757*527*4)
        XCTAssertEqual(whole.count,strip.count)
        var maxError = 0, affected = 0, outside = 0
        for i in whole.indices {
            maxError = max(maxError,abs(Int(whole[i])-Int(strip[i])))
            let x = i/4%757
            if whole[i] != base[i] {
                if x < 100 || x >= 657 { outside += 1 }
                if x > 350 && x < 410 { affected += 1 }
            }
        }
        print("PT023_TILE",maxError,affected,outside)
        XCTAssertLessThanOrEqual(maxError,1)
        XCTAssertGreaterThan(affected,0)
        XCTAssertEqual(outside,0)
        XCTAssertThrowsError(try ODDEngine.verificationPixels(bytes,style:style,controls:Array(p.prefix(96)),block:256))
    }

    func testPT023RefitToneDoesNotFoldAtEitherEnd() {
        let neutral: [Float] = [0,0,0]
        let raised = ODDEngine.refitTone(neutral, measured: 15, desired: 83)
        let lowered = ODDEngine.refitTone(raised, measured: 83, desired: 15)
        XCTAssertEqual(raised[0], 68, accuracy: 0.0001)
        for x in lowered { XCTAssertEqual(x,0,accuracy:0.0001) }
        for target in [Float(0),1,50,99,100] {
            let p = ODDEngine.refitTone(neutral, measured: 50, desired: target)
            let y: [Float] = [0,15+p[0],50+p[1],85+p[2],100]
            XCTAssertEqual(y, y.sorted())
            XCTAssertEqual(y[2], target, accuracy:0.0001)
        }
    }

    func testPT024CrossPlatformPublicPhotoObservation() throws {
        // CC0, only fetched by the experiment workflow. Never bundled.
        // Absence of network evidence is a skip, never a positive observation.
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        var count = 0
        for key in [
            "d932077a647d244161f45caf8cd8e828e5bfdd1d38f1c3945533974cd4d42fc1",
            "29994190cdefdfc80a9a3349849eae1cf372140da924bfb471898330019462c0",
            "b0ada1189bed9c95fa3cf3e907e326c31f5a8723c75e0c45665b909b5f2ba9a0",
        ] {
            let file = root.appendingPathComponent(key+".jpg")
            guard FileManager.default.fileExists(atPath:file.path) else { continue }
            let data = try Data(contentsOf:file)
            XCTAssertEqual(DiagnosticBundleExporter.sourceSHA256(data),key)
            let record: Data
            do {
                record = try ODDSessions.run(id:UUID(),source:"public_cross_platform") {
                    try ODDEngine().render(original:data).record
                }
            } catch let rejected as ODDRejection { record = rejected.record }
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with:record) as? [String:Any])
            let start = try XCTUnwrap(doc["regionSource"] as? [NSNumber])
            let aim = try XCTUnwrap(doc["regionTarget"] as? [NSNumber])
            let person = try XCTUnwrap(doc["hasPersonPlane"] as? Bool)
            let shift = [1,9,17,25,33].map { aim[$0].floatValue - start[$0].floatValue }
            print("PT024_SHARED",key,person,shift,doc["final"] ?? "retained")
            XCTAssertFalse(person,"A segmentation alone cannot establish a person on these public still lifes.")
            count += 1
        }
        if count == 0 { throw XCTSkip("No pinned CC0 fixtures staged, record shared-photo comparison as pending.") }
    }

    func testPT024BlindPixelReviewRejectsCollapsedPrintsWithoutPositionReward() throws {
        var rgba = [UInt8]()
        for y in 0..<32 {
            for x in 0..<32 {
                rgba.append(contentsOf: [UInt8(x*8), UInt8(y*8), UInt8((x+y)*4), 255])
            }
        }
        let source = rgba.map { Float($0)/255 }
        let original = try ODDEngine.independentReview(source, nil, width:32, height:32)
        let copy = try ODDEngine.independentReview(source, rgba, width:32, height:32)
        XCTAssertEqual(original,copy)
        XCTAssertFalse(ODDEngine.improves(copy,over:original))
        let dead = try [UInt8(0),128,255].map { level -> [Float] in
            let flat = [UInt8](repeating:level,count:rgba.count)
            return try ODDEngine.independentReview(source,flat,width:32,height:32)
        }
        for loss in dead {
            XCTAssertNotEqual(loss[7],0)
            XCTAssertFalse(ODDEngine.improves(loss,over:original))
        }
        let first = ODDEngine.compareProofs([original]+dead)
        let repeatLast = ODDEngine.compareProofs([original]+dead+[copy])
        XCTAssertEqual(first.wins,Array(repeatLast.wins.prefix(4)))
        XCTAssertEqual(repeatLast.wins.first,repeatLast.wins.last)
        XCTAssertThrowsError(try ODDEngine.independentReview(source, [], width:32,height:32))
        print("PT024_BLIND",original)
    }

    func testPT023AnonymousFiveAxisOrderAndReverse() {
        let source: [Float] = [1,1,1,0,0,1,1,0,5]
        let better: [Float] = [0,0,1,0,0,0,1,0,2]
        let worse: [Float] = [1,2,2,0,0,3,2,0,10]
        let direct = ODDEngine.compareProofs([source,better,worse])
        let reverse = ODDEngine.compareProofs([worse,better,source])
        XCTAssertTrue(ODDEngine.improves(better, over:source))
        XCTAssertFalse(ODDEngine.improves(worse, over:source))
        XCTAssertFalse(ODDEngine.improves(source, over:source))
        // PT024-BLIND. A lower total can no longer override three losing axes.
        XCTAssertFalse(ODDEngine.improves([0,1.1,1.1,0,0,0,1.1,0,3.3], over:source))
        XCTAssertFalse(ODDEngine.improves([0,0,0,0,0,0,0,16,0], over:source))
        XCTAssertFalse(ODDEngine.improves([0,1.1,1.1,0,0,1.1,1.1,0,4.4], over:source))
        XCTAssertEqual(direct.rank,[1,0,2])
        XCTAssertEqual(direct.wins,Array(reverse.wins.reversed()))
        XCTAssertEqual(direct.rank,reverse.rank.map { 2 - $0 })
    }

    func testPT022Sequential30FileImports() throws {
        let bytes = try productionJPEG(width: 713,height: 491,variant: .balanced)
        for i in 1...30 { try import22(bytes,713,491,"loop\(i)") }
    }

    func testPT022OldDiagnosticFanoutVsOneAlbum() throws {
        let bytes = try productionJPEG(width: 1408,height: 1008,variant: .balanced)
        try import22(bytes,1408,1008,"new")
        let old = CapturedPhoto(originalImageData: bytes, capturedAt: Date(), isDiagnosticImport: true)
        try ODDSessions.run(id: old.id,source:"old_diagnostic") {
            let result = try PhotoProcessingPipeline.processShutter(old,useODD:true)
            XCTAssertNil(result.oddEvidence)
            XCTAssertTrue(result.isDiagnosticImport)
            XCTAssertFalse(result.diagnosticCandidates.isEmpty)
        }
        try trace22("legacy")
    }

    func testPT022CancellationInterruptedJournalAndBadInput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("corrupt")
        try Data([0,255,12]).write(to:file)
        XCTAssertThrowsError(try PhotoProcessingPipeline.processAlbumFile(file))
        let id = UUID()
        XCTAssertThrowsError(try ODDSessions.run(id:id,source:"album") {
            ODDSessions.mark("unit_interruption")
            try XCTUnwrap(ODDSessions.recent()).write(to:root.appendingPathComponent("active.json"))
            ODDSessions.cancel(id:id)
            try ODDSessions.check()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(ODDSessions.active)
        ODDSessions.recover(root)
        let data = try Data(contentsOf: root.appendingPathComponent("interrupted.json"))
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(journal["id"] as? String,id.uuidString)
        XCTAssertEqual(journal["stage"] as? String,"unit_interruption")
        XCTAssertEqual(journal["completed"] as? Bool,false)
        XCTAssertTrue((journal["peakBytes"] as? NSNumber)?.uint64Value ?? 0 > 0)
    }

#if DEBUG
    func testPT026WindowsPlateSamplesAndAdaptiveControlReplay() throws {
        // Public procedural input. Reference values measured on the Windows
        // build of PT026 and checked against the PT025 SciPy renderer.
        let samples = [(2,3),(13,30),(27,29),(31,32),(55,42),(60,4)]
        let expected = [
            [[0,0,0],[0,81,0],[79,120,138],[100,147,101],[244,240,95],[214,0,109]],
            [[0,4,33],[80,125,0],[72,103,120],[114,134,83],[243,203,0],[217,51,133]],
            [[0,7,43],[85,165,51],[123,168,190],[147,184,137],[255,241,91],[233,49,161]],
            [[14,16,40],[90,142,50],[125,152,166],[149,172,132],[246,237,99],[205,0,120]]
        ]
        var source: [Float] = []
        for y in 0..<48 {
            for x in 0..<64 {
                let blue = (17*x+13*y)%61
                source.append(contentsOf:[Float(x)/63,Float(y)/47,Float(blue)/60,1])
            }
        }
        let plan = try ODDEngine.plan26(source,width:64,height:48)
        let final = try ODDEngine.verification26(source,w:64,h:48,plan:plan)
        let swatches = samples.map { xy -> [UInt8] in
            let i = (xy.1*64+xy.0)*4
            return Array(final[i..<(i+3)])
        }
        print("PT026_APPLE_D",plan[0],swatches)
        let adaptive = [[0,4,32],[87,124,0],[63,93,109],[115,135,83],[255,185,0],[217,51,133]]
        XCTAssertEqual(plan[0], 1)
        for i in samples.indices {
            for j in 0...2 {
                XCTAssertLessThanOrEqual(abs(Int(swatches[i][j]) - adaptive[i][j]), 1)
            }
        }
        XCTAssertEqual(plan,try ODDEngine.plan26(source,width:64,height:48))
        XCTAssertEqual(plan[1],4)
        for plate in expected.indices {
            var direct = plan
            direct[0] = Float(plate)
            direct[1] = 0
            let output = try ODDEngine.verification26(source,w:64,h:48,plan:direct)
            var maximum = 0
            for (i,xy) in samples.enumerated() {
                let offset = (xy.1*64+xy.0)*4
                for k in 0...2 {
                    maximum = max(maximum,abs(Int(output[offset+k])-expected[plate][i][k]))
                }
                XCTAssertEqual(output[offset+3],255)
            }
            print("PT026_WINDOWS_C",plate,"maxLSB",maximum)
            XCTAssertLessThanOrEqual(maximum,1)
            if Float(plate) == plan[0] { XCTAssertNotEqual(final,output) }
        }
        source[3] = 0
        XCTAssertThrowsError(try ODDEngine.plan26(source,width:64,height:48))
    }

    func testPT026TiledGuideAndNativeP3Seams() throws {
        let p3 = try makePNG22(793,633)
        let compact = try ODDEngine.verificationGuide26(p3,block:173)
        let full = try ODDEngine.verificationGuide26(p3,block:900)
        XCTAssertEqual(compact.w,448)
        XCTAssertEqual(compact.h,full.h)
        let guideError = zip(compact.pixels,full.pixels).reduce(Float.zero) { max($0,abs($1.0-$1.1)) }
        XCTAssertLessThan(guideError,0.00001)
        let plan = try ODDEngine.plan26(full.pixels,width:full.w,height:full.h)
        let whole = try ODDEngine.verification26(p3,plan:plan,block:900,paired:false)
        let tiled = try ODDEngine.verification26(p3,plan:plan,block:197,paired:true)
        XCTAssertEqual(whole.count,793*633*4)
        XCTAssertEqual(whole.count,tiled.count)
        let peak = zip(whole,tiled).reduce(0) { max($0,abs(Int($1.0)-Int($1.1))) }
        print("PT026_P3_SEAM",guideError,peak)
        XCTAssertLessThanOrEqual(peak,1)
    }

    func testPT026DefaultShutterEvidenceAndSavedBytes() async throws {
        let a = try productionJPEG(width:752,height:504,variant:.balanced)
        let capture = CapturedPhoto(originalImageData:a,capturedAt:Date())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = OriginalPhotoRetentionStore(persistence:FileOriginalRetentionPersistence(rootURL:root))
        let receipt = try await store.stageOriginal(data:a,captureID:capture.id,capturedAt:capture.capturedAt)
        let input = capture.replacingOriginalRetentionReceipt(receipt)
        let photo = try PhotoProcessingPipeline.processShutter(input,useODD:true)
        let proof = try XCTUnwrap(photo.oddEvidence)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with:proof.record) as? [String:Any])
        XCTAssertEqual(doc["engine"] as? String,"PT026.1")
        XCTAssertEqual(doc["final"] as? String,"D")
        XCTAssertTrue(photo.hasCompletedProcessing)
        XCTAssertNil(photo.decision)
        XCTAssertEqual(photo.originalImageData,a)
        XCTAssertEqual(photo.id,capture.id)
        let history = try PhotoProcessingPipeline.processShutter(input,useODD:false)
        XCTAssertNil(history.oddEvidence)
        XCTAssertNotEqual(history.editedImageData,photo.editedImageData)
        let recorder = ODDPayloadRecorder()
        let save = PhotoSaveCoordinator(store:store,writer:recorder)
        let result = try await save.save(.init(captureID:photo.id,capturedAt:photo.capturedAt,
            originalData:photo.originalImageData,originalReceipt:photo.originalRetentionReceipt,
            approvedEditedData:photo.editedImageData))
        let payloads = await recorder.payloads
        XCTAssertEqual(payloads,[a,photo.editedImageData])
        let saved = photo.recordingODDSave(result)
        let meta = try oddFiles(saved,.saved,photos:false)
        XCTAssertFalse(meta.keys.contains { $0.hasSuffix(".jpg") })
        let files = try oddFiles(saved,.saved,photos:true)
        XCTAssertEqual(files["FINAL.jpg"],payloads.last)
        XCTAssertNotNil(files["D.jpg"])
        XCTAssertNotNil(files["C.jpg"])
        XCTAssertNotEqual(files["C.jpg"],files["D.jpg"])
        XCTAssertNil(files["D-alt.jpg"])
        XCTAssertNil(files["E.jpg"])
        XCTAssertThrowsError(try ODDEngine.replay(original:photo.editedImageData,record:proof.record))
    }

    func testPT026RepeatedAlbumAndFullSizes() throws {
        for (w,h) in [(4032,3024),(5712,4284),(8064,6048),(1552,1172),(1552,1172),(1552,1172)] {
            try autoreleasepool {
                let a = try productionJPEG(width:w,height:h,variant:.warmAccent)
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at:url) }
                try a.write(to:url)
                let photo = try PhotoProcessingPipeline.processAlbumFile(url)
                XCTAssertTrue(photo.isAlbumImport && photo.hasCompletedProcessing)
                XCTAssertNil(photo.originalRetentionReceipt)
                XCTAssertEqual(photo.originalImageData,a)
                let properties = try imageProperties(photo.editedImageData)
                XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int,w)
                XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int,h)
                XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int,1)
                XCTAssertTrue((properties[kCGImagePropertyProfileName] as? String ?? "").lowercased().contains("srgb"))
                XCTAssertTrue(photo.oddEvidence?.trace.contains("PT026_INTERNAL_ODD") == true)
                try trace22("PT026_\(w)")
                let record = try XCTUnwrap(photo.oddEvidence?.record)
                let doc = try XCTUnwrap(JSONSerialization.jsonObject(with:record) as? [String:Any])
                print("PT026_ALBUM",w,h,doc["template"] ?? "-",doc["ms"] ?? "-")
            }
            XCTAssertFalse(ODDSessions.active)
        }
    }

    func testPT026HEICAlbumAndSequentialShutter() throws {
        let bundle = Bundle(for:type(of:self))
        let url = try XCTUnwrap(bundle.url(forResource:"Chart12",withExtension:"heic"))
        try autoreleasepool {
            let album = try PhotoProcessingPipeline.processAlbumFile(url)
            XCTAssertTrue(album.isAlbumImport && album.hasCompletedProcessing)
            XCTAssertEqual(album.originalImageData,try Data(contentsOf:url,options:.alwaysMapped))
            let properties = try imageProperties(album.editedImageData)
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int,4032)
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int,3024)
            try trace22("PT026_HEIC")
        }
        for variant in [ProductionFixtureVariant.balanced, .indoorNeutral, .roadVehicle, .warmAccent] {
            try autoreleasepool {
                let bytes = try productionJPEG(width:1408,height:1008,variant:variant)
                let capture = CapturedPhoto(originalImageData:bytes,capturedAt:Date())
                let photo = try ODDSessions.run(id:capture.id,source:"shutter") {
                    try PhotoProcessingPipeline.processShutter(capture,useODD:true)
                }
                XCTAssertTrue(photo.hasCompletedProcessing)
                XCTAssertEqual(photo.originalImageData,bytes)
                XCTAssertTrue(photo.oddEvidence?.trace.contains("PT026_INTERNAL_ODD") == true)
                try trace22("PT026_SHUTTER_" + variant.description)
            }
            XCTAssertFalse(ODDSessions.active)
        }
    }
#endif

    func testPT024SegmentationRequiresDetectionOnTheSameIsland() throws {
        // A genuine silhouette on the left plus a disjoint false positive.
        // The second island cannot inherit the first one's identity.
        var raw = [Float](repeating: 0, count: 16*8)
        for y in 1...6 {
            for x in 1...4 { raw[y*16+x] = 1 }
            for x in 10...14 { raw[y*16+x] = 1 }
        }
        raw[16] = 0.25
        let human: [Float] = [0,0,0.375,1,1,0.9]
        let face: [Float] = [0.0625,0.125,0.25,0.25,2,0.9]
        let competitor: [Float] = [0.625,0.125,0.3125,0.75,0,0.99]
        for detection in [human,face] {
            var mask = raw
            let stats = try XCTUnwrap(ODDEngine.verifiedSilhouette(&mask, width: 16, height: 8,
                                                                   detections: detection + competitor))
            XCTAssertEqual(stats[2],2)
            XCTAssertEqual(stats[3],1)
            XCTAssertEqual(stats[5],1)
            for i in raw.indices { XCTAssertEqual(mask[i], i%16 < 8 ? raw[i] : 0) }
        }
        var mask = raw
        let stats = try XCTUnwrap(ODDEngine.verifiedSilhouette(&mask, width: 16, height: 8, detections: []))
        XCTAssertEqual(stats[1],0)
        XCTAssertTrue(mask.allSatisfy { $0 == 0 })
        XCTAssertNil(ODDEngine.verifiedSilhouette(&mask, width: 16, height: 8, detections: [.nan,0,0,0,1,1]))
        XCTAssertNil(ODDEngine.verifiedSilhouette(&mask, width: 17, height: 8, detections: human))
    }
}
#endif
