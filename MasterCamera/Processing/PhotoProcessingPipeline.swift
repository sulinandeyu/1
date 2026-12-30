import Foundation
import Darwin
import ImageIO

/// All heavy UI work shares a single render lane in the experimental build.
/// Detached work inherits cancellation explicitly, including while queued.
enum PhotoWork {
    static func run<T: Sendable>(
        id: UUID, source: String, _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let work = Task.detached(priority: .userInitiated) {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
            return try ODDSessions.run(id: id, source: source, body)
#else
            try Task.checkCancellation()
            return try autoreleasepool(invoking: body)
#endif
        }
        return try await withTaskCancellationHandler {
            let result = try await work.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            work.cancel()
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
            ODDSessions.cancel(id: id)
#endif
        }
    }
}

final class PhotoProcessingPipeline {
    private let analyzer: PhotoAnalyzer
    private let problemDetector: PhotoProblemDetector
    private let photographyDirector: PhotographyDirector
    private let candidatePlanner: PhotographyCandidatePlanner
    private let renderer: CoreImageRenderer
    private let qualityService: QualityCheckService
    private let diagnosticsService: ImageProcessingDiagnosticsService
    private let configuration: ProcessingConfiguration
    private let referenceMatcher: PhotographyReferenceMatcher?

    init(
        analyzer: PhotoAnalyzer = PhotoAnalyzer(),
        problemDetector: PhotoProblemDetector = PhotoProblemDetector(),
        photographyDirector: PhotographyDirector = PhotographyDirector(),
        candidatePlanner: PhotographyCandidatePlanner = PhotographyCandidatePlanner(),
        renderer: CoreImageRenderer = CoreImageRenderer(),
        qualityService: QualityCheckService = QualityCheckService(),
        diagnosticsService: ImageProcessingDiagnosticsService = ImageProcessingDiagnosticsService(),
        configuration: ProcessingConfiguration = .current,
        referenceMatcher: PhotographyReferenceMatcher? = PhotographyReferenceMatcher.loadBundledForValidation()
    ) {
        self.analyzer = analyzer
        self.problemDetector = problemDetector
        self.photographyDirector = photographyDirector
        self.candidatePlanner = candidatePlanner
        self.renderer = renderer
        self.qualityService = qualityService
        self.diagnosticsService = diagnosticsService
        self.configuration = configuration
        self.referenceMatcher = referenceMatcher
    }

    /// Only PhotosPicker receipts enter here. A is mapped from the copied
    /// file, never staged as a new camera capture. No historical diagnostics.
    static func processAlbumFile(_ url: URL, id: UUID = UUID()) throws -> CapturedPhoto {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        return try processAlbumFile(url, id: id, edition: .current)
#else
        return try PhotoProcessingPipeline().process(albumInput(url, id: id))
#endif
    }

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    static func processAlbumFile(_ url: URL, id: UUID, edition: ODDEngine.Edition) throws -> CapturedPhoto {
        try ODDSessions.run(id: id, source: "album") {
            ODDSessions.mark("album_map")
            let input = try albumInput(url, id: id)
            try ODDSessions.check()
            return try processShutter(input, useODD: true, edition: edition)
        }
    }
#endif

    static func albumInput(_ url: URL, id: UUID) throws -> CapturedPhoto {
        let bytes = try Data(contentsOf: url, options: .alwaysMapped)
        guard let size = orientedSize(bytes) else {
            throw PhotoProcessingError.qualityValidationFailed("不支持该相册格式、文件不完整或元数据无效。")
        }
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        ODDSessions.mark("album_mapped", [
            "bytes": String(bytes.count), "width": String(Int(size.width)), "height": String(Int(size.height))
        ])
#endif
        return CapturedPhoto(id: id, originalImageData: bytes, capturedAt: Date(), isAlbumImport: true)
    }

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    /// Called after staging a shutter A or mapping a selected album file. Diagnostic imports and the B control keep the
    /// existing pipeline. An ODD error must reach the original-only rescue UI.
    static func processShutter(_ photo: CapturedPhoto, useODD: Bool,
                               edition: ODDEngine.Edition = .current) throws -> CapturedPhoto {
        guard useODD, !photo.isDiagnosticImport else {
            return try PhotoProcessingPipeline().process(photo)
        }
        let start = ProcessInfo.processInfo.systemUptime
        let thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        let startingMemory = memoryFootprint()
        let result: ODDResult
        switch edition {
        case .adaptive26: result = try ODDEngine.render26(original: photo.originalImageData)
        case .joint24: result = try ODDEngine().render(original: photo.originalImageData)
        }
        guard result.jpeg != photo.originalImageData,
              let size = orientedSize(photo.originalImageData),
              orientedSize(result.jpeg, requireJPEG: true) == size else {
            throw PhotoProcessingError.qualityValidationFailed("ODD 未生成有效的全分辨率 JPEG")
        }
        let duration = milliseconds(ProcessInfo.processInfo.systemUptime - start)
        let memory = memorySummary(start: startingMemory, end: memoryFootprint())
        let thermalEnd = ProcessInfo.processInfo.thermalState.rawValue
        let diagnostics = "\(Int(size.width)) × \(Int(size.height)) · ODD \(duration) ms · \(memory)"
            + " · 系统热状态 \(thermalStart) → \(thermalEnd)"
        return photo.completingODD(
            jpeg: result.jpeg,
            evidence: .init(captureID: photo.id, name: result.name, trace: result.trace,
                            diagnostics: diagnostics, record: result.record)
        )
    }

#endif

    private static func orientedSize(_ data: Data, requireJPEG: Bool = false) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              !requireJPEG || CGImageSourceGetType(source).map({ $0 as String }) == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation)
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
    }

    private func legacyStage(_ name: String, diagnostic: Bool = false) throws {
        try Task.checkCancellation()
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        try ODDSessions.check()
        ODDSessions.mark(name)
        if diagnostic && ODDSessions.constrained {
            throw PhotoProcessingError.qualityValidationFailed("设备内存紧张，已暂停额外诊断。请稍后重试。")
        }
#endif
    }

    func process(_ photo: CapturedPhoto) throws -> CapturedPhoto {
        let totalStart = ProcessInfo.processInfo.systemUptime
        let startingMemory = Self.memoryFootprint()
        try legacyStage("legacy_analysis", diagnostic: photo.isDiagnosticImport)
        let analysisStart = totalStart
        // 1. 理解照片
        let analysis = try analyzer.analyze(
            data: photo.originalImageData,
            capturedSkinMask: photo.skinMask
        )
        let analysisDuration = ProcessInfo.processInfo.systemUptime - analysisStart
        AppLogger.imageEngine.info(
            "分析完成 \(Self.milliseconds(analysisDuration))ms：\(analysis.traceSummary, privacy: .public)"
        )
        // 2. 找问题
        let decisionStart = ProcessInfo.processInfo.systemUptime
        let problemReport = problemDetector.detect(in: analysis)
        let structuredDiagnosis = problemDetector.structuredDiagnosis(
            in: analysis,
            report: problemReport
        )
        // 3–4. PT-PRODUCTION-001：正式 B 使用当前照片的结构化诊断、
        // 测量摄影目标和同一动态求解器。场景标签只提供边界信号，
        // 不再把“未知场景”直接降级成近中性配方。
        let productionTargets: [PhotographyTargetProfile]
        switch configuration.productionAutomaticEditMode {
        case .legacyMeasuredV1:
            productionTargets = [
                PhotographyTargetProfile.measuredProductionLegacy(
                    analysis: analysis,
                    problems: problemReport
                )
            ]
        case .photographicMasterV2:
            productionTargets = PhotographyTargetProfile.measuredProductionCandidates(
                analysis: analysis,
                problems: problemReport
            )
        }
        let productionDecisions = productionTargets.map { target in
            photographyDirector.direct(
                analysis: analysis,
                problems: problemReport,
                targetProfile: target,
                structuredDiagnosis: structuredDiagnosis,
                enableMeasuredAestheticPlanning: true
            )
        }
        guard let decision = productionDecisions.first else {
            throw PhotoProcessingError.candidateEvaluationFailed("没有生成可执行的摄影目标。")
        }
        let decisionDuration = ProcessInfo.processInfo.systemUptime - decisionStart
        let treatmentTrace = decision.treatmentPlan.regionalTreatments
            .map { treatment in
                "\(treatment.region.rawValue){confidence=\(String(format: "%.2f", treatment.confidence)); \(treatment.parameters)}"
            }
            .joined(separator: "；")
        let parameterEvidenceTrace = decision.parameterEvidence
            .map {
                let rules = $0.knowledgeRuleIDs.map(\.rawValue).joined(separator: ",")
                return "\($0.key.rawValue){rules=\(rules); input=\($0.inputEvidence); target=\($0.target); range=\($0.minimumValue)...\($0.maximumValue); value=\($0.actualValue); region=\($0.affectedRegion.rawValue); status=\($0.decisionStatus.rawValue)}"
            }
            .joined(separator: "；")
        AppLogger.imageEngine.info(
            "摄影总监决策完成 \(Self.milliseconds(decisionDuration))ms：候选目标=\(productionDecisions.map(\.targetProfileIdentifier).joined(separator: ","), privacy: .public)；首目标场景仅作分析=\(decision.sceneStrategy.rawValue)，逐图目标=\(decision.adaptiveTarget.summaryText, privacy: .public)，目标依据=\(decision.adaptiveTarget.rationale, privacy: .public)，区域计划=[\(treatmentTrace, privacy: .public)]，逐图参数=[\(parameterEvidenceTrace, privacy: .public)]，人物保护=\(decision.treatmentPlan.portraitProtection.isActive)，结构化问题=[\(structuredDiagnosis.traceSummary, privacy: .public)]，配方=\(decision.recipe.traceSummary, privacy: .public)"
        )
        // 5. 先在低分辨率预览上比较由同一摄影决策派生的候选。
        try legacyStage("legacy_candidates", diagnostic: photo.isDiagnosticImport)
        let candidateStart = ProcessInfo.processInfo.systemUptime
        let candidateResult = try evaluateCandidates(
            originalData: photo.originalImageData,
            decisions: productionDecisions,
            analysis: analysis,
            problems: problemReport,
            retainPreviews: photo.isDiagnosticImport
        )
        let candidateDuration = ProcessInfo.processInfo.systemUptime - candidateStart
        let selectedDecision = candidateResult.decision.replacingRecipe(
            with: candidateResult.plan.recipe,
            analysis: analysis
        )
        AppLogger.imageEngine.info(
            "候选评估完成 \(Self.milliseconds(candidateDuration))ms：选择=\(candidateResult.plan.intent.rawValue, privacy: .public)，原因=\(candidateResult.selectionReason, privacy: .public)"
        )

        // 6. 只对优胜方案执行完整分辨率渲染。
        try legacyStage("legacy_render_B", diagnostic: photo.isDiagnosticImport)
        let renderStart = ProcessInfo.processInfo.systemUptime
        let initialEditedData = try renderer.renderAutomaticEdit(
            from: photo.originalImageData,
            recipe: selectedDecision.recipe,
            analysis: analysis,
            adaptiveRegionalTonePlan: selectedDecision.adaptiveRegionalTonePlan
        )
        let initialRegionalExecutionDetails = renderer.regionalExecutionDetails(
            for: selectedDecision.recipe,
            analysis: analysis,
            adaptiveRegionalTonePlan: selectedDecision.adaptiveRegionalTonePlan
        ) + renderer.adaptiveRegionalExecutionDetails(
            analysis: analysis,
            plan: selectedDecision.adaptiveRegionalTonePlan
        )
        let recognitionReason = analysis.sceneRecognitionDiagnostics.reason ?? "none"
        let segmentationReason = analysis.segmentationDiagnostics.reason ?? "none"
        let regionalExecutionSummary = initialRegionalExecutionDetails.joined(separator: "；")
        AppLogger.imageEngine.info(
            "识别/分割状态：scene=\(analysis.sceneRecognitionDiagnostics.status.rawValue, privacy: .public) confidence=\(analysis.sceneRecognitionDiagnostics.topConfidence) reason=\(recognitionReason, privacy: .public)；segmentation=\(analysis.segmentationDiagnostics.status.rawValue, privacy: .public) reason=\(segmentationReason, privacy: .public)；区域回执=[\(regionalExecutionSummary, privacy: .public)]"
        )
        let renderDuration = ProcessInfo.processInfo.systemUptime - renderStart
        // 7. 与原片比较并检查成片质量；最多只允许一次有边界修正。
        try legacyStage("legacy_quality", diagnostic: photo.isDiagnosticImport)
        let qualityStart = ProcessInfo.processInfo.systemUptime
        let initialQualityCheck = try qualityService.check(
            originalData: photo.originalImageData,
            editedData: initialEditedData,
            sourceAnalysis: analysis,
            expectedRegions: selectedDecision.treatmentPlan.regionalTreatments.map(\.region),
            regionalExecutionDetails: initialRegionalExecutionDetails,
            intentionalNeutralToneRegions: selectedDecision.adaptiveRegionalTonePlan?
                .intentionalNeutralToneRegions ?? []
        )
        logQualityEvidence(
            label: "正式B全分辨率初版",
            quality: initialQualityCheck,
            sourceAverageLuminance: analysis.averageLuminance,
            recipe: selectedDecision.recipe,
            regionalExecutionDetails: initialRegionalExecutionDetails
        )
        try legacyStage("legacy_feedback", diagnostic: photo.isDiagnosticImport)
        let finalEdit = try chooseFinalEdit(
            originalData: photo.originalImageData,
            initialEditedData: initialEditedData,
            initialQualityCheck: initialQualityCheck,
            initialRecipe: selectedDecision.recipe,
            target: selectedDecision.adaptiveTarget,
            aestheticPlan: selectedDecision.aestheticPlan,
            analysis: analysis,
            expectedRegions: selectedDecision.treatmentPlan.regionalTreatments.map(\.region),
            adaptiveRegionalTonePlan: selectedDecision.adaptiveRegionalTonePlan
        )
        let finalDecision = selectedDecision.replacingRecipe(
            with: finalEdit.recipe,
            analysis: analysis,
            adaptiveRegionalTonePlan: finalEdit.regionalTonePlan
        )
        let qualityDuration = ProcessInfo.processInfo.systemUptime - qualityStart
        let totalDuration = ProcessInfo.processInfo.systemUptime - totalStart
        let finishingMemory = Self.memoryFootprint()
        AppLogger.imageEngine.info(
            "处理完成：渲染=\(Self.milliseconds(renderDuration))ms，质检/回退=\(Self.milliseconds(qualityDuration))ms，总计=\(Self.milliseconds(totalDuration))ms，状态=\(finalEdit.qualityCheck.status.rawValue)，安全回退=\(finalEdit.qualityCheck.fallbackApplied)，RGB_MAE=\(finalEdit.qualityCheck.processingImpact.normalizedMeanAbsoluteRGBDifference)，变化像素=\(finalEdit.qualityCheck.processingImpact.changedPixelRatio)，肤色偏移=\(finalEdit.qualityCheck.colorIntegrity.skinColorDifference)，中性色染色=\(finalEdit.qualityCheck.colorIntegrity.neutralChromaIncrease)，最终配方=\(finalEdit.recipe.traceSummary, privacy: .public)"
        )

        // The reference-driven path is an isolated experiment. It runs only for
        // explicit diagnostic imports, produces candidate C, and never replaces B.
        if photo.isDiagnosticImport { try legacyStage("legacy_reference", diagnostic: photo.isDiagnosticImport) }
        let referenceValidation = evaluateReferenceCandidate(
            originalData: photo.originalImageData,
            analysis: analysis,
            problems: problemReport,
            isDiagnosticImport: photo.isDiagnosticImport
        )
        if photo.isDiagnosticImport { try legacyStage("legacy_measured", diagnostic: photo.isDiagnosticImport) }
        let measuredAestheticValidation = configuration.diagnosticValidation.isolatedManualOnly ? nil : evaluateMeasuredAestheticCandidate(
            originalData: photo.originalImageData,
            analysis: analysis,
            problems: problemReport,
            isDiagnosticImport: photo.isDiagnosticImport
        )
        if photo.isDiagnosticImport { try legacyStage("legacy_experiments", diagnostic: photo.isDiagnosticImport) }
        let aestheticTargetExperiments = configuration.diagnosticValidation.isolatedManualOnly ? [] : evaluateAestheticTargetExperiments(
            originalData: photo.originalImageData,
            analysis: analysis,
            problems: problemReport,
            isDiagnosticImport: photo.isDiagnosticImport
        )
        let targetExplorationAssessment = evaluateTargetExploration(
            measuredCandidate: measuredAestheticValidation,
            experiments: aestheticTargetExperiments,
            analysis: analysis
        )
        if photo.isDiagnosticImport { try legacyStage("legacy_manual", diagnostic: photo.isDiagnosticImport) }
        let manualValidation = evaluateManualCandidate(
            originalData: photo.originalImageData,
            analysis: analysis,
            isDiagnosticImport: photo.isDiagnosticImport
        )
        if photo.isDiagnosticImport { try legacyStage("legacy_v2", diagnostic: photo.isDiagnosticImport) }
        let automaticDirectorV2Validation = configuration.diagnosticValidation.isolatedManualOnly ? nil : evaluateAutomaticDirectorV2(
            originalData: photo.originalImageData,
            analysis: analysis,
            problems: problemReport,
            diagnosis: structuredDiagnosis,
            isDiagnosticImport: photo.isDiagnosticImport
        )

        var stageRecords = [
            ProcessingStageRecord(
                name: "照片理解",
                durationMilliseconds: Self.milliseconds(analysisDuration),
                executed: true,
                detail: "\(analysis.semanticScene.rawValue) · \(analysis.semanticLabels.count) 个语义标签"
            ),
            ProcessingStageRecord(
                name: "问题诊断与摄影总监方案",
                durationMilliseconds: Self.milliseconds(decisionDuration),
                executed: true,
                detail: "\(problemReport.problems.count) 个问题 · \(finalDecision.sceneStrategy.rawValue) · \(finalDecision.targetProfileIdentifier)"
            ),
            ProcessingStageRecord(
                name: "低分辨率候选评估",
                durationMilliseconds: Self.milliseconds(candidateDuration),
                executed: true,
                detail: "\(candidateResult.evaluations.filter { $0.status != .skipped }.count) 个候选 · 选择 \(candidateResult.plan.intent.rawValue)"
            ),
            ProcessingStageRecord(
                name: "完整分辨率渲染",
                durationMilliseconds: Self.milliseconds(renderDuration),
                executed: true,
                detail: "Core Image · extended linear sRGB → sRGB"
            ),
            ProcessingStageRecord(
                name: "质量检查与回退",
                durationMilliseconds: Self.milliseconds(qualityDuration),
                executed: true,
                detail: finalEdit.qualityCheck.summaryText
            ),
            ProcessingStageRecord(
                name: "总耗时",
                durationMilliseconds: Self.milliseconds(totalDuration),
                executed: true,
                detail: Self.memorySummary(start: startingMemory, end: finishingMemory)
            )
        ]
        if let referenceStage = referenceValidation?.stage {
            stageRecords.append(referenceStage)
        }
        if let measuredStage = measuredAestheticValidation?.stage {
            stageRecords.append(measuredStage)
        }
        stageRecords.append(contentsOf: aestheticTargetExperiments.map { $0.result.stage })
        if photo.isDiagnosticImport, !configuration.diagnosticValidation.isolatedManualOnly {
            stageRecords.append(ProcessingStageRecord(
                name: "摄影目标空间真实像素验证",
                durationMilliseconds: 0,
                executed: targetExplorationAssessment.status != .incompleteRenderEvidence,
                detail: targetExplorationAssessment.detailLine
            ))
        }
        if let manualStage = manualValidation?.stage {
            stageRecords.append(manualStage)
        }
        if let v2 = automaticDirectorV2Validation {
            stageRecords.append(v2.stage)
        }
        try legacyStage("legacy_diagnostics", diagnostic: photo.isDiagnosticImport)
        let diagnosticsResult: ImageDiagnosticsResult?
        do {
            let finalRegionImpacts = try qualityService.measureRegionImpacts(
                originalData: photo.originalImageData,
                editedData: finalEdit.data,
                analysis: analysis
            )
            diagnosticsResult = try diagnosticsService.inspect(
                originalData: photo.originalImageData,
                editedData: finalEdit.data,
                executedModules: renderer.executedModuleNames(
                    for: finalEdit.recipe,
                    analysis: finalEdit.analysis,
                    manualRegionalAdjustments: finalDecision.adaptiveRegionalTonePlan?.adjustments ?? []
                ),
                regionalExecutionDetails: renderer.regionalExecutionDetails(
                    for: finalEdit.recipe,
                    analysis: finalEdit.analysis,
                    adaptiveRegionalTonePlan: finalDecision.adaptiveRegionalTonePlan
                ) + renderer.adaptiveRegionalExecutionDetails(
                    analysis: finalEdit.analysis,
                    plan: finalDecision.adaptiveRegionalTonePlan
                ),
                parameterExecutionResults: parameterExecutionResults(
                    decision: finalDecision,
                    source: analysis,
                    edited: finalEdit.qualityCheck.measuredAnalysis,
                    regionImpacts: finalRegionImpacts
                ),
                candidateEvaluations: candidateResult.evaluations,
                finalRegionImpacts: finalRegionImpacts,
                referenceValidationDetails: (referenceValidation?.details ?? [])
                    + (measuredAestheticValidation?.details ?? [])
                    + aestheticTargetExperiments.flatMap { $0.result.details }
                    + [targetExplorationAssessment.detailLine]
                    + (manualValidation?.details ?? [])
                    + (automaticDirectorV2Validation?.details ?? []),
                stages: stageRecords,
                fallbackReason: finalEdit.fallbackReason
            )
        } catch {
            diagnosticsResult = nil
            AppLogger.imageEngine.error("成片差异诊断失败：\(error.localizedDescription)")
        }

        try legacyStage("legacy_previews", diagnostic: photo.isDiagnosticImport)
        let stagePreviews: [ProcessingStagePreview]
        do {
            let renderedStages = try renderer.renderStagePreviews(
                from: photo.originalImageData,
                recipe: finalEdit.recipe,
                analysis: finalEdit.analysis,
                adaptiveRegionalTonePlan: finalDecision.adaptiveRegionalTonePlan
            )
            if photo.isDiagnosticImport {
                let maskDiagnostics = try renderer.renderMaskDiagnosticPreviews(
                    from: photo.originalImageData,
                    analysis: analysis,
                    recipe: finalEdit.recipe
                )
                var comparisonPreviews = [
                    ProcessingStagePreview(name: "A 原始照片", imageData: photo.originalImageData),
                    ProcessingStagePreview(name: "B 当前正式算法成片", imageData: finalEdit.data)
                ]
                if let referencePreview = referenceValidation?.preview {
                    comparisonPreviews.append(referencePreview)
                }
                if let measuredPreview = measuredAestheticValidation?.preview {
                    comparisonPreviews.append(measuredPreview)
                }
                comparisonPreviews.append(contentsOf: aestheticTargetExperiments.compactMap { $0.result.preview })
                if let manualPreview = manualValidation?.preview {
                    comparisonPreviews.append(manualPreview)
                }
                if let v2 = automaticDirectorV2Validation {
                    comparisonPreviews.append(contentsOf: v2.previews)
                }
                let manualProbePreviews = (try? renderer.renderManualParameterProbePreviews(
                    from: photo.originalImageData,
                    analysis: analysis
                )) ?? []
                stagePreviews = comparisonPreviews
                    + candidateResult.previews
                    + renderedStages
                    + maskDiagnostics
                    + manualProbePreviews
            } else {
                stagePreviews = renderedStages
            }
        } catch {
            // Candidate previews were already rendered successfully and remain useful
            // even if a later full-stage or mask diagnostic preview fails.
            if photo.isDiagnosticImport {
                var comparisonPreviews = [
                    ProcessingStagePreview(name: "A 原始照片", imageData: photo.originalImageData),
                    ProcessingStagePreview(name: "B 当前正式算法成片", imageData: finalEdit.data)
                ]
                if let referencePreview = referenceValidation?.preview {
                    comparisonPreviews.append(referencePreview)
                }
                if let measuredPreview = measuredAestheticValidation?.preview {
                    comparisonPreviews.append(measuredPreview)
                }
                if let manualPreview = manualValidation?.preview {
                    comparisonPreviews.append(manualPreview)
                }
                if let v2 = automaticDirectorV2Validation {
                    comparisonPreviews.append(contentsOf: v2.previews)
                }
                stagePreviews = comparisonPreviews + candidateResult.previews
            } else {
                stagePreviews = []
            }
            AppLogger.imageEngine.error("处理阶段预览生成失败：\(error.localizedDescription)")
        }

        if photo.isDiagnosticImport { try legacyStage("legacy_evidence", diagnostic: photo.isDiagnosticImport) }
        let diagnosticCandidates = photo.isDiagnosticImport
            ? makeDiagnosticCandidateEvidence(
                finalDecision: finalDecision,
                finalRecipe: finalEdit.recipe,
                finalAnalysis: finalEdit.analysis,
                finalQualityCheck: finalEdit.qualityCheck,
                finalFallbackReason: finalEdit.fallbackReason,
                referenceValidation: referenceValidation,
                measuredAestheticValidation: measuredAestheticValidation,
                aestheticTargetExperiments: aestheticTargetExperiments,
                targetExplorationAssessment: targetExplorationAssessment,
                manualValidation: manualValidation,
                automaticDirectorV2Validation: automaticDirectorV2Validation
            )
            : []

        // 8. 返回可预览的原片与成片；用户确认后由 PhotoLibraryManager 保存。
        return CapturedPhoto(
            id: photo.id,
            originalImageData: photo.originalImageData,
            editedImageData: finalEdit.data,
            capturedAt: photo.capturedAt,
            isDiagnosticImport: photo.isDiagnosticImport,
            isAlbumImport: photo.isAlbumImport,
            skinMask: photo.skinMask,
            analysis: analysis,
            problemReport: problemReport,
            decision: finalDecision,
            qualityCheck: finalEdit.qualityCheck,
            processingDiagnostics: diagnosticsResult?.diagnostics,
            differenceImageData: diagnosticsResult?.differenceImageData,
            processingStagePreviews: stagePreviews,
            diagnosticCandidates: diagnosticCandidates,
            originalRetentionReceipt: photo.originalRetentionReceipt
        )
    }

    private func makeDiagnosticCandidateEvidence(
        finalDecision: PhotographyDecision,
        finalRecipe: AutomaticEditingRecipe,
        finalAnalysis: PhotoAnalysis?,
        finalQualityCheck: QualityCheckResult,
        finalFallbackReason: String?,
        referenceValidation: ReferenceValidationCandidateResult?,
        measuredAestheticValidation: IsolatedDiagnosticCandidateResult?,
        aestheticTargetExperiments: [AestheticExperimentCandidateResult],
        targetExplorationAssessment: PhotographyTargetExplorationAssessment,
        manualValidation: IsolatedDiagnosticCandidateResult?,
        automaticDirectorV2Validation: AutomaticDirectorV2ValidationResult?
    ) -> [DiagnosticCandidateEvidence] {
        let parameterPlan = finalDecision.parameterEvidence.map { item in
            let rules = item.knowledgeRuleIDs.map(\.rawValue).joined(separator: ",")
            return "\(item.key.rawValue){input=\(item.inputEvidence);target=\(item.target);value=\(item.actualValue);region=\(item.affectedRegion.rawValue);status=\(item.decisionStatus.rawValue);rules=\(rules)}"
        }
        let bRegionalExecution = renderer.regionalExecutionDetails(
            for: finalRecipe,
            analysis: finalAnalysis,
            adaptiveRegionalTonePlan: finalDecision.adaptiveRegionalTonePlan
        )
        var bStates: [DiagnosticCandidateState] = [.planned, .executed]
        var bFallback: [String] = []
        if finalQualityCheck.fallbackApplied || finalFallbackReason != nil {
            bStates.append(.fallback)
            bFallback.append(finalFallbackReason ?? "质量检查应用了安全修正")
        }
        var bLifecycle = finalDecision.recipeLifecycle
        bLifecycle.append(PhotographyRecipeLifecycleSnapshot(
            stage: "finalRenderedSelection",
            recipeSummary: finalRecipe.traceSummary,
            changes: finalRecipe.lifecycleChanges(from: finalDecision.recipe)
        ))
        let a = DiagnosticCandidateEvidence(
            identifier: "A",
            displayName: "原图",
            states: [.executed],
            imageStageName: "A 原始照片",
            planned: [],
            executed: ["未经像素后期；作为同源输入与比较基准"],
            rejected: [],
            fallback: [],
            unavailable: [],
            qualityStatus: "source",
            targetQualityStatus: "source_not_applicable",
            humanAestheticStatus: "source_reference",
            assessmentEvidence: ["A 是同源输入，不接受技术成片或审美优胜判定。"],
            parameterLifecycle: [],
            durationMilliseconds: nil
        )
        let b = DiagnosticCandidateEvidence(
            identifier: "B",
            displayName: "正式算法实际成片",
            states: bStates,
            imageStageName: "B 当前正式算法成片",
            planned: [
                "target=\(finalDecision.adaptiveTarget.summaryText)",
                "recipe=\(finalRecipe.traceSummary)"
            ] + parameterPlan,
            executed: [
                "modules=\(renderer.executedModuleNames(for: finalRecipe, analysis: finalAnalysis).joined(separator: " -> "))"
            ] + bRegionalExecution,
            rejected: [],
            fallback: bFallback,
            unavailable: [],
            qualityStatus: finalQualityCheck.status.rawValue,
            targetQualityStatus: "formal_algorithm_not_reassessed_in_experiment",
            humanAestheticStatus: "awaiting_blind_review",
            assessmentEvidence: ["B 保持正式算法；本轮未用 D/E 的目标分数替代人工偏好。"],
            parameterLifecycle: bLifecycle,
            durationMilliseconds: nil
        )
        var candidates = [
            a,
            b,
            evidence(
                identifier: "C",
                displayName: "摄影参考校准候选",
                preview: referenceValidation?.preview,
                details: referenceValidation?.details,
                stage: referenceValidation?.stage,
                nilReason: "摄影参考候选未启用或许可过滤索引不可用"
            ),
            evidence(
                identifier: "D",
                displayName: "逐图自动后期诊断候选",
                preview: measuredAestheticValidation?.preview,
                details: (measuredAestheticValidation?.details ?? []) + [targetExplorationAssessment.detailLine],
                stage: measuredAestheticValidation?.stage,
                parameterLifecycle: measuredAestheticValidation?.parameterLifecycle ?? [],
                nilReason: "D 诊断路径未启用"
            )
        ]
        candidates.append(contentsOf: aestheticTargetExperiments.map { experiment in
            evidence(
                identifier: experiment.identifier,
                displayName: experiment.displayName,
                preview: experiment.result.preview,
                details: experiment.result.details + [targetExplorationAssessment.detailLine],
                stage: experiment.result.stage,
                nilReason: "\(experiment.identifier) 目标实验未启用"
            )
        })
        candidates.append(
            evidence(
                identifier: "M",
                displayName: "人工参数渲染验证",
                preview: manualValidation?.preview,
                details: manualValidation?.details,
                stage: manualValidation?.stage,
                nilReason: "M 诊断路径未启用"
            )
        )
        candidates.append(contentsOf: automaticDirectorV2Validation?.evidence ?? [])
        return candidates
    }

    private func evidence(
        identifier: String,
        displayName: String,
        preview: ProcessingStagePreview?,
        details: [String]?,
        stage: ProcessingStageRecord?,
        parameterLifecycle: [PhotographyRecipeLifecycleSnapshot] = [],
        nilReason: String
    ) -> DiagnosticCandidateEvidence {
        let lines = details ?? []
        let plannedKeywords = ["视觉理解", "摄影问题", "审美目标", "动态参数", "声明参数", "目标=", "参数=", "局部计划", "参数生命周期"]
        let executedKeywords = [
            "renderStatus=completed",
            "区域执行",
            "执行模块",
            "技术质检",
            "输出影调实测",
            "色彩/人物保护实测",
            "失败阈值证据",
            "区域实测",
            "耗时=",
            "同定义复测",
            "有限反馈",
            "最终实际参数",
            "参数生命周期"
        ]
        let rejectedKeywords = [
            "technicalQualityStatus=failed",
            "qualityEvaluationFailed",
            "renderFailed",
            "未标记通过",
            "质检执行失败"
        ]
        let fallbackKeywords = ["降级", "fallback", "安全回退"]
        var planned = lines.filter { line in plannedKeywords.contains { line.contains($0) } }
        var executed = lines.filter { line in executedKeywords.contains { line.contains($0) } }
        var rejected = lines.filter { line in rejectedKeywords.contains { line.contains($0) } }
        let fallback = lines.filter { line in fallbackKeywords.contains { line.localizedCaseInsensitiveContains($0) } }
        var unavailable = lines.filter {
            $0.contains("indexUnavailable") || $0.contains("不可用") || $0.contains("未启用")
        }
        var states: [DiagnosticCandidateState] = []

        if !planned.isEmpty || stage != nil { states.append(.planned) }
        if preview != nil { states.append(.executed) }
        if !rejected.isEmpty {
            states.append(.rejected)
        }
        if !fallback.isEmpty { states.append(.fallback) }
        if preview == nil, unavailable.isEmpty, rejected.isEmpty {
            unavailable = [nilReason]
        }
        if !unavailable.isEmpty { states.append(.unavailable) }
        if planned.isEmpty, let stage {
            planned = [stage.detail]
        }
        if executed.isEmpty, preview != nil {
            executed = ["全分辨率诊断图片已生成：\(preview?.name ?? displayName)"]
        }
        if preview == nil, !lines.isEmpty, unavailable.isEmpty, rejected.isEmpty {
            rejected = lines
            states.append(.rejected)
        }

        let qualityLine = lines.first { $0.contains("technicalQualityStatus=") || $0.contains("质检=") }
        let targetQualityLine = lines.first { $0.contains("targetQualityStatus=") }
        let humanAestheticLine = lines.first { $0.contains("humanAestheticStatus=") || $0.contains("人工偏好=") }
        let assessmentEvidence = lines.filter {
            $0.contains("targetQualityStatus=")
                || $0.contains("humanAestheticStatus=")
                || $0.contains("不是审美结论")
                || $0.contains("有限反馈=")
                || $0.contains("[TARGET_EXPLORATION]")
        }
        return DiagnosticCandidateEvidence(
            identifier: identifier,
            displayName: displayName,
            states: Array(Set(states)).sorted { $0.rawValue < $1.rawValue },
            imageStageName: preview?.name,
            planned: planned,
            executed: executed,
            rejected: rejected,
            fallback: fallback,
            unavailable: unavailable,
            qualityStatus: qualityLine,
            targetQualityStatus: targetQualityLine ?? "notEvaluated",
            humanAestheticStatus: humanAestheticLine ?? "awaiting_blind_review",
            assessmentEvidence: assessmentEvidence,
            parameterLifecycle: parameterLifecycle,
            durationMilliseconds: stage?.durationMilliseconds
        )
    }

    /// Runs the next-generation director only for explicit diagnostic imports.
    /// Candidates are rendered sequentially at full resolution through the same
    /// Core Image path as formal B, then measured before the provisional selector
    /// is allowed to see them.
    private func evaluateAutomaticDirectorV2(
        originalData: Data,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        diagnosis: StructuredPhotographyDiagnosis,
        isDiagnosticImport: Bool
    ) -> AutomaticDirectorV2ValidationResult? {
        guard isDiagnosticImport else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        let startingMemory = Self.memoryFootprint()
        let plans = AutomaticPhotographyDirectorV2().makeCandidatePlans(
            analysis: analysis,
            problems: problems,
            diagnosis: diagnosis
        )
        var rendered: [AutomaticDirectorV2RenderedCandidate] = []
        var evidence: [DiagnosticCandidateEvidence] = []
        var details: [String] = [
            "V2 sceneUnderstanding=\(plans.first?.sceneUnderstanding.traceSummary ?? "unavailable")",
            "V2 humanAestheticStatus=pending_human_review",
            "V2 selectionStatus=provisional"
        ]

        for plan in plans {
            let candidateStart = ProcessInfo.processInfo.systemUptime
            do {
                let imageData = try renderer.renderAutomaticEdit(
                    from: originalData,
                    recipe: plan.recipe,
                    analysis: analysis,
                    adaptiveRegionalTonePlan: plan.regionalTonePlan
                )
                let execution = renderer.adaptiveRegionalExecutionDetails(
                    analysis: analysis,
                    plan: plan.regionalTonePlan
                )
                let impacts = try qualityService.measureRegionImpacts(
                    originalData: originalData,
                    editedData: imageData,
                    analysis: analysis
                )
                let quality = try qualityService.check(
                    originalData: originalData,
                    editedData: imageData,
                    sourceAnalysis: analysis,
                    expectedRegions: plan.intent.regionTargets.map(\.region),
                    regionalExecutionDetails: execution,
                    intentionalNeutralToneRegions: plan.regionalTonePlan?.intentionalNeutralToneRegions ?? []
                )
                let selectorEvidence = makeV2SelectorEvidence(
                    plan: plan,
                    quality: quality,
                    impacts: impacts
                )
                let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - candidateStart)
                let stageName = "\(plan.identifier) \(plan.intent.basis.title)"
                let preview = ProcessingStagePreview(name: stageName, imageData: imageData)
                rendered.append(AutomaticDirectorV2RenderedCandidate(
                    plan: plan,
                    preview: preview,
                    quality: quality,
                    impacts: impacts,
                    selectorEvidence: selectorEvidence,
                    durationMilliseconds: duration,
                    executionDetails: execution
                ))
                let rejected = quality.status == .failed
                    ? quality.issues.map { $0.title }
                    : []
                let states: [DiagnosticCandidateState] = rejected.isEmpty
                    ? [.planned, .executed]
                    : [.planned, .executed, .rejected]
                let lifecycle = [PhotographyRecipeLifecycleSnapshot(
                    stage: "v2FullResolutionCoreImage",
                    recipeSummary: plan.recipe.traceSummary,
                    changes: plan.lifecycle + ["executed: Core Image full resolution", "quality: \(quality.status.rawValue)"]
                )]
                let candidateEvidence = DiagnosticCandidateEvidence(
                    identifier: plan.identifier,
                    displayName: plan.displayName,
                    states: states,
                    imageStageName: stageName,
                    planned: [
                        "摄影意图=\(plan.intent.traceSummary)",
                        "动态参数=\(plan.recipe.traceSummary)",
                        "局部计划=\(plan.regionalTonePlan?.traceSummary ?? "none")",
                        "知识规则=\(plan.knowledgeRuleIDs.map(\.rawValue).joined(separator: ","))"
                    ],
                    executed: [
                        "renderStatus=completed",
                        "执行模块=\(renderer.executedModuleNames(for: plan.recipe, analysis: analysis, manualRegionalAdjustments: plan.regionalTonePlan?.adjustments ?? []).joined(separator: " -> "))",
                        "区域执行=\(execution.joined(separator: " | "))",
                        "区域实测=\(v2RegionImpactSummary(impacts))"
                    ],
                    rejected: rejected,
                    fallback: [],
                    unavailable: [],
                    qualityStatus: quality.status.rawValue,
                    targetQualityStatus: "measured_intent_alignment=\(String(format: "%.3f", selectorEvidence.intentAlignment))",
                    humanAestheticStatus: "pending_human_review",
                    assessmentEvidence: [
                        "技术安全与摄影审美分离；技术通过不代表照片更好看。",
                        "selector provisional=true"
                    ],
                    parameterLifecycle: lifecycle,
                    durationMilliseconds: duration
                )
                evidence.append(candidateEvidence)
                details.append("\(plan.identifier) renderStatus=completed quality=\(quality.status.rawValue) intent=\(plan.intent.traceSummary) recipe=\(plan.recipe.traceSummary) impacts=\(v2RegionImpactSummary(impacts))")
            } catch {
                let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - candidateStart)
                evidence.append(DiagnosticCandidateEvidence(
                    identifier: plan.identifier,
                    displayName: plan.displayName,
                    states: [.planned, .rejected],
                    imageStageName: nil,
                    planned: ["摄影意图=\(plan.intent.traceSummary)", "动态参数=\(plan.recipe.traceSummary)"],
                    executed: [],
                    rejected: ["renderFailed=\(error.localizedDescription)"],
                    fallback: [],
                    unavailable: [],
                    qualityStatus: "render_failed",
                    targetQualityStatus: "not_measured",
                    humanAestheticStatus: "not_evaluable",
                    assessmentEvidence: ["渲染失败候选不得参与自动选择。"],
                    parameterLifecycle: [],
                    durationMilliseconds: duration
                ))
                details.append("\(plan.identifier) renderFailed=\(error.localizedDescription)")
            }
        }

        let exploration = evaluateAutomaticDirectorV2Exploration(
            rendered: rendered,
            analysis: analysis
        )
        details.append(exploration.detailLine)
        let selection = AestheticCandidateSelectorV2().select(
            candidates: rendered.map(\.selectorEvidence)
        )
        var previews = rendered.map(\.preview)
        if let identifier = selection.selectedIdentifier,
           let selected = rendered.first(where: { $0.plan.identifier == identifier }) {
            let autoStageName = "V2-AUTO 暂定自动选择（\(identifier)）"
            previews.append(ProcessingStagePreview(
                name: autoStageName,
                imageData: selected.preview.imageData
            ))
            evidence.append(DiagnosticCandidateEvidence(
                identifier: "V2-AUTO",
                displayName: "V2 自动选择结果",
                states: [.planned, .executed],
                imageStageName: autoStageName,
                planned: ["eligible=\(selection.eligibleIdentifiers.joined(separator: ","))"],
                executed: ["selected=\(identifier)", "selectionBasis=provisional_engineering_proxy"],
                rejected: [],
                fallback: [],
                unavailable: [],
                qualityStatus: selected.quality.status.rawValue,
                targetQualityStatus: "candidateExploration=\(exploration.status.rawValue)",
                humanAestheticStatus: exploration.status == .invalidInsufficientRenderedDifference
                    ? "candidate_generation_failed"
                    : "pending_human_review",
                assessmentEvidence: [selection.reason, exploration.detailLine],
                parameterLifecycle: [],
                durationMilliseconds: nil
            ))
        } else {
            evidence.append(DiagnosticCandidateEvidence(
                identifier: "V2-AUTO",
                displayName: "V2 自动选择结果",
                states: [.rejected],
                imageStageName: nil,
                planned: ["eligible=\(selection.eligibleIdentifiers.joined(separator: ","))"],
                executed: [],
                rejected: [selection.reason],
                fallback: [],
                unavailable: [],
                qualityStatus: "no_eligible_candidate",
                targetQualityStatus: "selection_not_run",
                humanAestheticStatus: "not_evaluable",
                assessmentEvidence: [selection.reason],
                parameterLifecycle: [],
                durationMilliseconds: nil
            ))
        }
        details.append("V2 AUTO selected=\(selection.selectedIdentifier ?? "none") provisional=\(selection.provisional) exploration=\(exploration.status.rawValue) reason=\(selection.reason)")
        let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
        let finishingMemory = Self.memoryFootprint()
        let memoryEvidence = Self.memorySummary(start: startingMemory, end: finishingMemory)
        details.append("V2 memoryEvidence=\(memoryEvidence)")
        return AutomaticDirectorV2ValidationResult(
            previews: previews,
            evidence: evidence,
            details: details,
            stage: ProcessingStageRecord(
                name: "Automatic Photography Director V2",
                durationMilliseconds: duration,
                executed: !rendered.isEmpty,
                detail: "\(rendered.count)/\(plans.count) 个全分辨率候选；AUTO=\(selection.selectedIdentifier ?? "none")；exploration=\(exploration.status.rawValue)；provisional=true；\(memoryEvidence)"
            )
        )
    }

    /// PT-V2-LOOK-001: intent and parameter differences are not accepted as
    /// candidate diversity. Only the same-source full-resolution Core Image
    /// outputs can establish that the three V2 intentions produced materially
    /// different photographs.
    private func evaluateAutomaticDirectorV2Exploration(
        rendered: [AutomaticDirectorV2RenderedCandidate],
        analysis: PhotoAnalysis
    ) -> PhotographyTargetExplorationAssessment {
        let expected = ["V2-1", "V2-2", "V2-3"]
        var differences: [PhotographyCandidatePairDifference] = []
        let byIdentifier = Dictionary(uniqueKeysWithValues: rendered.map {
            ($0.plan.identifier, $0.preview.imageData)
        })
        guard expected.allSatisfy({ byIdentifier[$0] != nil }) else {
            return PhotographyTargetExplorationValidator().assess(
                expectedIdentifiers: expected,
                pairDifferences: differences,
                minimumDistinctPairCount: 3,
                requiredDistinctPairs: []
            )
        }
        for firstIndex in 0..<(expected.count - 1) {
            for secondIndex in (firstIndex + 1)..<expected.count {
                let firstIdentifier = expected[firstIndex]
                let secondIdentifier = expected[secondIndex]
                guard let firstData = byIdentifier[firstIdentifier],
                      let secondData = byIdentifier[secondIdentifier]
                else { continue }
                do {
                    let impact = try qualityService.compareCandidateOutputs(
                        firstData: firstData,
                        secondData: secondData
                    )
                    let regional = try qualityService.measureRegionImpacts(
                        originalData: firstData,
                        editedData: secondData,
                        analysis: analysis
                    )
                    differences.append(PhotographyCandidatePairDifference(
                        firstIdentifier: firstIdentifier,
                        secondIdentifier: secondIdentifier,
                        rgbMeanAbsoluteDifference: impact.normalizedMeanAbsoluteRGBDifference,
                        changedPixelRatio: impact.changedPixelRatio,
                        maximumRegionalLuminanceDifference: regional.map { abs($0.luminanceDelta) }.max() ?? 0,
                        maximumRegionalColorDifference: regional.map(\.colorDelta).max() ?? 0
                    ))
                } catch {
                    AppLogger.imageEngine.error(
                        "V2 真实像素差异测量失败 \(firstIdentifier)/\(secondIdentifier)：\(error.localizedDescription)"
                    )
                }
            }
        }
        return PhotographyTargetExplorationValidator().assess(
            expectedIdentifiers: expected,
            pairDifferences: differences,
            minimumDistinctPairCount: 3,
            requiredDistinctPairs: []
        )
    }

    private func makeV2SelectorEvidence(
        plan: PhotographyCandidatePlanV2,
        quality: QualityCheckResult,
        impacts: [PhotographyRegionImpact]
    ) -> PhotographyRenderedCandidateEvidenceV2 {
        let targetErrors = plan.intent.regionTargets.compactMap { target -> Float? in
            guard let impact = impacts.first(where: { $0.region == target.region }) else { return nil }
            let rendered = target.sourceLuminance + impact.luminanceDelta
            return abs(rendered - target.targetLuminance)
        }
        let meanError = targetErrors.isEmpty ? 0.12 : targetErrors.reduce(0, +) / Float(targetErrors.count)
        let intentAlignment = (1 - meanError / 0.18).clamped(to: 0...1)
        let subjectImpact = impacts.first { $0.region == .subject || $0.region == .person }
        let environmentImpacts = impacts.filter { [.ground, .vegetation, .architecture, .sky].contains($0.region) }
        let environmentMean = environmentImpacts.isEmpty
            ? 0
            : environmentImpacts.map(\.luminanceDelta).reduce(0, +) / Float(environmentImpacts.count)
        let separation = subjectImpact.map {
            (0.62 + min(0.28, abs($0.luminanceDelta - environmentMean) * 2.4)).clamped(to: 0...1)
        } ?? (0.58 + min(0.24, environmentImpacts.map { abs($0.luminanceDelta) }.max() ?? 0) * 1.8)
        let clippingIssues: Set<QualityIssue> = [.clippedHighlights, .crushedShadows, .expandedPureWhite, .abnormalBlackCoverage]
        let artifactIssues: Set<QualityIssue> = [.localMaskBoundaryArtifact, .overprocessedDetail, .amplifiedNoise]
        let clippingPenalty: Float = Set(quality.issues).isDisjoint(with: clippingIssues) ? 0 : 1
        let artifactPenalty: Float = Set(quality.issues).isDisjoint(with: artifactIssues) ? 0 : 1
        let technical: PhotographyTechnicalStatusV2
        switch quality.status {
        case .passed: technical = .passed
        case .warning: technical = .warning
        case .failed: technical = .rejected
        }
        return PhotographyRenderedCandidateEvidenceV2(
            identifier: plan.identifier,
            technicalStatus: technical,
            intentAlignment: intentAlignment,
            subjectBackgroundSeparation: separation,
            atmospherePreservation: (1 - clippingPenalty * 0.35).clamped(to: 0...1),
            // Retained for the V2 evidence schema; it is not a source-colour
            // similarity score and does not constrain photographic rendering.
            neutralProtection: 1,
            clippingPenalty: clippingPenalty,
            artifactPenalty: artifactPenalty
        )
    }

    private func v2RegionImpactSummary(_ impacts: [PhotographyRegionImpact]) -> String {
        impacts.map {
            String(
                format: "%@{coverage=%.3f,luma=%+.4f,color=%.4f,contrast=%+.4f,changed=%.3f,detail=%.3f}",
                $0.region.rawValue,
                $0.maskCoverage,
                $0.luminanceDelta,
                $0.colorDelta,
                $0.contrastDelta,
                $0.changedPixelRatio,
                $0.detailEnergyRatio
            )
        }.joined(separator: " | ")
    }

    private func evaluateReferenceCandidate(
        originalData: Data,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        isDiagnosticImport: Bool
    ) -> ReferenceValidationCandidateResult? {
        guard configuration.referenceValidation.isEnabled(
            isDiagnosticImport: isDiagnosticImport
        ) else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        guard let referenceMatcher else {
            return ReferenceValidationCandidateResult(
                preview: nil,
                details: [
                    "状态=indexUnavailable",
                    "原因=App 包内没有可解码的许可过滤参考特征索引；B 仍由原逐图求解器生成",
                    "未执行 Core Image 候选 C"
                ],
                stage: ProcessingStageRecord(
                    name: "摄影参考验证候选 C",
                    durationMilliseconds: Self.milliseconds(ProcessInfo.processInfo.systemUptime - start),
                    executed: false,
                    detail: "参考索引不可用；安全降级到 B，不伪装成参考驱动结果"
                )
            )
        }

        let match = referenceMatcher.match(
            analysis: analysis,
            maximumResults: configuration.referenceValidation.maximumMatches
        )
        let profile = PhotographyReferenceTargetGenerator().makeProfile(
            analysis: analysis,
            problems: problems,
            matchResult: match
        )
        let matchTrace = match.matches.map { item in
            "\(item.record.id){相似=\(String(format: "%.1f", item.similarity * 100))%；度量=\(String(format: "%.1f", item.metricSimilarity * 100))%；语义=\(String(format: "%.1f", item.semanticSimilarity * 100))%；许可=\(item.record.license.name)；依据=[\(item.reasons.joined(separator: "；"))]；不可迁移=[\(item.nonTransferableFeatures.joined(separator: ","))]}"
        }.joined(separator: " | ")
        guard profile.referenceApplied else {
            let reason = match.fallbackReason ?? "参考适用性门控未通过"
            AppLogger.imageEngine.info(
                "摄影参考验证降级：status=\(match.status.rawValue, privacy: .public) confidence=\(match.confidence) reason=\(reason, privacy: .public)"
            )
            return ReferenceValidationCandidateResult(
                preview: nil,
                details: [
                    "状态=\(match.status.rawValue)",
                    "置信度=\(String(format: "%.1f", match.confidence * 100))%",
                    "匹配=\(matchTrace.isEmpty ? "无" : matchTrace)",
                    "降级=\(reason)",
                    "候选 C 未渲染；B 保持原逐图测量结果"
                ],
                stage: ProcessingStageRecord(
                    name: "摄影参考验证候选 C",
                    durationMilliseconds: Self.milliseconds(ProcessInfo.processInfo.systemUptime - start),
                    executed: false,
                    detail: "适用性不足，安全降级；\(reason)"
                )
            )
        }

        do {
            let referenceDecision = photographyDirector.direct(
                analysis: analysis,
                problems: problems,
                targetProfile: profile
            )
            let candidateData = try renderer.renderAutomaticEdit(
                from: originalData,
                recipe: referenceDecision.recipe,
                analysis: analysis
            )
            let regionalExecution = renderer.regionalExecutionDetails(
                for: referenceDecision.recipe,
                analysis: analysis
            )
            let quality = try qualityService.check(
                originalData: originalData,
                editedData: candidateData,
                sourceAnalysis: analysis,
                expectedRegions: referenceDecision.treatmentPlan.regionalTreatments.map(\.region),
                regionalExecutionDetails: regionalExecution
            )
            let regionImpacts = try qualityService.measureRegionImpacts(
                originalData: originalData,
                editedData: candidateData,
                analysis: analysis
            )
            let targetAttainment = AdaptiveTargetAttainmentScorer().score(
                target: referenceDecision.adaptiveTarget,
                source: analysis,
                edited: quality.measuredAnalysis
            )
            let aestheticProxy = PhotographyAestheticProgressScorer().score(
                source: analysis,
                regionImpacts: regionImpacts
            )
            let parameters = referenceDecision.parameterEvidence.map { evidence in
                "\(evidence.key.rawValue)=\(String(format: "%.4f", evidence.actualValue)){rules=\(evidence.knowledgeRuleIDs.map(\.rawValue).joined(separator: ","));status=\(evidence.decisionStatus.rawValue)}"
            }.joined(separator: ",")
            let localPlan = referenceDecision.treatmentPlan.regionalTreatments.map { item in
                "\(item.region.rawValue){confidence=\(String(format: "%.2f", item.confidence));\(item.parameters)}"
            }.joined(separator: " | ")
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            let details = [
                "状态=matchedForValidation；仅诊断导入启用，不替换正式 B",
                "置信度=\(String(format: "%.1f", match.confidence * 100))%；参考影响=\(String(format: "%.1f", profile.referenceInfluence * 100))%",
                "匹配依据=\(matchTrace)",
                "结构化视觉理解=\(analysis.visualSceneUnderstanding.traceSummary)",
                "摄影审美规划=\(referenceDecision.aestheticPlan?.traceSummary ?? "未生成；保持原逐图测量目标")",
                "目标=\(profile.resolvedTarget.summaryText)；依据=\(profile.rationale.joined(separator: " "))",
                "保护=\(profile.preservedProperties.joined(separator: ","))",
                "参数=\(parameters)",
                "局部计划=\(localPlan.isEmpty ? "无可靠局部区域" : localPlan)",
                "区域执行=\(regionalExecution.joined(separator: " | "))",
                "候选 C 质检=\(quality.status.rawValue)；问题=[\(quality.issues.map(\.rawValue).joined(separator: ","))]；RGB_MAE=\(String(format: "%.4f", quality.processingImpact.normalizedMeanAbsoluteRGBDifference))；肤色偏移=\(String(format: "%.4f", quality.colorIntegrity.skinColorDifference))；中性色染色=\(String(format: "%.4f", quality.colorIntegrity.neutralChromaIncrease))",
                "摄影目标代理（不是审美结论）=逐图目标达成 \(String(format: "%.1f", targetAttainment * 100))%；主体关系 \(String(format: "%.1f", aestheticProxy.subjectPriority * 100))%；区域协调 \(String(format: "%.1f", aestheticProxy.regionalHarmony * 100))%；最终好看与否仍需盲测",
                "耗时=\(duration)ms；iPhone 视觉审美=尚未人工验收"
            ]
            AppLogger.imageEngine.info(
                "摄影参考验证候选 C 完成：\(details.joined(separator: "；"), privacy: .public)"
            )
            return ReferenceValidationCandidateResult(
                preview: ProcessingStagePreview(
                    name: "C 摄影参考校准候选（\(quality.status.rawValue)）",
                    imageData: candidateData
                ),
                details: details,
                stage: ProcessingStageRecord(
                    name: "摄影参考验证候选 C",
                    durationMilliseconds: duration,
                    executed: true,
                    detail: "Core Image 已渲染 · \(match.matches.count) 条参考 · 质检 \(quality.status.rawValue) · 未替换 B"
                )
            )
        } catch {
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            AppLogger.imageEngine.error(
                "摄影参考验证候选 C 失败，正式 B 不受影响：\(error.localizedDescription, privacy: .public)"
            )
            return ReferenceValidationCandidateResult(
                preview: nil,
                details: [
                    "状态=renderFailed",
                    "匹配=\(matchTrace)",
                    "错误=\(error.localizedDescription)",
                    "B 保持当前正式算法结果；未把失败伪装成 C"
                ],
                stage: ProcessingStageRecord(
                    name: "摄影参考验证候选 C",
                    durationMilliseconds: duration,
                    executed: false,
                    detail: "渲染或质检失败：\(error.localizedDescription)"
                )
            )
        }
    }

    /// D is a reference-free, measured aesthetic-planning candidate. It shares
    /// the analyzer, problem detector, adaptive solver and full-resolution Core
    /// Image renderer with B, but remains isolated to diagnostic imports.
    private func evaluateMeasuredAestheticCandidate(
        originalData: Data,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        isDiagnosticImport: Bool
    ) -> IsolatedDiagnosticCandidateResult? {
        guard isDiagnosticImport,
              configuration.diagnosticValidation.measuredAestheticCandidateEnabled
        else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        var phase = "planning"
        var renderedData: Data?
        do {
            let decision = photographyDirector.direct(
                analysis: analysis,
                problems: problems,
                structuredDiagnosis: problemDetector.structuredDiagnosis(
                    in: analysis,
                    report: problems
                ),
                enableMeasuredAestheticPlanning: true
            )
            phase = "rendering"
            let initialData = try renderer.renderAutomaticEdit(
                from: originalData,
                recipe: decision.recipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
            )
            renderedData = initialData
            phase = "qualityEvaluation"
            let initialRegionalExecution = renderer.regionalExecutionDetails(
                for: decision.recipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
            ) + renderer.adaptiveRegionalExecutionDetails(
                analysis: analysis,
                plan: decision.adaptiveRegionalTonePlan
            )
            let initialQuality = try qualityService.check(
                originalData: originalData,
                editedData: initialData,
                sourceAnalysis: analysis,
                expectedRegions: decision.treatmentPlan.regionalTreatments.map(\.region),
                regionalExecutionDetails: initialRegionalExecution,
                intentionalNeutralToneRegions: decision.adaptiveRegionalTonePlan?.intentionalNeutralToneRegions ?? []
            )
            let initialImpacts = try qualityService.measureRegionImpacts(
                originalData: originalData,
                editedData: initialData,
                analysis: analysis
            )
            let initialAttainment = AdaptiveTargetAttainmentScorer().score(
                target: decision.adaptiveTarget,
                source: analysis,
                edited: initialQuality.measuredAnalysis
            )
            var selectedData = initialData
            var selectedRecipe = decision.recipe
            var selectedRegionalPlan = decision.adaptiveRegionalTonePlan
            var selectedQuality = initialQuality
            var selectedImpacts = initialImpacts
            var selectedAttainment = initialAttainment
            var selectedRegionalAttainment = regionalPlanExecutionScore(
                plan: decision.adaptiveRegionalTonePlan,
                impacts: initialImpacts
            )
            var selectedIteration = 0
            var feedbackTrace = "未触发：首轮渲染已在目标容差内或无可安全修正残差"

            let feedbackRecipe = measuredAestheticFeedbackRecipe(
                from: decision.recipe,
                target: decision.adaptiveTarget,
                plan: decision.aestheticPlan,
                rendered: initialQuality.measuredAnalysis,
                regionImpacts: initialImpacts
            )
            let feedbackRegionalPlan = AdaptiveRegionalToneFeedbackSolver().makeFeedback(
                plan: decision.adaptiveRegionalTonePlan,
                impacts: initialImpacts,
                risks: AdaptiveRegionalToneFeedbackRisks(
                    maskBoundaryArtifact: initialQuality.issues.contains(.localMaskBoundaryArtifact),
                    neutralIntegrityLoss: false,
                    shadowDetailLoss: initialQuality.issues.contains(.crushedShadows)
                        || initialQuality.issues.contains(.abnormalBlackCoverage)
                        || initialQuality.issues.contains(.tooHarsh)
                )
            )
            if feedbackRecipe != nil || feedbackRegionalPlan != nil {
                phase = "feedbackRendering"
                do {
                    let resolvedFeedbackRecipe = feedbackRecipe ?? decision.recipe
                    let resolvedFeedbackPlan = feedbackRegionalPlan ?? decision.adaptiveRegionalTonePlan
                    let feedbackData = try renderer.renderAutomaticEdit(
                        from: originalData,
                        recipe: resolvedFeedbackRecipe,
                        analysis: analysis,
                        adaptiveRegionalTonePlan: resolvedFeedbackPlan
                    )
                    let feedbackRegionalExecution = renderer.regionalExecutionDetails(
                        for: resolvedFeedbackRecipe,
                        analysis: analysis,
                        adaptiveRegionalTonePlan: resolvedFeedbackPlan
                    ) + renderer.adaptiveRegionalExecutionDetails(
                        analysis: analysis,
                        plan: resolvedFeedbackPlan
                    )
                    let feedbackQuality = try qualityService.check(
                        originalData: originalData,
                        editedData: feedbackData,
                        sourceAnalysis: analysis,
                        expectedRegions: decision.treatmentPlan.regionalTreatments.map(\.region),
                        regionalExecutionDetails: feedbackRegionalExecution,
                        intentionalNeutralToneRegions: resolvedFeedbackPlan?.intentionalNeutralToneRegions ?? []
                    )
                    let feedbackImpacts = try qualityService.measureRegionImpacts(
                        originalData: originalData,
                        editedData: feedbackData,
                        analysis: analysis
                    )
                    let feedbackAttainment = AdaptiveTargetAttainmentScorer().score(
                        target: decision.adaptiveTarget,
                        source: analysis,
                        edited: feedbackQuality.measuredAnalysis
                    )
                    let feedbackRegionalAttainment = regionalPlanExecutionScore(
                        plan: resolvedFeedbackPlan,
                        impacts: feedbackImpacts
                    )
                    if shouldSelectMeasuredAestheticFeedback(
                        initialQuality: initialQuality,
                        initialAttainment: initialAttainment,
                        initialRegionalAttainment: selectedRegionalAttainment,
                        feedbackQuality: feedbackQuality,
                        feedbackAttainment: feedbackAttainment,
                        feedbackRegionalAttainment: feedbackRegionalAttainment
                    ) {
                        selectedData = feedbackData
                        selectedRecipe = resolvedFeedbackRecipe
                        selectedRegionalPlan = resolvedFeedbackPlan
                        selectedQuality = feedbackQuality
                        selectedImpacts = feedbackImpacts
                        selectedAttainment = feedbackAttainment
                        selectedRegionalAttainment = feedbackRegionalAttainment
                        selectedIteration = 1
                        renderedData = feedbackData
                        feedbackTrace = String(
                            format: "采用一次有限反馈：全局目标 %.1f%%→%.1f%%，区域执行 %.1f%%→%.1f%%，质检 %@→%@",
                            initialAttainment * 100,
                            feedbackAttainment * 100,
                            regionalPlanExecutionScore(plan: decision.adaptiveRegionalTonePlan, impacts: initialImpacts) * 100,
                            feedbackRegionalAttainment * 100,
                            initialQuality.status.rawValue,
                            feedbackQuality.status.rawValue
                        )
                    } else {
                        feedbackTrace = String(
                            format: "拒绝反馈候选：全局目标 %.1f%%→%.1f%%，区域执行 %.1f%%→%.1f%%，质检 %@→%@；保留首轮真实渲染",
                            initialAttainment * 100,
                            feedbackAttainment * 100,
                            regionalPlanExecutionScore(plan: decision.adaptiveRegionalTonePlan, impacts: initialImpacts) * 100,
                            feedbackRegionalAttainment * 100,
                            initialQuality.status.rawValue,
                            feedbackQuality.status.rawValue
                        )
                    }
                } catch {
                    feedbackTrace = "反馈渲染/复测失败，保留已完成首轮结果：\(error.localizedDescription)"
                }
            }
            phase = "completed"
            let adaptiveRegionalExecution = renderer.adaptiveRegionalExecutionDetails(
                analysis: analysis,
                plan: selectedRegionalPlan
            )
            let regionalExecution = renderer.regionalExecutionDetails(
                for: selectedRecipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: selectedRegionalPlan
            ) + adaptiveRegionalExecution
            let relationshipDiagnosis = problemDetector.structuredDiagnosis(
                in: analysis,
                report: problems
            ).evidence.first { $0.identifier == "VISUAL-RELATION-GROUND-VEGETATION" }
            let relationshipEligible = relationshipDiagnosis?.executionStatus == .executable
            let plannedRegions = Set((selectedRegionalPlan?.adjustments ?? []).map(\.region))
            let relationshipPlanned = plannedRegions.contains(.ground) && plannedRegions.contains(.vegetation)
            let groundExecuted = adaptiveRegionalExecution.contains { $0.contains("地面/道路：已执行") }
            let vegetationExecuted = adaptiveRegionalExecution.contains { $0.contains("植被：已执行") }
            let relationshipExecuted = groundExecuted && vegetationExecuted
            let relationshipRejected = relationshipEligible && (!relationshipPlanned || !relationshipExecuted)
            let aestheticProxy = PhotographyAestheticProgressScorer().score(
                source: analysis,
                regionImpacts: selectedImpacts
            )
            let parameters = decision.parameterEvidence.map { evidence in
                var executedEvidence = evidence.refreshingActualValue(from: selectedRecipe)
                if selectedIteration > 0 {
                    executedEvidence = executedEvidence.appendingKnowledgeRules([.renderMeasureFeedback])
                }
                return "\(executedEvidence.key.rawValue)=\(String(format: "%.4f", executedEvidence.actualValue)){input=\(executedEvidence.inputEvidence);target=\(executedEvidence.target);rules=\(executedEvidence.knowledgeRuleIDs.map(\.rawValue).joined(separator: ","));status=\(executedEvidence.decisionStatus.rawValue)}"
            }.joined(separator: ";")
            let lifecycle = decision.recipeLifecycle.map { snapshot in
                "\(snapshot.stage){changes=[\(snapshot.changes.joined(separator: ","))];recipe=\(snapshot.recipeSummary)}"
            }.joined(separator: " -> ")
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            let passedTechnicalQuality = selectedQuality.status != .failed
            let details = [
                "[D] 状态=measuredAestheticDiagnostic；不读取摄影参考，不替换 B",
                "[D] renderStatus=completed；technicalQualityStatus=\(selectedQuality.status.rawValue)；eligibleToReplaceB=false",
                "[D] targetQualityStatus=uncertain_single_hypothesis；目标达成率只衡量当前目标，不证明目标具有摄影审美价值",
                "[D] humanAestheticStatus=awaiting_blind_review",
                "[D] 视觉理解=\(analysis.visualSceneUnderstanding.traceSummary)",
                "[D] 摄影问题=\(problems.problems.map { $0.kind.rawValue }.joined(separator: ","))",
                "[D] 结构化诊断生命周期=\(relationshipDiagnosis?.identifier ?? "unavailable"){eligible=\(relationshipEligible);planned=\(relationshipPlanned);executed=\(relationshipExecuted);rejected=\(relationshipRejected)}；executable 仅表示 eligible，不代表已执行",
                "[D] 审美目标=\(decision.aestheticPlan?.traceSummary ?? "未生成")",
                "[D] 增强区域影调=\(selectedRegionalPlan?.traceSummary ?? "未生成（无可靠蒙版或无需调整）")；rules=PT-AESTHETIC-007,PT-AESTHETIC-008,PT-QA-003",
                "[D] 动态参数=\(parameters)",
                "[D] 参数生命周期=\(lifecycle)；rules=PT-QA-004",
                "[D] 最终实际参数=\(selectedRecipe.traceSummary)",
                String(format: "[D] 同定义复测=源亮度 %.4f/反差 %.4f/饱和 %.4f；首轮 %.4f/%.4f/%.4f；最终 %.4f/%.4f/%.4f；反馈次数=%d",
                       analysis.averageLuminance, analysis.contrastRange, analysis.averageSaturation,
                       initialQuality.measuredAnalysis.averageLuminance, initialQuality.measuredAnalysis.contrastRange, initialQuality.measuredAnalysis.averageSaturation,
                       selectedQuality.measuredAnalysis.averageLuminance, selectedQuality.measuredAnalysis.contrastRange, selectedQuality.measuredAnalysis.averageSaturation,
                       selectedIteration),
                "[D] 有限反馈=\(feedbackTrace)",
                "[D] 区域执行=\(regionalExecution.joined(separator: " | "))",
                "[D] 技术质检=\(selectedQuality.status.rawValue)；问题=[\(selectedQuality.issues.map(\.rawValue).joined(separator: ","))]；全局目标达成=\(String(format: "%.1f", selectedAttainment * 100))%；区域执行达成=\(String(format: "%.1f", selectedRegionalAttainment * 100))%；主体代理=\(String(format: "%.1f", aestheticProxy.subjectPriority * 100))%；协调代理=\(String(format: "%.1f", aestheticProxy.regionalHarmony * 100))%；不是审美结论",
                "[D] 耗时=\(duration)ms；人工偏好=待评价"
            ]
            var executedLifecycle = decision.recipeLifecycle
            executedLifecycle.append(PhotographyRecipeLifecycleSnapshot(
                stage: selectedIteration > 0 ? "feedbackRenderedSelection" : "initialRenderedSelection",
                recipeSummary: selectedRecipe.traceSummary,
                changes: selectedRecipe.lifecycleChanges(from: decision.recipe)
            ))
            return IsolatedDiagnosticCandidateResult(
                preview: ProcessingStagePreview(
                    name: "D 新版逐图自动后期（\(selectedQuality.status.rawValue)）",
                    imageData: selectedData
                ),
                details: details,
                stage: ProcessingStageRecord(
                    name: "D 新版逐图自动后期",
                    durationMilliseconds: duration,
                    executed: true,
                    detail: "渲染完成 · 技术质检 \(passedTechnicalQuality ? "通过/警告" : "失败")（\(selectedQuality.status.rawValue)）· 仅诊断 · 未替换 B"
                ),
                parameterLifecycle: executedLifecycle
            )
        } catch {
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            if let renderedData {
                AppLogger.imageEngine.error(
                    "D 新版逐图候选已渲染但质检执行失败，B 不受影响：\(error.localizedDescription, privacy: .public)"
                )
                return IsolatedDiagnosticCandidateResult(
                    preview: ProcessingStagePreview(
                        name: "D 新版逐图自动后期（质检执行失败）",
                        imageData: renderedData
                    ),
                    details: [
                        "[D] 状态=qualityEvaluationFailed",
                        "[D] renderStatus=completed；technicalQualityStatus=notCompleted；eligibleToReplaceB=false",
                        "[D] 错误=\(error.localizedDescription)",
                        "[D] 保留真实渲染结果仅供诊断；未标记通过；B 不受影响"
                    ],
                    stage: ProcessingStageRecord(
                        name: "D 新版逐图自动后期",
                        durationMilliseconds: duration,
                        executed: true,
                        detail: "全分辨率渲染完成；技术质检执行失败：\(error.localizedDescription)"
                    )
                )
            }
            AppLogger.imageEngine.error(
                "D 新版逐图候选失败，B 不受影响：\(error.localizedDescription, privacy: .public)"
            )
            return IsolatedDiagnosticCandidateResult(
                preview: nil,
                details: [
                    "[D] 状态=\(phase)Failed",
                    "[D] renderStatus=notCompleted；technicalQualityStatus=notRun；eligibleToReplaceB=false",
                    "[D] 错误=\(error.localizedDescription)",
                    "[D] 未把失败结果冒充成片；B 不受影响"
                ],
                stage: ProcessingStageRecord(
                    name: "D 新版逐图自动后期",
                    durationMilliseconds: duration,
                    executed: false,
                    detail: "失败：\(error.localizedDescription)"
                )
            )
        }
    }

    /// PT-AESTHETIC-010: validates the actual full-resolution Core Image
    /// outputs. Parameter plans and target names are intentionally ignored.
    private func evaluateTargetExploration(
        measuredCandidate: IsolatedDiagnosticCandidateResult?,
        experiments: [AestheticExperimentCandidateResult],
        analysis: PhotoAnalysis
    ) -> PhotographyTargetExplorationAssessment {
        var images: [(String, Data)] = []
        if let data = measuredCandidate?.preview?.imageData {
            images.append(("D", data))
        }
        for experiment in experiments {
            if let data = experiment.result.preview?.imageData {
                images.append((experiment.identifier, data))
            }
        }
        var differences: [PhotographyCandidatePairDifference] = []
        guard images.count == 3 else {
            return PhotographyTargetExplorationValidator().assess(
                expectedIdentifiers: ["D", "E1", "E2"],
                pairDifferences: differences
            )
        }
        for firstIndex in 0..<(images.count - 1) {
            for secondIndex in (firstIndex + 1)..<images.count {
                let first = images[firstIndex]
                let second = images[secondIndex]
                do {
                    let impact = try qualityService.compareCandidateOutputs(
                        firstData: first.1,
                        secondData: second.1
                    )
                    let regional = try qualityService.measureRegionImpacts(
                        originalData: first.1,
                        editedData: second.1,
                        analysis: analysis
                    )
                    differences.append(PhotographyCandidatePairDifference(
                        firstIdentifier: first.0,
                        secondIdentifier: second.0,
                        rgbMeanAbsoluteDifference: impact.normalizedMeanAbsoluteRGBDifference,
                        changedPixelRatio: impact.changedPixelRatio,
                        maximumRegionalLuminanceDifference: regional.map { abs($0.luminanceDelta) }.max() ?? 0,
                        maximumRegionalColorDifference: regional.map(\.colorDelta).max() ?? 0
                    ))
                } catch {
                    AppLogger.imageEngine.error(
                        "摄影目标真实像素差异测量失败 \(first.0)/\(second.0)：\(error.localizedDescription)"
                    )
                }
            }
        }
        return PhotographyTargetExplorationValidator().assess(
            expectedIdentifiers: ["D", "E1", "E2"],
            pairDifferences: differences
        )
    }

    /// PT-AESTHETIC-005/006: E1 and E2 are independently solved target
    /// hypotheses for the same source. They are rendered sequentially only for
    /// diagnostic imports and are never ranked as an automatic aesthetic winner.
    private func evaluateAestheticTargetExperiments(
        originalData: Data,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        isDiagnosticImport: Bool
    ) -> [AestheticExperimentCandidateResult] {
        guard isDiagnosticImport,
              configuration.diagnosticValidation.measuredAestheticCandidateEnabled
        else { return [] }

        return AestheticTargetHypothesisGenerator()
            .makeHypotheses(analysis: analysis, problems: problems)
            .map { hypothesis in
                autoreleasepool {
                    evaluateAestheticTargetExperiment(
                        hypothesis,
                        originalData: originalData,
                        analysis: analysis,
                        problems: problems
                    )
                }
            }
    }

    private func evaluateAestheticTargetExperiment(
        _ hypothesis: AestheticTargetHypothesis,
        originalData: Data,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> AestheticExperimentCandidateResult {
        let identifier = hypothesis.kind == .spatialEmphasis ? "E1" : "E2"
        let start = ProcessInfo.processInfo.systemUptime
        var renderedData: Data?
        do {
            let decision = photographyDirector.direct(
                analysis: analysis,
                problems: problems,
                targetProfile: hypothesis.profile,
                enableMeasuredAestheticPlanning: true
            )
            let initialData = try renderer.renderAutomaticEdit(
                from: originalData,
                recipe: decision.recipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
            )
            renderedData = initialData
            let initialRegionalExecution = renderer.regionalExecutionDetails(
                for: decision.recipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
            ) + renderer.adaptiveRegionalExecutionDetails(
                analysis: analysis,
                plan: decision.adaptiveRegionalTonePlan
            )
            let initialQuality = try qualityService.check(
                originalData: originalData,
                editedData: initialData,
                sourceAnalysis: analysis,
                expectedRegions: decision.treatmentPlan.regionalTreatments.map(\.region),
                regionalExecutionDetails: initialRegionalExecution,
                intentionalNeutralToneRegions: decision.adaptiveRegionalTonePlan?.intentionalNeutralToneRegions ?? []
            )
            let initialImpacts = try qualityService.measureRegionImpacts(
                originalData: originalData,
                editedData: initialData,
                analysis: analysis
            )
            let initialAttainment = AdaptiveTargetAttainmentScorer().score(
                target: decision.adaptiveTarget,
                source: analysis,
                edited: initialQuality.measuredAnalysis
            )

            var selectedData = initialData
            var selectedRecipe = decision.recipe
            var selectedQuality = initialQuality
            var selectedImpacts = initialImpacts
            var selectedAttainment = initialAttainment
            var feedbackStatus = "notGenerated"
            if let feedbackRecipe = measuredAestheticFeedbackRecipe(
                from: decision.recipe,
                target: decision.adaptiveTarget,
                plan: decision.aestheticPlan,
                rendered: initialQuality.measuredAnalysis,
                regionImpacts: initialImpacts
            ) {
                do {
                    let feedbackData = try renderer.renderAutomaticEdit(
                        from: originalData,
                        recipe: feedbackRecipe,
                        analysis: analysis,
                        adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
                    )
                    let feedbackExecution = renderer.regionalExecutionDetails(
                        for: feedbackRecipe,
                        analysis: analysis,
                        adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
                    ) + renderer.adaptiveRegionalExecutionDetails(
                        analysis: analysis,
                        plan: decision.adaptiveRegionalTonePlan
                    )
                    let feedbackQuality = try qualityService.check(
                        originalData: originalData,
                        editedData: feedbackData,
                        sourceAnalysis: analysis,
                        expectedRegions: decision.treatmentPlan.regionalTreatments.map(\.region),
                        regionalExecutionDetails: feedbackExecution,
                        intentionalNeutralToneRegions: decision.adaptiveRegionalTonePlan?.intentionalNeutralToneRegions ?? []
                    )
                    let feedbackImpacts = try qualityService.measureRegionImpacts(
                        originalData: originalData,
                        editedData: feedbackData,
                        analysis: analysis
                    )
                    let feedbackAttainment = AdaptiveTargetAttainmentScorer().score(
                        target: decision.adaptiveTarget,
                        source: analysis,
                        edited: feedbackQuality.measuredAnalysis
                    )
                    if shouldSelectMeasuredAestheticFeedback(
                        initialQuality: initialQuality,
                        initialAttainment: initialAttainment,
                        initialRegionalAttainment: regionalPlanExecutionScore(
                            plan: decision.adaptiveRegionalTonePlan,
                            impacts: initialImpacts
                        ),
                        feedbackQuality: feedbackQuality,
                        feedbackAttainment: feedbackAttainment,
                        feedbackRegionalAttainment: regionalPlanExecutionScore(
                            plan: decision.adaptiveRegionalTonePlan,
                            impacts: feedbackImpacts
                        )
                    ) {
                        selectedData = feedbackData
                        selectedRecipe = feedbackRecipe
                        selectedQuality = feedbackQuality
                        selectedImpacts = feedbackImpacts
                        selectedAttainment = feedbackAttainment
                        renderedData = feedbackData
                        feedbackStatus = String(
                            format: "generatedAndAdopted; attainment %.3f→%.3f; quality %@→%@",
                            initialAttainment,
                            feedbackAttainment,
                            initialQuality.status.rawValue,
                            feedbackQuality.status.rawValue
                        )
                    } else {
                        feedbackStatus = String(
                            format: "generatedAndRejected; attainment %.3f→%.3f; quality %@→%@",
                            initialAttainment,
                            feedbackAttainment,
                            initialQuality.status.rawValue,
                            feedbackQuality.status.rawValue
                        )
                    }
                } catch {
                    feedbackStatus = "generatedButFailed; \(error.localizedDescription)"
                }
            }

            let regionalExecution = renderer.regionalExecutionDetails(
                for: selectedRecipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
            ) + renderer.adaptiveRegionalExecutionDetails(
                analysis: analysis,
                plan: decision.adaptiveRegionalTonePlan
            )
            let impactTrace = selectedImpacts.map {
                String(
                    format: "%@{coverage=%.3f,luma=%+.4f,color=%.4f,contrast=%+.4f,changed=%.3f}",
                    $0.region.rawValue,
                    $0.maskCoverage,
                    $0.luminanceDelta,
                    $0.colorDelta,
                    $0.contrastDelta,
                    $0.changedPixelRatio
                )
            }.joined(separator: " | ")
            let parameters = decision.parameterEvidence.map {
                $0.refreshingActualValue(from: selectedRecipe)
            }.map {
                "\($0.key.rawValue)=\(String(format: "%.4f", $0.actualValue)){input=\($0.inputEvidence);target=\($0.target);rules=\(($0.knowledgeRuleIDs + [.measuredTargetHypotheses, .separatedAestheticAssessment]).map(\.rawValue).joined(separator: ","));status=\($0.decisionStatus.rawValue)}"
            }.joined(separator: ";")
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            let details = [
                "[\(identifier)] 状态=isolatedMeasuredTargetHypothesis；eligibleToReplaceB=false",
                "[\(identifier)] renderStatus=completed；technicalQualityStatus=\(selectedQuality.status.rawValue)",
                "[\(identifier)] targetQualityStatus=\(hypothesis.targetQualityStatus)；evidenceConfidence=\(String(format: "%.3f", hypothesis.evidenceConfidence))；目标可执行不等于目标审美合理",
                "[\(identifier)] humanAestheticStatus=awaiting_blind_review；禁止自动宣称优于 B/D",
                "[\(identifier)] 摄影目标=\(hypothesis.profile.hypothesisIdentifier)；\(hypothesis.profile.resolvedTarget.summaryText)；依据=[\(hypothesis.rationale.joined(separator: " | "))]",
                "[\(identifier)] 审美目标=\(decision.aestheticPlan?.traceSummary ?? "未生成")",
                "[\(identifier)] 增强区域影调=\(decision.adaptiveRegionalTonePlan?.traceSummary ?? "未生成（无可靠蒙版或无需调整）")；rules=PT-AESTHETIC-007,PT-QA-003",
                "[\(identifier)] 最终实际参数=\(selectedRecipe.traceSummary)；证据=[\(parameters)]",
                String(format: "[\(identifier)] 同定义复测=源亮度 %.4f/反差 %.4f/饱和 %.4f；最终 %.4f/%.4f/%.4f；目标达成 %.1f%%（仅技术目标）",
                       analysis.averageLuminance, analysis.contrastRange, analysis.averageSaturation,
                       selectedQuality.measuredAnalysis.averageLuminance,
                       selectedQuality.measuredAnalysis.contrastRange,
                       selectedQuality.measuredAnalysis.averageSaturation,
                       selectedAttainment * 100),
                "[\(identifier)] 有限反馈=\(feedbackStatus)",
                "[\(identifier)] 区域执行=\(regionalExecution.joined(separator: " | "))",
                "[\(identifier)] 区域实测=\(impactTrace.isEmpty ? "无可靠区域蒙版" : impactTrace)",
                "[\(identifier)] 技术质检=\(selectedQuality.status.rawValue)；问题=[\(selectedQuality.issues.map(\.rawValue).joined(separator: ","))]；不是审美结论",
                "[\(identifier)] 耗时=\(duration)ms；人工偏好=待评价"
            ]
            return AestheticExperimentCandidateResult(
                identifier: identifier,
                displayName: hypothesis.displayName,
                result: IsolatedDiagnosticCandidateResult(
                    preview: ProcessingStagePreview(
                        name: "\(identifier) \(hypothesis.displayName)（\(selectedQuality.status.rawValue)）",
                        imageData: selectedData
                    ),
                    details: details,
                    stage: ProcessingStageRecord(
                        name: "\(identifier) 动态摄影目标实验",
                        durationMilliseconds: duration,
                        executed: true,
                        detail: "独立逐图目标 → 全分辨率 Core Image · \(selectedQuality.status.rawValue) · 人工审美待评价"
                    )
                )
            )
        } catch {
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            let preview = renderedData.map {
                ProcessingStagePreview(name: "\(identifier) 已渲染但质检失败", imageData: $0)
            }
            return AestheticExperimentCandidateResult(
                identifier: identifier,
                displayName: hypothesis.displayName,
                result: IsolatedDiagnosticCandidateResult(
                    preview: preview,
                    details: [
                        "[\(identifier)] 状态=experimentFailed；technicalQualityStatus=notCompleted",
                        "[\(identifier)] targetQualityStatus=notEvaluated",
                        "[\(identifier)] humanAestheticStatus=notEvaluated",
                        "[\(identifier)] 错误=\(error.localizedDescription)；不替换 B/D"
                    ],
                    stage: ProcessingStageRecord(
                        name: "\(identifier) 动态摄影目标实验",
                        durationMilliseconds: duration,
                        executed: preview != nil,
                        detail: "失败：\(error.localizedDescription)"
                    )
                )
            )
        }
    }

    /// PT-AESTHETIC-004: at most one D-only correction is derived from pixels
    /// remeasured by the same `PhotoAnalyzer` definitions used for the target.
    /// It never changes B and never treats a technical score as an aesthetic
    /// verdict.
    private func measuredAestheticFeedbackRecipe(
        from original: AutomaticEditingRecipe,
        target: AdaptivePhotographyTarget,
        plan: AestheticPhotographyPlan?,
        rendered: PhotoAnalysis,
        regionImpacts: [PhotographyRegionImpact]
    ) -> AutomaticEditingRecipe? {
        var recipe = original
        var changed = false

        if rendered.averageLuminance > target.luminanceMaximum + 0.006 {
            recipe.exposureEV += Float(log2(Double(
                max(0.015, target.luminance) / max(0.015, rendered.averageLuminance)
            )))
            changed = true
        } else if rendered.averageLuminance < target.luminanceMinimum - 0.006 {
            recipe.exposureEV += Float(log2(Double(
                max(0.015, target.luminance) / max(0.015, rendered.averageLuminance)
            )))
            changed = true
        }

        let contrastResidual = target.contrast - rendered.contrastRange
        if abs(contrastResidual) > 0.025 {
            recipe.contrast *= target.contrast / max(rendered.contrastRange, 0.02)
            if contrastResidual > 0 {
                let response = contrastResidual / max(target.contrast, 0.08)
                recipe.toneCurveAmount += response
                recipe.localContrastAmount += response
            } else {
                let response = abs(contrastResidual) / max(rendered.contrastRange, 0.08)
                recipe.toneCurveAmount = max(0, recipe.toneCurveAmount - response)
                recipe.localContrastAmount = max(0, recipe.localContrastAmount - response)
            }
            changed = true
        }

        let saturationResidual = target.saturation - rendered.averageSaturation
        if abs(saturationResidual) > 0.025 {
            recipe.saturation *= target.saturation / max(rendered.averageSaturation, 0.01)
            recipe.vibrance += saturationResidual
            changed = true
        }

        if let plan, plan.colorSeparationStrength > 0.004,
           let vegetationImpact = regionImpacts.first(where: { $0.region == .vegetation }) {
            let desiredColorDelta = 0.005 + plan.colorSeparationStrength * 0.24
            let colorResidual = desiredColorDelta - vegetationImpact.colorDelta
            if colorResidual > 0.0025 {
                recipe.hsl.yellowSaturation += colorResidual
                recipe.hsl.yellowLuminance += colorResidual
                changed = true
            }
        }

        let refined = recipe.clamped()
        return changed && refined != original ? refined : nil
    }

    private struct ProductionParameterSearchState {
        var lastAcceptedDirection: Int = 0
        var consecutiveImprovementCount: Int = 0
    }

    private struct ProductionPhotographicSearchProposal {
        let identifier: String
        let recipe: AutomaticEditingRecipe
        let regionalPlan: AdaptiveRegionalTonePlan?
        let parameterID: IndependentPhotographicParameterID?
        let direction: Int
        let step: Float
        let residuals: [String]
    }

    /// PT-INDEPENDENT-SOLVER-004 parameter-level coordinate proposals.  Every
    /// candidate changes one global coordinate or one mask-backed regional
    /// coordinate.  HSL coordinates start at zero and remain eligible whenever
    /// the current image contains measurable pixels in that hue range.
    private func productionPhotographicFeedbackCandidates(
        from original: AutomaticEditingRecipe,
        regionalPlan: AdaptiveRegionalTonePlan?,
        target: AdaptivePhotographyTarget,
        plan: AestheticPhotographyPlan?,
        source: PhotoAnalysis,
        rendered: PhotoAnalysis,
        regionImpacts: [PhotographyRegionImpact],
        iteration: Int,
        searchStates: [IndependentPhotographicParameterID: ProductionParameterSearchState]
    ) -> [ProductionPhotographicSearchProposal] {
        _ = plan
        _ = regionImpacts
        let luminanceResidual = target.luminance - rendered.averageLuminance
        let contrastResidual = target.contrast - rendered.contrastRange
        let saturationResidual = target.saturation - rendered.averageSaturation
        let hueCoverage = [
            source.hueDistribution.red, source.hueDistribution.orange,
            source.hueDistribution.yellow, source.hueDistribution.green,
            source.hueDistribution.cyan, source.hueDistribution.blue,
            source.hueDistribution.purple, source.hueDistribution.magenta
        ]

        func priority(for id: IndependentPhotographicParameterID) -> Float? {
            if let range = id.hslRangeIndex {
                let coverage = hueCoverage[range]
                guard coverage >= 0.004 else { return nil }
                let componentBias: Float
                if id.rawValue.contains("Hue") {
                    componentBias = iteration % 3 == 1 ? 0.24 : 0
                } else if id.rawValue.contains("Saturation") {
                    componentBias = iteration % 3 == 2 ? 0.24 : 0
                } else {
                    componentBias = iteration % 3 == 0 ? 0.24 : 0
                }
                return 1.1 + coverage * 8 + componentBias
            }
            switch id {
            case .exposureEV, .brightness:
                return abs(luminanceResidual) * 8 + 1.2
            case .contrast, .toneCurveAmount, .lowerMidtoneLift, .midtoneBias,
                 .upperMidtoneSeparation, .localContrastAmount:
                return abs(contrastResidual) * 7 + 1.0
            case .highlightAmount, .highlightRollOff, .whitePoint, .highlightZoneExposureEV:
                return source.highlightRatio * 4 + source.whiteRatio * 8 + 0.7
            case .shadowAmount, .shadowRollOff, .blackPoint, .shadowZoneExposureEV:
                return source.shadowRatio * 4 + source.blackRatio * 8 + 0.7
            case .saturation, .vibrance:
                return abs(saturationResidual) * 6 + source.hueDistribution.chromaticCoverage * 2 + 0.8
            case .temperatureShift, .tintShift:
                let zones = source.tonalColorDistribution
                let confidence = max(
                    zones.shadows.neutralConfidence,
                    max(zones.midtones.neutralConfidence, zones.highlights.neutralConfidence)
                )
                return confidence >= 0.48 ? confidence + 0.7 : nil
            case .rgbCurveIntensity, .redCurveShadow, .redCurveMidtone, .redCurveHighlight,
                 .greenCurveShadow, .greenCurveMidtone, .greenCurveHighlight,
                 .blueCurveShadow, .blueCurveMidtone, .blueCurveHighlight,
                 .shadowGradeRed, .shadowGradeGreen, .shadowGradeBlue, .shadowGradeAmount,
                 .midtoneGradeRed, .midtoneGradeGreen, .midtoneGradeBlue, .midtoneGradeAmount,
                 .highlightGradeRed, .highlightGradeGreen, .highlightGradeBlue, .highlightGradeAmount:
                return source.hueDistribution.chromaticCoverage >= 0.01
                    ? 0.8 + source.tonalColorDistribution.paletteSeparation
                    : nil
            case .noiseReductionAmount:
                return source.noiseEstimate > 0.02 ? source.noiseEstimate * 5 + 0.4 : nil
            case .sharpeningAmount:
                return source.detailScore < 0.75 ? (1 - source.detailScore) * 0.7 : nil
            case .backgroundSeparation, .luminanceMaskStrength:
                return source.spatialLuminanceVariance * 4 + 0.5
            case .vignetteIntensity:
                return 0.25
            default:
                return 0.45
            }
        }

        let scored = AutomaticEditingRecipe.independentSearchRegistry.compactMap { descriptor -> (IndependentPhotographicParameterDescriptor, Float)? in
            guard let score = priority(for: descriptor.id) else { return nil }
            return (descriptor, score)
        }
        let tonal = scored.filter { $0.0.id.hslRangeIndex == nil && !$0.0.semantic.contains("colour") && !$0.0.semantic.contains("hsl") }
            .sorted { $0.1 > $1.1 }
        let colour = scored.filter { $0.0.id.hslRangeIndex != nil || $0.0.semantic.contains("colour") || $0.0.semantic.contains("hsl") }
            .sorted { $0.1 > $1.1 }

        func rotatingSelection(
            _ values: [(IndependentPhotographicParameterDescriptor, Float)],
            count: Int
        ) -> [IndependentPhotographicParameterDescriptor] {
            guard !values.isEmpty else { return [] }
            let start = ((iteration - 1) * count) % values.count
            return (0..<min(count, values.count)).map { values[(start + $0) % values.count].0 }
        }

        let selected = rotatingSelection(tonal, count: 3) + rotatingSelection(colour, count: 3)
        var proposals = [ProductionPhotographicSearchProposal(
            identifier: "hold",
            recipe: original,
            regionalPlan: regionalPlan,
            parameterID: nil,
            direction: 0,
            step: 0,
            residuals: ["hold"]
        )]
        for descriptor in selected {
            let state = searchStates[descriptor.id] ?? ProductionParameterSearchState()
            let step = descriptor.step(
                iteration: iteration,
                consecutiveImprovementCount: state.consecutiveImprovementCount
            )
            for direction in [-1, 1] {
                let adjusted = original.offsetting(descriptor.id, by: Float(direction) * step)
                guard adjusted != original else { continue }
                proposals.append(ProductionPhotographicSearchProposal(
                    identifier: "\(descriptor.id.rawValue):\(direction > 0 ? "+" : "-")",
                    recipe: adjusted,
                    regionalPlan: regionalPlan,
                    parameterID: descriptor.id,
                    direction: direction,
                    step: step,
                    residuals: [
                        String(format: "%@=%+.4f", descriptor.id.rawValue, Float(direction) * step),
                        "unit=\(descriptor.unit)",
                        "semantic=\(descriptor.semantic)"
                    ]
                ))
            }
        }

        // The regional plan is part of the same search state.  One reliable
        // mask-backed region is probed per round, with one coordinate at a time.
        if var regionalAdjustments = regionalPlan?.adjustments, !regionalAdjustments.isEmpty {
            let index = (iteration - 1) % regionalAdjustments.count
            let base = regionalAdjustments[index]
            for direction in [-1, 1] {
                var adjustment = base
                let localStep: Float
                let localID: String
                switch iteration % 3 {
                case 1:
                    localStep = 0.18
                    localID = "regionalExposureEV"
                    adjustment.exposureEV += Float(direction) * localStep
                case 2:
                    localStep = 0.10
                    localID = "regionalContrast"
                    adjustment.contrast += Float(direction) * localStep
                default:
                    localStep = 0.10
                    localID = "regionalSaturation"
                    adjustment.saturation += Float(direction) * localStep
                }
                adjustment = adjustment.diagnosticClamped()
                guard adjustment != base else { continue }
                regionalAdjustments[index] = adjustment
                let candidatePlan = AdaptiveRegionalTonePlan(
                    adjustments: regionalAdjustments,
                    evidence: (regionalPlan?.evidence ?? []) + [
                        String(format: "PT-INDEPENDENT-SOLVER-004 %@ %@ %+.4f", base.region.rawValue, localID, Float(direction) * localStep)
                    ]
                )
                proposals.append(ProductionPhotographicSearchProposal(
                    identifier: "\(base.region.rawValue).\(localID):\(direction > 0 ? "+" : "-")",
                    recipe: original,
                    regionalPlan: candidatePlan,
                    parameterID: nil,
                    direction: direction,
                    step: localStep,
                    residuals: ["region=\(base.region.rawValue)", "parameter=\(localID)"]
                ))
                regionalAdjustments[index] = base
            }
        }

        var unique: [ProductionPhotographicSearchProposal] = []
        for proposal in proposals where !unique.contains(where: {
            $0.recipe == proposal.recipe && $0.regionalPlan == proposal.regionalPlan
        }) {
            unique.append(proposal)
        }
        return unique
    }

    /// One common post-render engineering objective for every joint proposal.
    /// It measures tonal organization, target residual, palette retention and
    /// real execution safety. It is explicitly not a human aesthetic score and
    /// contains no source-similarity reward.
    private func productionJointObjective(
        target: AdaptivePhotographyTarget,
        source: PhotoAnalysis,
        rendered: PhotoAnalysis,
        quality: QualityCheckResult,
        regionalAttainment: Float
    ) -> Float {
        guard quality.status != .failed else { return -Float.greatestFiniteMagnitude }
        let targetAttainment = AdaptiveTargetAttainmentScorer().score(
            target: target,
            source: source,
            edited: rendered
        )
        let endpointSafety = (
            1 - rendered.blackRatio * 3.2 - rendered.whiteRatio * 3.2
        ).clamped(to: 0...1)
        // This remains an engineering proxy, not a claim of human aesthetics.
        // It intentionally contains neither source-similarity reward nor a
        // generic "more colour separation is better" reward.  The latter was
        // falsified by the autumn A/T evaluation: it preferred orange-heavy
        // output over the accepted professional reference.  Colour coordinates
        // may be adopted only when they improve the measured per-image target
        // already included in targetAttainment.
        return targetAttainment * 0.58
            + regionalAttainment * 0.24
            + endpointSafety * 0.18
    }

    private func shouldSelectMeasuredAestheticFeedback(
        initialQuality: QualityCheckResult,
        initialAttainment: Float,
        initialRegionalAttainment: Float,
        feedbackQuality: QualityCheckResult,
        feedbackAttainment: Float,
        feedbackRegionalAttainment: Float
    ) -> Bool {
        guard feedbackQuality.status != .failed else { return false }
        if initialQuality.status == .failed { return true }
        if feedbackQuality.status.isBetter(than: initialQuality.status) { return true }
        if feedbackQuality.status == initialQuality.status,
           feedbackAttainment > initialAttainment + 0.006 {
            return true
        }
        if feedbackQuality.status == initialQuality.status,
           feedbackRegionalAttainment > initialRegionalAttainment + 0.04 {
            return true
        }
        return false
    }

    /// Measures whether the regional controls that were actually sent to Core
    /// Image produced the intended direction without destroying endpoints or
    /// detail. This is execution evidence, not an aesthetic score.
    private func regionalPlanExecutionScore(
        plan: AdaptiveRegionalTonePlan?,
        impacts: [PhotographyRegionImpact]
    ) -> Float {
        guard let plan, !plan.adjustments.isEmpty else { return 1 }
        let values = plan.adjustments.compactMap { adjustment -> Float? in
            guard let impact = impacts.first(where: { $0.region == adjustment.region }) else {
                return nil
            }
            let intendedTone = adjustment.exposureEV
                + adjustment.midtoneBias * 0.8
                + adjustment.lowerMidtoneLift * 0.5
            let toneExpectation = min(0.06, abs(intendedTone) * 0.12)
            let toneDirection: Float
            if toneExpectation <= 0.004 {
                toneDirection = 1
            } else if intendedTone.sign == impact.luminanceDelta.sign {
                toneDirection = min(1, abs(impact.luminanceDelta) / toneExpectation)
            } else {
                toneDirection = 0
            }

            let requestedColor = abs(adjustment.hsl.yellowSaturation)
                + abs(adjustment.hsl.greenSaturation)
                + abs(adjustment.hsl.orangeSaturation)
            let colorExpectation = min(0.035, requestedColor * 0.10)
            let colorRealization = colorExpectation <= 0.003
                ? Float(1)
                : min(1, impact.colorDelta / colorExpectation)
            let shadowPenalty = max(
                0,
                impact.editedShadowRatio - impact.sourceShadowRatio - 0.035
            ).clamped(to: 0...0.18) / 0.18
            let highlightPenalty = max(
                0,
                impact.editedHighlightRatio - impact.sourceHighlightRatio - 0.03
            ).clamped(to: 0...0.16) / 0.16
            let detailPenalty = max(0, 0.78 - impact.detailEnergyRatio).clamped(to: 0...0.5) / 0.5
            return (
                toneDirection * 0.62
                    + colorRealization * 0.38
                    - shadowPenalty * 0.42
                    - highlightPenalty * 0.34
                    - detailPenalty * 0.28
            ).clamped(to: 0...1)
        }
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Float(values.count)
    }

    /// M bypasses all automatic decisions and proves whether declared controls
    /// reach the same full-resolution pixel renderer and encoder used by B/D.
    private func evaluateManualCandidate(
        originalData: Data,
        analysis: PhotoAnalysis,
        isDiagnosticImport: Bool
    ) -> IsolatedDiagnosticCandidateResult? {
        guard isDiagnosticImport,
              let parameters = configuration.diagnosticValidation.manualParameters
        else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        var renderedData: Data?
        do {
            let initialData = try renderer.renderManualEdit(
                from: originalData,
                parameters: parameters,
                analysis: analysis
            )
            renderedData = initialData
            let initialRegionalExecution = renderer.manualRegionalExecutionDetails(
                analysis: analysis,
                adjustments: parameters.regionalToneAdjustments
            )
            let initialQuality = try qualityService.check(
                originalData: originalData,
                editedData: initialData,
                sourceAnalysis: analysis,
                expectedRegions: [],
                regionalExecutionDetails: initialRegionalExecution,
                intentionalNeutralToneRegions: parameters.regionalToneAdjustments.compactMap { adjustment in
                    adjustment.exposureEV < -0.08
                        || adjustment.lowerMidtoneLift < -0.03
                        || adjustment.midtoneBias < -0.03
                        ? adjustment.region
                        : nil
                }
            )
            let initialImpacts = try qualityService.measureRegionImpacts(
                originalData: originalData,
                editedData: initialData,
                analysis: analysis
            )

            var selectedParameters = parameters
            var selectedData = initialData
            var selectedQuality = initialQuality
            var selectedImpacts = initialImpacts
            var selectedRegionalExecution = initialRegionalExecution
            var safetyTrace = "未触发：初始 M/R3 未命中可修复的影调安全问题"
            if parameters.allowsMeasuredSafetyCorrection,
               let corrected = safetyCorrectedManualParameters(
                   parameters,
                   quality: initialQuality
               ) {
                let correctedData = try renderer.renderManualEdit(
                    from: originalData,
                    parameters: corrected,
                    analysis: analysis
                )
                let correctedExecution = renderer.manualRegionalExecutionDetails(
                    analysis: analysis,
                    adjustments: corrected.regionalToneAdjustments
                )
                let correctedQuality = try qualityService.check(
                    originalData: originalData,
                    editedData: correctedData,
                    sourceAnalysis: analysis,
                    expectedRegions: [],
                    regionalExecutionDetails: correctedExecution,
                    intentionalNeutralToneRegions: corrected.regionalToneAdjustments.compactMap { adjustment in
                        adjustment.exposureEV < -0.08
                            || adjustment.lowerMidtoneLift < -0.03
                            || adjustment.midtoneBias < -0.03
                            ? adjustment.region
                            : nil
                    }
                )
                let correctedImpacts = try qualityService.measureRegionImpacts(
                    originalData: originalData,
                    editedData: correctedData,
                    analysis: analysis
                )
                let improved = correctedQuality.status.isBetter(than: initialQuality.status)
                    || (correctedQuality.status == initialQuality.status
                        && correctedQuality.issues.count < initialQuality.issues.count)
                if improved {
                    selectedParameters = corrected
                    selectedData = correctedData
                    selectedQuality = correctedQuality
                    selectedImpacts = correctedImpacts
                    selectedRegionalExecution = correctedExecution
                    renderedData = correctedData
                    safetyTrace = "采用结果反馈安全修正：\(initialQuality.status.rawValue)[\(initialQuality.issues.map(\.rawValue).joined(separator: ","))] → \(correctedQuality.status.rawValue)[\(correctedQuality.issues.map(\.rawValue).joined(separator: ","))]"
                } else {
                    safetyTrace = "拒绝结果反馈安全修正：未改善技术状态/问题数量；保留初始失败证据，不降低阈值"
                }
            }
            let recipe = selectedParameters.makeRecipe()
            let quality = selectedQuality
            let data = selectedData
            let impacts = selectedImpacts
            let regionalExecution = selectedRegionalExecution
            let impactTrace = impacts.map {
                String(
                    format: "%@{coverage=%.3f,luma=%+.4f,color=%.4f,contrast=%+.4f,changed=%.3f}",
                    $0.region.rawValue,
                    $0.maskCoverage,
                    $0.luminanceDelta,
                    $0.colorDelta,
                    $0.contrastDelta,
                    $0.changedPixelRatio
                )
            }.joined(separator: " | ")
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            return IsolatedDiagnosticCandidateResult(
                preview: ProcessingStagePreview(
                    name: "M 人工参数真实渲染（\(quality.status.rawValue)）",
                    imageData: data
                ),
                details: [
                    "[M] 状态=manualRendererVerification；id=\(selectedParameters.identifier)；不参与自动决策，不替换 B/D",
                    "[M] renderStatus=completed；technicalQualityStatus=\(quality.status.rawValue)",
                    "[M] targetQualityStatus=manual_expression_probe_not_automatic_target",
                    "[M] humanAestheticStatus=awaiting_blind_review",
                    "[M] 声明参数=\(selectedParameters.executionContractSummary)；recipe=\(recipe.traceSummary)",
                    "[M] 执行模块=\(renderer.executedModuleNames(for: recipe, analysis: analysis, manualRegionalAdjustments: selectedParameters.regionalToneAdjustments, manualMasterCurve: selectedParameters.masterCurve).joined(separator: " → "))",
                    "[M] 区域影调回执=\(regionalExecution.joined(separator: "；"))",
                    "[M] 安全反馈=\(parameters.allowsMeasuredSafetyCorrection ? safetyTrace : "禁用：PT-LEARN-007 ORACLE 合同必须保持参数不变，失败结果仅标记 rejected")；rules=PT-QA-003/PT-LEARN-007；质检阈值未修改",
                    "[M] 技术质检=\(quality.status.rawValue)；问题=[\(quality.issues.map(\.rawValue).joined(separator: ","))]；RGB_MAE=\(String(format: "%.4f", quality.processingImpact.normalizedMeanAbsoluteRGBDifference))",
                    String(format: "[M] 输出影调实测=avg %.4f；shadow %.4f；midtone %.4f；highlight %.4f；black %.4f；white %.4f；contrast %.4f；saturation %.4f",
                           quality.measuredAnalysis.averageLuminance,
                           quality.measuredAnalysis.shadowRatio,
                           quality.measuredAnalysis.midtoneRatio,
                           quality.measuredAnalysis.highlightRatio,
                           quality.measuredAnalysis.blackRatio,
                           quality.measuredAnalysis.whiteRatio,
                           quality.measuredAnalysis.contrastRange,
                           quality.measuredAnalysis.averageSaturation),
                    String(format: "[M] 色彩/人物保护实测=neutralCoverage %.4f；neutralChromaIncrease %+.4f；neutralWarmShift %+.4f；neutralGreenShift %+.4f；skinCoverage %.4f；skinColorDifference %.4f；skinWarmShift %+.4f",
                           quality.colorIntegrity.neutralCoverage,
                           quality.colorIntegrity.neutralChromaIncrease,
                           quality.colorIntegrity.neutralWarmShift,
                           quality.colorIntegrity.neutralGreenShift,
                           quality.colorIntegrity.skinCoverage,
                           quality.colorIntegrity.skinColorDifference,
                           quality.colorIntegrity.skinWarmShift),
                    String(format: "[M] 失败阈值证据=tooHarsh: contrastRange %.4f / 上限 0.9000；neutralLuminanceLoss: protectedCoverage %.4f / 启用阈值 0.0150，protectedShift %+.4f / 下限 -0.0650；intentionalToneCoverage %.4f / shift %+.4f",
                           quality.measuredAnalysis.contrastRange,
                           quality.colorIntegrity.protectedNeutralCoverage,
                           quality.colorIntegrity.protectedNeutralLuminanceShift,
                           quality.colorIntegrity.intentionalToneNeutralCoverage,
                           quality.colorIntegrity.intentionalToneNeutralLuminanceShift),
                    "[M] 区域实测=\(impactTrace.isEmpty ? "无可靠区域蒙版" : impactTrace)",
                    "[M] 单参数方向另见 M 探针预览；Core Image/iPhone 视觉正确性仍需真机确认"
                ],
                stage: ProcessingStageRecord(
                    name: "M 人工参数渲染验证",
                    durationMilliseconds: duration,
                    executed: true,
                    detail: "显式人工参数 → 同一全分辨率 Core Image/编码链 · \(quality.status.rawValue)"
                )
            )
        } catch {
            let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
            if let renderedData {
                return IsolatedDiagnosticCandidateResult(
                    preview: ProcessingStagePreview(
                        name: "M 人工参数真实渲染（质检执行失败）",
                        imageData: renderedData
                    ),
                    details: [
                        "[M] 状态=qualityEvaluationFailed；id=\(parameters.identifier)",
                        "[M] renderStatus=completed；technicalQualityStatus=notCompleted",
                        "[M] 错误=\(error.localizedDescription)",
                        "[M] 保留真实渲染结果仅供诊断；未标记通过"
                    ],
                    stage: ProcessingStageRecord(
                        name: "M 人工参数渲染验证",
                        durationMilliseconds: duration,
                        executed: true,
                        detail: "全分辨率渲染完成；技术质检执行失败：\(error.localizedDescription)"
                    )
                )
            }
            return IsolatedDiagnosticCandidateResult(
                preview: nil,
                details: [
                    "[M] 状态=renderFailed；id=\(parameters.identifier)",
                    "[M] 错误=\(error.localizedDescription)",
                    "[M] 未把失败结果冒充成片"
                ],
                stage: ProcessingStageRecord(
                    name: "M 人工参数渲染验证",
                    durationMilliseconds: duration,
                    executed: false,
                    detail: "失败：\(error.localizedDescription)"
                )
            )
        }
    }

    /// PT-QA-003. One bounded result-feedback pass for the isolated M/R3
    /// expression probe. It reacts to measured failure evidence; it does not
    /// change QualityCheckService thresholds and never enters B or D.
    private func safetyCorrectedManualParameters(
        _ source: ManualPhotographyParameters,
        quality: QualityCheckResult
    ) -> ManualPhotographyParameters? {
        let issues = Set(quality.issues)
        let correctable: Set<QualityIssue> = [
            .tooHarsh,
            .crushedShadows,
            .abnormalBlackCoverage,
            .localMaskBoundaryArtifact
        ]
        guard !issues.isDisjoint(with: correctable) else { return nil }
        return source.safetyAdjustedForMeasuredRisks(
            tooHarsh: issues.contains(.tooHarsh),
            crushedShadows: issues.contains(.crushedShadows),
            abnormalBlackCoverage: issues.contains(.abnormalBlackCoverage),
            neutralLuminanceShift: issues.contains(.neutralLuminanceLoss)
                ? quality.colorIntegrity.protectedNeutralLuminanceShift
                : nil,
            neutralColorDrift: issues.contains(.neutralColorDrift),
            localMaskBoundaryArtifact: issues.contains(.localMaskBoundaryArtifact)
        )
    }

    private func parameterExecutionResults(
        decision: PhotographyDecision,
        source: PhotoAnalysis,
        edited: PhotoAnalysis,
        regionImpacts: [PhotographyRegionImpact]
    ) -> [String] {
        decision.parameterEvidence.map { evidence in
            let result: String
            switch evidence.key {
            case .exposure, .brightness:
                result = String(format: "平均亮度 %.3f→%.3f", source.averageLuminance, edited.averageLuminance)
            case .highlights, .whitePoint:
                result = String(format: "高光 %.3f→%.3f，纯白 %.3f→%.3f", source.highlightRatio, edited.highlightRatio, source.whiteRatio, edited.whiteRatio)
            case .shadows, .blackPoint:
                result = String(format: "阴影 %.3f→%.3f，纯黑 %.3f→%.3f", source.shadowRatio, edited.shadowRatio, source.blackRatio, edited.blackRatio)
            case .contrast, .toneCurve, .localContrast, .midtoneContrast, .localTexture:
                result = String(format: "亮度跨度 %.3f→%.3f，细节 %.3f→%.3f", source.contrastRange, edited.contrastRange, source.detailScore, edited.detailScore)
            case .temperature, .tint, .shadowColor, .midtoneColor, .highlightColor:
                result = String(format: "RGB %.3f/%.3f/%.3f→%.3f/%.3f/%.3f", source.redAverage, source.greenAverage, source.blueAverage, edited.redAverage, edited.greenAverage, edited.blueAverage)
            case .hue, .saturation, .vibrance, .orangeHSL, .yellowHSL, .greenHSL, .blueHSL, .localColor:
                result = String(format: "平均饱和度 %.3f→%.3f", source.averageSaturation, edited.averageSaturation)
            case .noiseReduction, .sharpening:
                result = String(format: "噪声代理 %.3f→%.3f，细节 %.3f→%.3f", source.noiseEstimate, edited.noiseEstimate, source.detailScore, edited.detailScore)
            case .luminanceMask, .localExposure, .localHighlights, .localShadows:
                result = regionImpacts.isEmpty
                    ? "无可靠区域影响可测；全局高光/阴影结果见直方图"
                    : regionImpacts.map {
                        String(format: "%@亮度%+.3f/对比%+.3f", $0.region.rawValue, $0.luminanceDelta, $0.contrastDelta)
                    }.joined(separator: ",")
            }
            return String(
                format: "%@ rules=%@ value=%.3f range=%.3f...%.3f region=%@ status=%@ · %@",
                evidence.key.rawValue,
                evidence.knowledgeRuleIDs.map(\.rawValue).joined(separator: ","),
                evidence.actualValue,
                evidence.minimumValue,
                evidence.maximumValue,
                evidence.affectedRegion.rawValue,
                evidence.decisionStatus.rawValue,
                result
            )
        }
    }

    private func evaluateCandidates(
        originalData: Data,
        decisions: [PhotographyDecision],
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        retainPreviews: Bool
    ) throws -> (
        plan: PhotographyEditPlan,
        decision: PhotographyDecision,
        evaluations: [PhotographyCandidateEvaluation],
        previews: [ProcessingStagePreview],
        selectionReason: String
    ) {
        let candidateBundles: [(plan: PhotographyEditPlan, decision: PhotographyDecision)]
        if configuration.productionAutomaticEditMode == .photographicMasterV2 {
            candidateBundles = decisions.map { decision in
                (
                    candidatePlanner.makeTargetExplorationPlan(decision: decision),
                    decision
                )
            }
        } else {
            candidateBundles = decisions.flatMap { decision in
                candidatePlanner.makePlans(
                    decision: decision,
                    analysis: analysis,
                    problems: problems
                ).map { ($0, decision) }
            }
        }
        let plans = candidateBundles.map { $0.plan }
        let originalPreview = try renderer.renderEvaluationOriginal(from: originalData)
        let evaluationStart = ProcessInfo.processInfo.systemUptime
        let timeBudget: TimeInterval = 3.2
        let maySkipOptionalCandidates = configuration.productionAutomaticEditMode == .legacyMeasuredV1
        let targetScorer = AdaptiveTargetAttainmentScorer()
        // Joint production hypotheses must be compared against one common
        // photographic objective. Allowing each candidate to grade itself
        // against its own target made isolated tone/colour/spatial candidates
        // incomparable and rewarded whichever target was easiest to satisfy.
        let commonProductionTarget: AdaptivePhotographyTarget? = {
            guard configuration.productionAutomaticEditMode == .photographicMasterV2,
                  !decisions.isEmpty else { return nil }
            let count = Float(decisions.count)
            func mean(_ value: (AdaptivePhotographyTarget) -> Float) -> Float {
                decisions.map { value($0.adaptiveTarget) }.reduce(0, +) / count
            }
            return AdaptivePhotographyTarget(
                luminance: mean { $0.luminance },
                luminanceMinimum: mean { $0.luminanceMinimum },
                luminanceMaximum: mean { $0.luminanceMaximum },
                contrast: mean { $0.contrast },
                shadowRatio: mean { $0.shadowRatio },
                highlightRatio: mean { $0.highlightRatio },
                saturation: mean { $0.saturation },
                atmosphereProtection: mean { $0.atmosphereProtection },
                rationale: "PT-AUTOPHOTOGRAPHY-003：所有联合候选共享的逐图比较目标。"
            )
        }()
        var evaluations: [PhotographyCandidateEvaluation] = []
        var candidatePreviews: [ProcessingStagePreview] = []
        var renderedCandidates: [(identifier: String, data: Data)] = []

        for bundle in candidateBundles {
            let plan = bundle.plan
            let decision = bundle.decision
            let comparisonTarget = commonProductionTarget ?? decision.adaptiveTarget
            let sourceTargetAttainment = targetScorer.score(
                target: comparisonTarget,
                source: analysis,
                edited: analysis
            )
            let elapsed = ProcessInfo.processInfo.systemUptime - evaluationStart
            if maySkipOptionalCandidates,
               elapsed >= timeBudget,
               evaluations.filter({ $0.status != .skipped }).count >= 2 {
                evaluations.append(PhotographyCandidateEvaluation(
                    planID: plan.id,
                    title: plan.intent.rawValue,
                    status: .skipped,
                    score: -100,
                    problemImprovement: 0,
                    preservationScore: 0,
                    issues: ["超过低分辨率候选时间预算"],
                    reason: "设备性能预算触发，未执行该候选；不会伪装成已评估。",
                    durationMilliseconds: 0,
                    selected: false
                ))
                continue
            }

            let start = ProcessInfo.processInfo.systemUptime
            do {
                let preview = try renderer.renderEvaluationPreview(
                    from: originalData,
                    recipe: plan.recipe,
                    analysis: analysis,
                    adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
                )
                renderedCandidates.append((plan.id, preview))
                if retainPreviews {
                    candidatePreviews.append(ProcessingStagePreview(
                        name: "正式B逐图候选-\(plan.intent.rawValue)",
                        imageData: preview
                    ))
                }
                let candidateDecision = decision.replacingRecipe(
                    with: plan.recipe,
                    analysis: analysis
                )
                let executionDetails = renderer.regionalExecutionDetails(
                    for: plan.recipe,
                    analysis: analysis,
                    adaptiveRegionalTonePlan: decision.adaptiveRegionalTonePlan
                ) + renderer.adaptiveRegionalExecutionDetails(
                    analysis: analysis,
                    plan: decision.adaptiveRegionalTonePlan
                )
                let quality = try qualityService.check(
                    originalData: originalPreview,
                    editedData: preview,
                    sourceAnalysis: analysis,
                    expectedRegions: candidateDecision.treatmentPlan.regionalTreatments.map(\.region),
                    regionalExecutionDetails: executionDetails,
                    intentionalNeutralToneRegions: decision.adaptiveRegionalTonePlan?
                        .intentionalNeutralToneRegions ?? []
                )
                let regionImpacts = try qualityService.measureRegionImpacts(
                    originalData: originalPreview,
                    editedData: preview,
                    analysis: analysis
                )
                let improvement = PhotographyProblemImprovementScorer().score(
                    problems: problems,
                    source: analysis,
                    edited: quality.measuredAnalysis,
                    regionImpacts: regionImpacts
                )
                let targetAttainment = targetScorer.score(
                    target: comparisonTarget,
                    source: analysis,
                    edited: quality.measuredAnalysis
                )
                let targetProgress = targetAttainment - sourceTargetAttainment
                let aestheticProgress = PhotographyAestheticProgressScorer().score(
                    source: analysis,
                    regionImpacts: regionImpacts
                )
                let preservation = preservationScore(
                    quality: quality,
                    hasProblems: !problems.isEmpty
                )
                let status: CandidateEvaluationStatus
                switch quality.status {
                case .passed: status = .passed
                case .warning: status = .warning
                case .failed: status = .rejected
                }
                let technicalPenalty: Float = status == .rejected
                    ? 46
                    : (status == .warning ? 10 : 0)
                let insufficientImprovementPenalty: Float = !problems.isEmpty
                    && improvement < 0.08
                    && !aestheticProgress.hasMeaningfulProgress
                    ? 14
                    : 0
                let photographicIntentUnfulfilledPenalty: Float = configuration.productionAutomaticEditMode
                    == .photographicMasterV2
                    && (decision.aestheticPlan?.measuredIntentStrength ?? 0) >= 0.18
                    && targetProgress < 0.015
                    && !aestheticProgress.hasMeaningfulProgress
                    ? 18
                    : 0
                let score = (improvement * 32)
                    + (targetAttainment * 26)
                    + (max(0, targetProgress) * 18)
                    + (aestheticProgress.subjectPriority * 13)
                    + (aestheticProgress.regionalHarmony * 13)
                    + 10
                    - technicalPenalty
                    - insufficientImprovementPenalty
                    - photographicIntentUnfulfilledPenalty
                let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
                let evaluation = PhotographyCandidateEvaluation(
                    planID: plan.id,
                    title: plan.intent.rawValue,
                    status: status,
                    score: score,
                    problemImprovement: improvement,
                    targetAttainmentScore: targetAttainment,
                    preservationScore: preservation,
                    subjectPriorityScore: aestheticProgress.subjectPriority,
                    harmonyScore: aestheticProgress.regionalHarmony,
                    issues: quality.issues.map(\.rawValue),
                    regionImpacts: regionImpacts,
                    reason: "\(plan.rationale) 技术质检=\(quality.status.rawValue)；逐图目标达成=\(Int((targetAttainment * 100).rounded()))%，相对原图目标进展=\(Int((targetProgress * 100).rounded()))%，主体改善代理=\(Int((aestheticProgress.subjectPriority * 100).rounded()))%，区域协调代理=\(Int((aestheticProgress.regionalHarmony * 100).rounded()))%，肤色/中性色变化仅记录=\(Int((quality.colorIntegrity.riskPenalty * 100).rounded()))%，弱改善惩罚=\(Int(insufficientImprovementPenalty))，摄影意图未实现惩罚=\(Int(photographicIntentUnfulfilledPenalty))；当前仅为工程代理评分，人工摄影偏好=未评价。",
                    durationMilliseconds: duration,
                    selected: false
                )
                evaluations.append(evaluation)
                AppLogger.imageEngine.info(
                    "候选 \(plan.intent.rawValue, privacy: .public)：status=\(status.rawValue, privacy: .public) issues=\(quality.issues.map(\.rawValue).joined(separator: ","), privacy: .public) score=\(score) improvement=\(improvement) target=\(targetAttainment) targetProgress=\(targetProgress) subject=\(aestheticProgress.subjectPriority) harmony=\(aestheticProgress.regionalHarmony) preservation=\(preservation) colorRisk=\(quality.colorIntegrity.riskPenalty) weakPenalty=\(insufficientImprovementPenalty) intentPenalty=\(photographicIntentUnfulfilledPenalty) duration=\(duration)ms recipe=\(plan.recipe.traceSummary, privacy: .public)"
                )
            } catch {
                let duration = Self.milliseconds(ProcessInfo.processInfo.systemUptime - start)
                evaluations.append(PhotographyCandidateEvaluation(
                    planID: plan.id,
                    title: plan.intent.rawValue,
                    status: .rejected,
                    score: -100,
                    problemImprovement: 0,
                    preservationScore: 0,
                    issues: [error.localizedDescription],
                    reason: "候选预览渲染或质量分析失败，已明确拒绝。",
                    durationMilliseconds: duration,
                    selected: false
                ))
                AppLogger.imageEngine.error(
                    "候选 \(plan.intent.rawValue, privacy: .public) 评估失败：\(error.localizedDescription, privacy: .public)"
                )
            }
        }

        let totalCandidateDuration = Self.milliseconds(
            ProcessInfo.processInfo.systemUptime - evaluationStart
        )
        AppLogger.imageEngine.info(
            "候选预算实测：mode=\(self.configuration.productionAutomaticEditMode.rawValue, privacy: .public) plans=\(plans.count) evaluated=\(evaluations.filter { $0.status != .skipped }.count) skipped=\(evaluations.filter { $0.status == .skipped }.count) elapsed=\(totalCandidateDuration)ms；photographicMaster 使用低分辨率预览评估全部摄影意图，完整分辨率仍只渲染优胜方案。"
        )

        var explorationNote = ""
        if configuration.productionAutomaticEditMode == .photographicMasterV2 {
            var pairDifferences: [PhotographyCandidatePairDifference] = []
            for firstIndex in renderedCandidates.indices {
                for secondIndex in renderedCandidates.indices where secondIndex > firstIndex {
                    let first = renderedCandidates[firstIndex]
                    let second = renderedCandidates[secondIndex]
                    if let difference = try? diagnosticsService.compareRenderedImages(
                        firstData: first.data,
                        secondData: second.data
                    ) {
                        pairDifferences.append(PhotographyCandidatePairDifference(
                            firstIdentifier: first.identifier,
                            secondIdentifier: second.identifier,
                            rgbMeanAbsoluteDifference: difference.normalizedMeanAbsoluteRGBDifference,
                            changedPixelRatio: difference.changedPixelRatio,
                            maximumRegionalLuminanceDifference: 0,
                            maximumRegionalColorDifference: 0
                        ))
                    }
                }
            }
            let exploration = PhotographyTargetExplorationValidator().assess(
                expectedIdentifiers: plans.map(\.id),
                pairDifferences: pairDifferences,
                minimumDistinctPairCount: min(2, pairDifferences.count),
                requiredDistinctPairs: []
            )
            explorationNote = "；目标探索实渲染判定=\(exploration.status.rawValue)：\(exploration.reason) 配对=[\(pairDifferences.map(\.traceSummary).joined(separator: " | "))]"
            AppLogger.imageEngine.info(
                "PT-AUTOCOLOR-002 正式B目标探索：\(exploration.detailLine, privacy: .public)"
            )
        }

        guard
            let selected = PhotographyCandidateSelector().select(from: evaluations),
            let selectedBundle = candidateBundles.first(where: { $0.plan.id == selected.planID })
        else {
            throw PhotoProcessingError.candidateEvaluationFailed("没有候选完成可用的预览评估。")
        }
        let selectedEvaluations = evaluations.map {
            $0.planID == selected.planID ? $0.markingSelected() : $0
        }
        let selectionReason = String(
            format: "%@；最终按工程代理选择（不是人工审美结论）：状态=%@，工程代理得分=%.1f，问题改善=%.1f%%，逐图目标达成=%.1f%%，主体改善代理=%.1f%%，区域协调代理=%.1f%%，保真=%.1f%%，人工偏好=notEvaluated。",
            selected.reason,
            selected.status.rawValue,
            selected.score,
            selected.problemImprovement * 100,
            selected.targetAttainmentScore * 100,
            selected.subjectPriorityScore * 100,
            selected.harmonyScore * 100,
            selected.preservationScore * 100
        ) + explorationNote
        return (
            selectedBundle.plan,
            selectedBundle.decision,
            selectedEvaluations,
            candidatePreviews,
            selectionReason
        )
    }

    private func preservationScore(
        quality: QualityCheckResult,
        hasProblems: Bool
    ) -> Float {
        _ = hasProblems
        // Retained for diagnostic schema compatibility. It now represents only
        // whether the renderer avoided critical execution/artifact failures;
        // source similarity, colour distance and skin/neutral changes have no
        // influence on candidate selection.
        return quality.status == .failed ? 0 : 1
    }

    func chooseFinalEdit(
        originalData: Data,
        initialEditedData: Data,
        initialQualityCheck: QualityCheckResult,
        initialRecipe: AutomaticEditingRecipe,
        target: AdaptivePhotographyTarget,
        aestheticPlan: AestheticPhotographyPlan?,
        analysis: PhotoAnalysis,
        expectedRegions: [TreatmentRegion],
        adaptiveRegionalTonePlan: AdaptiveRegionalTonePlan?
    ) throws -> (
        data: Data,
        qualityCheck: QualityCheckResult,
        recipe: AutomaticEditingRecipe,
        regionalTonePlan: AdaptiveRegionalTonePlan?,
        analysis: PhotoAnalysis?,
        fallbackReason: String?
    ) {
        if initialQualityCheck.status != .failed,
           configuration.productionAutomaticEditMode == .photographicMasterV2 {
            var acceptedData = initialEditedData
            var acceptedQuality = initialQualityCheck
            var acceptedRecipe = initialRecipe
            var acceptedRegionalPlan = adaptiveRegionalTonePlan
            var acceptedImpacts = try qualityService.measureRegionImpacts(
                originalData: originalData,
                editedData: initialEditedData,
                analysis: analysis
            )
            var acceptedRegional = regionalPlanExecutionScore(
                plan: acceptedRegionalPlan,
                impacts: acceptedImpacts
            )
            var acceptedObjective = productionJointObjective(
                target: target,
                source: analysis,
                rendered: acceptedQuality.measuredAnalysis,
                quality: acceptedQuality,
                regionalAttainment: acceptedRegional
            )
            var feedbackHistory: [String] = []
            var searchStates: [IndependentPhotographicParameterID: ProductionParameterSearchState] = [:]
            typealias PreviewResponse = (
                quality: QualityCheckResult,
                impacts: [PhotographyRegionImpact],
                regional: Float,
                score: Float
            )
            var previewResponseCache: [(input: PhotographyPreviewInput, response: PreviewResponse)] = []
            let previewOriginal = try renderer.renderEvaluationOriginal(
                from: originalData,
                maximumLongEdge: 640
            )
            let previewSource = try analyzer.analyzeImageQuality(data: previewOriginal)

            // Coarse-to-fine independent coordinate search. Every preview and the
            // selected full-resolution verification are rendered from A; JPEG
            // results are never chained. Three iterations are a mobile resource
            // budget, not a photographic-strength limit.
            for iteration in 1...3 {
                let proposals = productionPhotographicFeedbackCandidates(
                    from: acceptedRecipe,
                    regionalPlan: acceptedRegionalPlan,
                    target: target,
                    plan: aestheticPlan,
                    source: analysis,
                    rendered: acceptedQuality.measuredAnalysis,
                    regionImpacts: acceptedImpacts,
                    iteration: iteration,
                    searchStates: searchStates
                )
                let searchStart = ProcessInfo.processInfo.systemUptime
                var previewWinner: (
                    identifier: String,
                    recipe: AutomaticEditingRecipe,
                    regionalPlan: AdaptiveRegionalTonePlan?,
                    parameterID: IndependentPhotographicParameterID?,
                    direction: Int,
                    step: Float,
                    score: Float,
                    residuals: [String]
                )?
                var previewAudit: [String] = []
                for proposal in proposals {
                    let input = PhotographyPreviewInput(
                        recipe: proposal.recipe,
                        regionalPlan: proposal.regionalPlan
                    )
                    let response: PreviewResponse
                    if let cached = previewResponseCache.first(where: { $0.input == input }) {
                        response = cached.response
                    } else {
                        let previewData = try renderer.renderEvaluationPreview(
                            from: originalData,
                            recipe: proposal.recipe,
                            analysis: analysis,
                            adaptiveRegionalTonePlan: proposal.regionalPlan,
                            maximumLongEdge: 640
                        )
                        let previewQuality = try qualityService.check(
                            originalData: previewOriginal,
                            editedData: previewData,
                            sourceAnalysis: previewSource,
                            expectedRegions: [],
                            regionalExecutionDetails: [],
                            intentionalNeutralToneRegions: proposal.regionalPlan?
                                .intentionalNeutralToneRegions ?? []
                        )
                        let previewImpacts = try qualityService.measureRegionImpacts(
                            originalData: previewOriginal,
                            editedData: previewData,
                            analysis: analysis
                        )
                        let previewRegional = regionalPlanExecutionScore(
                            plan: proposal.regionalPlan,
                            impacts: previewImpacts
                        )
                        let score = productionJointObjective(
                            target: target,
                            source: previewSource,
                            rendered: previewQuality.measuredAnalysis,
                            quality: previewQuality,
                            regionalAttainment: previewRegional
                        )
                        response = (previewQuality, previewImpacts, previewRegional, score)
                        previewResponseCache.append((input: input, response: response))
                    }
                    let score = response.score
                    previewAudit.append(String(
                        format: "%@{step=%.4f,score=%.4f,rgb=%.4f,quality=%@}",
                        proposal.identifier,
                        proposal.step,
                        score,
                        response.quality.processingImpact.normalizedMeanAbsoluteRGBDifference,
                        response.quality.status.rawValue
                    ))
                    if previewWinner == nil || score > previewWinner!.score {
                        previewWinner = (
                            proposal.identifier,
                            proposal.recipe,
                            proposal.regionalPlan,
                            proposal.parameterID,
                            proposal.direction,
                            proposal.step,
                            score,
                            proposal.residuals
                        )
                    }
                }
                guard let winner = previewWinner,
                      winner.recipe != acceptedRecipe || winner.regionalPlan != acceptedRegionalPlan else { break }

                let feedbackData = try renderer.renderAutomaticEdit(
                    from: originalData,
                    recipe: winner.recipe,
                    analysis: analysis,
                    adaptiveRegionalTonePlan: winner.regionalPlan
                )
                let executionDetails = renderer.regionalExecutionDetails(
                    for: winner.recipe,
                    analysis: analysis,
                    adaptiveRegionalTonePlan: winner.regionalPlan
                ) + renderer.adaptiveRegionalExecutionDetails(
                    analysis: analysis,
                    plan: winner.regionalPlan
                )
                let feedbackQuality = try qualityService.check(
                    originalData: originalData,
                    editedData: feedbackData,
                    sourceAnalysis: analysis,
                    expectedRegions: expectedRegions,
                    regionalExecutionDetails: executionDetails,
                    intentionalNeutralToneRegions: winner.regionalPlan?
                        .intentionalNeutralToneRegions ?? []
                )
                let feedbackRegionImpacts = try qualityService.measureRegionImpacts(
                    originalData: originalData,
                    editedData: feedbackData,
                    analysis: analysis
                )
                let feedbackAttainment = AdaptiveTargetAttainmentScorer().score(
                    target: target,
                    source: analysis,
                    edited: feedbackQuality.measuredAnalysis
                )
                let feedbackRegionalAttainment = regionalPlanExecutionScore(
                    plan: winner.regionalPlan,
                    impacts: feedbackRegionImpacts
                )
                let feedbackObjective = productionJointObjective(
                    target: target,
                    source: analysis,
                    rendered: feedbackQuality.measuredAnalysis,
                    quality: feedbackQuality,
                    regionalAttainment: feedbackRegionalAttainment
                )
                let adopt = feedbackQuality.status != .failed
                    && (feedbackObjective > acceptedObjective + 0.003
                        || feedbackQuality.status.isBetter(than: acceptedQuality.status))
                let feedbackDuration = Self.milliseconds(
                    ProcessInfo.processInfo.systemUptime - searchStart
                )
                AppLogger.imageEngine.info(
                    "PT-INDEPENDENT-SOLVER-004 参数级搜索 #\(iteration)：winner=\(winner.identifier, privacy: .public) directions=\(winner.residuals.joined(separator: ","), privacy: .public) previewObjective=\(winner.score) currentObjective=\(acceptedObjective) fullObjective=\(feedbackObjective) target=\(feedbackAttainment) regional=\(feedbackRegionalAttainment) quality=\(feedbackQuality.status.rawValue, privacy: .public) adopted=\(adopt) candidates=\(previewAudit.count) cache=\(previewResponseCache.count) duration=\(feedbackDuration)ms"
                )
                feedbackHistory.append("#\(iteration)-probes:" + previewAudit.joined(separator: ";"))
                if adopt {
                    acceptedData = feedbackData
                    acceptedQuality = feedbackQuality
                    acceptedRecipe = winner.recipe
                    acceptedRegionalPlan = winner.regionalPlan
                    acceptedImpacts = feedbackRegionImpacts
                    acceptedRegional = feedbackRegionalAttainment
                    acceptedObjective = feedbackObjective
                    feedbackHistory.append("#\(iteration):\(winner.identifier)")
                    if let parameterID = winner.parameterID {
                        var state = searchStates[parameterID] ?? ProductionParameterSearchState()
                        if state.lastAcceptedDirection == winner.direction {
                            state.consecutiveImprovementCount += 1
                        } else {
                            state.lastAcceptedDirection = winner.direction
                            state.consecutiveImprovementCount = 1
                        }
                        searchStates[parameterID] = state
                    }
                } else {
                    if let parameterID = winner.parameterID {
                        var state = searchStates[parameterID] ?? ProductionParameterSearchState()
                        state.consecutiveImprovementCount = 0
                        state.lastAcceptedDirection = 0
                        searchStates[parameterID] = state
                    }
                    break
                }
            }
            return (
                acceptedData,
                acceptedQuality,
                acceptedRecipe,
                acceptedRegionalPlan,
                analysis,
                feedbackHistory.isEmpty ? nil : "PT-INDEPENDENT-SOLVER-004 参数级渲染反馈：" + feedbackHistory.joined(separator: " | ")
            )
        }

        guard initialQualityCheck.status == .failed else {
            return (initialEditedData, initialQualityCheck, initialRecipe, adaptiveRegionalTonePlan, analysis, nil)
        }

        AppLogger.imageEngine.warning(
            "初版成片质检失败，原因：\(initialQualityCheck.issues.map(\.rawValue).joined(separator: ","))；开始一次有边界的针对性重算"
        )

        if initialQualityCheck.issues.contains(.canvasMismatch) {
            throw PhotoProcessingError.qualityValidationFailed("最终画布与原图不一致；拒绝用固定回退配方掩盖输出链错误。")
        }

        do {
            let correctiveRecipe = correctionRecipe(
                from: initialRecipe,
                issues: initialQualityCheck.issues,
                target: target,
                measured: initialQualityCheck.measuredAnalysis,
                colorIntegrity: initialQualityCheck.colorIntegrity
            )
            let correctiveData = try renderer.renderAutomaticEdit(
                from: originalData,
                recipe: correctiveRecipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: adaptiveRegionalTonePlan
            )
            let correctiveRegionalExecutionDetails = renderer.regionalExecutionDetails(
                for: correctiveRecipe,
                analysis: analysis,
                adaptiveRegionalTonePlan: adaptiveRegionalTonePlan
            ) + renderer.adaptiveRegionalExecutionDetails(
                analysis: analysis,
                plan: adaptiveRegionalTonePlan
            )
            let correctiveQualityCheck = try qualityService
                .check(
                    originalData: originalData,
                    editedData: correctiveData,
                    sourceAnalysis: analysis,
                    expectedRegions: expectedRegions,
                    regionalExecutionDetails: correctiveRegionalExecutionDetails,
                    intentionalNeutralToneRegions: adaptiveRegionalTonePlan?
                        .intentionalNeutralToneRegions ?? []
                )
                .applyingFallback()
            logQualityEvidence(
                label: "正式B一次性修正版",
                quality: correctiveQualityCheck,
                sourceAverageLuminance: analysis.averageLuminance,
                recipe: correctiveRecipe,
                regionalExecutionDetails: correctiveRegionalExecutionDetails
            )

            if correctiveQualityCheck.status.isBetter(than: initialQualityCheck.status) {
                AppLogger.imageEngine.warning("针对性重算结果更可靠，采用修正版成片；不再继续循环调整")
                return (
                    correctiveData,
                    correctiveQualityCheck,
                    correctiveRecipe,
                    adaptiveRegionalTonePlan,
                    analysis,
                    "V7 一次性修正：" + initialQualityCheck.issues.map(\.rawValue).joined(separator: ",")
                )
            }

            AppLogger.imageEngine.error("初版与一次针对性重算均未通过质量验证，拒绝把异常图片标记为 AI 成片")
            let reason = correctiveQualityCheck.issues.map(\.rawValue).joined(separator: ",")
            throw PhotoProcessingError.formalBRejected(
                reason,
                RejectedFormalBEvidence(
                    candidateImageData: correctiveData,
                    recipe: correctiveRecipe,
                    initialQualityCheck: initialQualityCheck,
                    finalQualityCheck: correctiveQualityCheck,
                    analysis: analysis,
                    regionalExecutionDetails: correctiveRegionalExecutionDetails,
                    rejectionReason: reason
                )
            )
        } catch {
            if let processingError = error as? PhotoProcessingError { throw processingError }
            AppLogger.imageEngine.error("针对性重算失败，拒绝输出异常成片：\(error.localizedDescription)")
            throw PhotoProcessingError.safeFallbackFailed(error.localizedDescription)
        }
    }

    /// Fault-specific render correction. Creative differences from A (skin or
    /// neutral colour, global warmth, saturation, low-key tone) are evidence,
    /// not failure reasons and therefore never attenuate the recipe here.
    /// Only measured endpoint, noise, detail or mask-boundary faults modify the
    /// operator that can cause that fault.
    func correctionRecipe(
        from original: AutomaticEditingRecipe,
        issues: [QualityIssue],
        target: AdaptivePhotographyTarget,
        measured: PhotoAnalysis,
        colorIntegrity: ColorIntegrityMetrics = .neutral
    ) -> AutomaticEditingRecipe {
        var recipe = original
        let set = Set(issues)
        _ = colorIntegrity

        if !set.isDisjoint(with: [.possibleRenderFallback, .insufficientProcessingImpact]) {
            let luminanceResidual = target.luminance - measured.averageLuminance
            let contrastResidual = target.contrast - measured.contrastRange
            let saturationResidual = target.saturation - measured.averageSaturation
            recipe.exposureEV += log2(max(target.luminance, 0.001) / max(measured.averageLuminance, 0.001))
            recipe.contrast *= target.contrast / max(measured.contrastRange, 0.001)
            recipe.toneCurveAmount += abs(contrastResidual) / max(target.contrast, 0.001)
            recipe.localContrastAmount += max(0, contrastResidual) / max(target.contrast, 0.001)
            recipe.saturation *= target.saturation / max(measured.averageSaturation, 0.001)
            recipe.vibrance += saturationResidual
        }

        if !set.isDisjoint(with: [.crushedShadows, .abnormalBlackCoverage]) {
            let shadowResidual = max(0, measured.shadowRatio - target.shadowRatio)
            recipe.shadowAmount += shadowResidual
            recipe.shadowRollOff += shadowResidual
            recipe.shadowZoneExposureEV += log2(
                max(target.luminanceMinimum, 0.001) / max(measured.averageLuminance, 0.001)
            )
            if set.contains(.abnormalBlackCoverage) { recipe.blackPoint = 0 }
        }

        if !set.isDisjoint(with: [.clippedHighlights, .expandedPureWhite, .excessiveHighlightSpread]) {
            let highlightResidual = max(0, measured.highlightRatio - target.highlightRatio)
            recipe.highlightAmount -= highlightResidual
            recipe.highlightRollOff += highlightResidual
            recipe.highlightZoneExposureEV += log2(
                max(target.luminanceMaximum, 0.001) / max(measured.averageLuminance, 0.001)
            )
            recipe.whitePoint -= highlightResidual
            recipe.bloomIntensity = 0
            recipe.halationIntensity = 0
        }

        if set.contains(.localMaskBoundaryArtifact) {
            recipe.skyExposureEV = 0
            recipe.skyHighlightAmount = 1
            recipe.skySaturation = 1
        }

        if set.contains(.amplifiedNoise) {
            recipe.noiseReductionAmount += measured.noiseEstimate
            recipe.sharpeningAmount = 0
            recipe.grainAmount = 0
        }

        if set.contains(.overprocessedDetail) { recipe.sharpeningAmount = 0 }

        return recipe.clamped()
    }

    private func logQualityEvidence(
        label: String,
        quality: QualityCheckResult,
        sourceAverageLuminance: Float,
        recipe: AutomaticEditingRecipe,
        regionalExecutionDetails: [String]
    ) {
        let color = quality.colorIntegrity
        let issues = quality.issues.map(\.rawValue).joined(separator: ",")
        let regions = regionalExecutionDetails.joined(separator: "；")
        AppLogger.imageEngine.info(
            "\(label, privacy: .public)：status=\(quality.status.rawValue, privacy: .public) issues=[\(issues, privacy: .public)] sourceLuminance=\(sourceAverageLuminance) editedLuminance=\(quality.measuredAnalysis.averageLuminance) measuredNeutralCoverage=\(color.protectedNeutralCoverage) measuredNeutralShift=\(color.protectedNeutralLuminanceShift) intentionalToneCoverage=\(color.intentionalToneNeutralCoverage) intentionalToneShift=\(color.intentionalToneNeutralLuminanceShift) note=neutral_and_skin_metrics_do_not_limit_photography regions=[\(regions, privacy: .public)] recipe=\(recipe.traceSummary, privacy: .public)"
        )
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int {
        Int((seconds * 1_000).rounded())
    }

    static func memoryFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : nil
    }

    private static func memorySummary(start: UInt64?, end: UInt64?) -> String {
        guard let start, let end else { return "分析到最终成片 · 内存指标不可用" }
        let megabyte = 1_048_576.0
        let delta = Double(Int64(end) - Int64(start)) / megabyte
        return String(
            format: "分析到最终成片 · 物理占用 %.1f MB · 变化 %+.1f MB",
            Double(end) / megabyte,
            delta
        )
    }
}

private struct ReferenceValidationCandidateResult {
    let preview: ProcessingStagePreview?
    let details: [String]
    let stage: ProcessingStageRecord
}

private struct IsolatedDiagnosticCandidateResult {
    let preview: ProcessingStagePreview?
    let details: [String]
    let stage: ProcessingStageRecord
    let parameterLifecycle: [PhotographyRecipeLifecycleSnapshot]

    init(
        preview: ProcessingStagePreview?,
        details: [String],
        stage: ProcessingStageRecord,
        parameterLifecycle: [PhotographyRecipeLifecycleSnapshot] = []
    ) {
        self.preview = preview
        self.details = details
        self.stage = stage
        self.parameterLifecycle = parameterLifecycle
    }
}

private struct AestheticExperimentCandidateResult {
    let identifier: String
    let displayName: String
    let result: IsolatedDiagnosticCandidateResult
}

private struct AutomaticDirectorV2RenderedCandidate {
    let plan: PhotographyCandidatePlanV2
    let preview: ProcessingStagePreview
    let quality: QualityCheckResult
    let impacts: [PhotographyRegionImpact]
    let selectorEvidence: PhotographyRenderedCandidateEvidenceV2
    let durationMilliseconds: Int
    let executionDetails: [String]
}

private struct AutomaticDirectorV2ValidationResult {
    let previews: [ProcessingStagePreview]
    let evidence: [DiagnosticCandidateEvidence]
    let details: [String]
    let stage: ProcessingStageRecord
}

enum PhotoProcessingError: LocalizedError {
    case qualityValidationFailed(String)
    case formalBRejected(String, RejectedFormalBEvidence)
    case safeFallbackFailed(String)
    case candidateEvaluationFailed(String)

    var errorDescription: String? {
        switch self {
        case .qualityValidationFailed(let issues):
            return "AI 成片未通过质量检查（\(issues)），已保留原图且未输出异常成片。"
        case .formalBRejected(let issues, _):
            return "AI 成片未通过质量检查（\(issues)），已保留原图；内部构建可导出 rejected 候选证据。"
        case .safeFallbackFailed(let reason):
            return "安全处理失败（\(reason)），已保留原图。"
        case .candidateEvaluationFailed(let reason):
            return "候选摄影方案评估失败（\(reason)），已保留原图。"
        }
    }
}

