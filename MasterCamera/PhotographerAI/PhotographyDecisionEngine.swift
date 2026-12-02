import Foundation

final class PhotographyDecisionEngine {
    func makeDecision(
        for analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        targetProfile: PhotographyTargetProfile? = nil,
        structuredDiagnosis: StructuredPhotographyDiagnosis? = nil,
        enableMeasuredAestheticPlanning: Bool = false
    ) -> PhotographyDecision {
        let strategy = SceneStrategy.choose(for: analysis, problems: problems)
        let context = analysis.photographyContext
        let planningProfile = targetProfile ?? (
            enableMeasuredAestheticPlanning
                ? PhotographyTargetProfile.measuredCinematicDiagnostic(
                    analysis: analysis,
                    problems: problems
                )
                : nil
        )
        let resolvedStructuredDiagnosis = enableMeasuredAestheticPlanning
            ? (structuredDiagnosis ?? PhotoProblemDetector().structuredDiagnosis(
                in: analysis,
                report: problems
            ))
            : structuredDiagnosis
        let aestheticPlan = planningProfile.flatMap { profile in
            (profile.referenceApplied || enableMeasuredAestheticPlanning)
                ? AestheticPhotographyPlanner().makePlan(
                    analysis: analysis,
                    problems: problems,
                    targetProfile: profile,
                    structuredDiagnosis: resolvedStructuredDiagnosis
                )
                : nil
        }
        let adaptiveSolution = AdaptivePhotographyParameterSolver().solve(
            analysis: analysis,
            problems: problems,
            targetProfile: planningProfile,
            aestheticPlan: aestheticPlan
        )
        // The adaptive solver is the sole source of creative/technical parameters.
        // Legacy scene methods remain below only for source compatibility and are
        // deliberately not called from the production path.
        var recipe = adaptiveSolution.recipe
        var actions = adaptiveSolution.actions
        var lifecycle: [PhotographyRecipeLifecycleSnapshot] = [
            lifecycleSnapshot(stage: "solverOutput", recipe: recipe, previous: nil)
        ]
        var previousRecipe = recipe
        applyExecutionAvailability(
            analysis: analysis,
            recipe: &recipe,
            actions: &actions
        )
        lifecycle.append(lifecycleSnapshot(stage: "executionAvailability", recipe: recipe, previous: previousRecipe))
        previousRecipe = recipe
        enforcePortraitProtection(analysis: analysis, recipe: &recipe, actions: &actions)
        lifecycle.append(lifecycleSnapshot(stage: "portraitProtection", recipe: recipe, previous: previousRecipe))

        if actions.isEmpty {
            actions.append(
                PhotographyAction(
                    title: "执行逐图摄影表达",
                    reason: "技术曝光正常不等于摄影表达完成；参数来自当前像素目标与实际渲染反馈。"
                )
            )
        }

        let finalRecipe = recipe.clamped()
        lifecycle.append(lifecycleSnapshot(stage: "finalProductBounds", recipe: finalRecipe, previous: recipe))
        let adaptiveRegionalTonePlan = enableMeasuredAestheticPlanning
            ? AdaptiveRegionalTonePlanner().makePlan(
                analysis: analysis,
                target: adaptiveSolution.target,
                aestheticPlan: aestheticPlan
            )
            : nil
        return PhotographyDecision(
            targetProfileIdentifier: planningProfile?.hypothesisIdentifier ?? "adaptive-technical-baseline",
            sceneStrategy: strategy,
            context: context,
            aestheticTarget: aestheticPlan == nil ? .neutral : .measuredHarmony,
            adaptiveTarget: adaptiveSolution.target,
            intent: aestheticPlan?.primaryObjective
                ?? "依据当前照片测量结果生成专属摄影目标与参数，不按场景加载预设。",
            actions: actions,
            treatmentPlan: treatmentPlan(
                analysis: analysis,
                context: context,
                target: adaptiveSolution.target,
                recipe: finalRecipe
            ),
            recipe: finalRecipe,
            parameterEvidence: adaptiveSolution.parameterEvidence.map {
                $0.refreshingActualValue(from: finalRecipe)
            },
            recipeLifecycle: lifecycle,
            aestheticPlan: aestheticPlan,
            adaptiveRegionalTonePlan: adaptiveRegionalTonePlan
        )
    }

    private func lifecycleSnapshot(
        stage: String,
        recipe: AutomaticEditingRecipe,
        previous: AutomaticEditingRecipe?
    ) -> PhotographyRecipeLifecycleSnapshot {
        PhotographyRecipeLifecycleSnapshot(
            stage: stage,
            recipeSummary: recipe.traceSummary,
            changes: previous.map { recipe.lifecycleChanges(from: $0) } ?? ["initialSolverOutput"]
        )
    }

    /// Missing labels or semantic masks only disable the corresponding semantic
    /// local operation. They must never attenuate global pixel-driven tone,
    /// curves, HSL or colour grading.
    private func applyExecutionAvailability(
        analysis: PhotoAnalysis,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        switch analysis.sceneRecognitionDiagnostics.status {
        case .failed:
            actions.append(PhotographyAction(
                title: "场景标签失败：继续执行像素测量决策",
                reason: analysis.sceneRecognitionDiagnostics.reason
                    ?? "标签不可用不改变全局参数空间；只是不宣称对象身份或执行无蒙版的对象局部处理。"
            ))
        case .uncertain:
            actions.append(PhotographyAction(
                title: "场景标签不确定：由像素证据继续规划",
                reason: analysis.sceneRecognitionDiagnostics.reason
                    ?? "场景标签不参与参数幅度求解；直方图、颜色范围和空间测量继续生成完整目标。"
            ))
        case .recognized, .notEvaluated:
            break
        }

        switch analysis.segmentationDiagnostics.status {
        case .failed, .noUsableRegion:
            recipe.skyExposureEV = 0
            recipe.skyHighlightAmount = 1
            recipe.skySaturation = 1
            actions.append(PhotographyAction(
                title: "局部分割降级：改用亮度蒙版",
                reason: analysis.segmentationDiagnostics.reason
                    ?? "没有可靠区域蒙版，因此不宣称完成天空、道路、植被、水面或建筑独立精修。"
            ))
        case .available, .notEvaluated:
            break
        }
    }

    /// Historical coordination implementation retained only so old diagnostic
    /// records can still be decoded. It contains aesthetic caps and must never
    /// re-enter formal B after PT-PARAMETER-FREEDOM-001.
    @available(*, unavailable, message: "PT-PARAMETER-FREEDOM-001 removed the legacy capped coordination mode from formal B")
    private func applyCoordinationMode(
        analysis: PhotoAnalysis,
        context: PhotographyContext,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        let priority = analysis.subjectPriorityProfile
        if priority.mode == .primarySubject, analysis.containsPersonEvidence {
            actions.append(PhotographyAction(
                title: "人物主体模式：交由严格人物保护链",
                reason: "可靠整人物蒙版建立人物与环境关系，但禁止人脸专属提亮、美颜、几何或生成式修改。"
            ))
            return
        }
        if priority.mode == .primarySubject,
           !analysis.containsPersonEvidence,
           let subjectStatistics = analysis.nonPersonPrimarySubjectStatistics {
            let subjectDeficit = max(0, analysis.averageLuminance - subjectStatistics.averageLuminance)
            let requestedLift = min(0.11, 0.035 + subjectDeficit * 0.28)
            recipe.subjectExposureEV = max(recipe.subjectExposureEV, requestedLift)
            recipe.localContrastAmount = min(
                0.115,
                max(recipe.localContrastAmount, analysis.noiseEstimate > 0.22 ? 0.055 : 0.075)
            )
            recipe.backgroundSeparation = min(0.095, max(recipe.backgroundSeparation, 0.045))
            actions.append(PhotographyAction(
                title: "主体优先模式：显著主体进入真实局部渲染",
                reason: String(
                    format: "主体置信度 %.0f%%、覆盖 %.1f%%；按主体实测亮度、色彩和局部对比生成独立蒙版参数，同时轻度降低背景竞争。",
                    priority.confidence * 100,
                    analysis.salientSubjectCoverage * 100
                )
            ))
            return
        }

        let reliableRegionCount = [
            analysis.skyMask,
            analysis.groundMask,
            analysis.vegetationMask,
            analysis.waterMask,
            analysis.architectureMask
        ].compactMap { mask -> NormalizedPhotoMask? in
            guard let mask, mask.isValid, mask.activeCoverage >= 0.004, mask.activeCoverage <= 0.86 else {
                return nil
            }
            return mask
        }.count
        guard reliableRegionCount > 0 else {
            actions.append(PhotographyAction(
                title: "整图协调降级：仅使用实测影调",
                reason: "没有可靠单一主体或语义区域蒙版，只执行直方图、曲线、白平衡与亮度蒙版处理。"
            ))
            return
        }

        if analysis.contrastProfile == .flat {
            recipe.toneCurveAmount = min(0.5, max(recipe.toneCurveAmount, 0.28))
            recipe.localContrastAmount = min(0.1, max(recipe.localContrastAmount, 0.065))
        } else if analysis.contrastProfile == .highContrast {
            recipe.contrast = min(recipe.contrast, 1.02)
            recipe.shadowRollOff = max(recipe.shadowRollOff, 0.22)
            recipe.highlightRollOff = max(recipe.highlightRollOff, 0.28)
        }
        if analysis.averageSaturation < 0.32 {
            recipe.vibrance = min(0.18, max(recipe.vibrance, 0.075))
        }
        recipe.colorGradeIntensity = min(0.2, max(recipe.colorGradeIntensity, 0.1))
        recipe.luminanceMaskStrength = min(0.76, max(recipe.luminanceMaskStrength, 0.36))
        actions.append(PhotographyAction(
            title: "整图协调模式：区域关系共同驱动成片",
            reason: "主体证据不足；以 \(reliableRegionCount) 个可靠区域协调天空高光、植被层次、地面引导和背景竞争，而不是回退到极弱全局轻调。Scene Profile：\(context.sceneProfile.weightSummary)"
        ))
    }

    /// Portrait authenticity prohibits face-specific beauty and reconstruction.
    /// It does not protect source skin colour or attenuate normal photography.
    private func enforcePortraitProtection(
        analysis: PhotoAnalysis,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        guard analysis.containsPersonEvidence else { return }

        recipe.faceExposureEV = 0
        recipe.skinTextureProtection = 0

        actions.append(
            PhotographyAction(
                title: "执行最高优先级人物保护",
                reason: "禁止人脸专属美颜、几何变形、修复、重建和生成式修改；正常曝光、曲线、白平衡、HSL、分级和细节处理完整作用于整幅照片。"
            )
        )
    }

    /// Keeps white/grey materials and the source-relative skin relationship neutral.
    /// This is deliberately applied after scene styling so a style cannot re-introduce
    /// the orange skin, cyan sky or yellow-green neutral drift found in V8.1 captures.
    @available(*, unavailable, message: "PT-PARAMETER-FREEDOM-001 removed source-similarity colour guards from formal B")
    private func applyColorIntegrityGuards(
        analysis: PhotoAnalysis,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        let context = analysis.photographyContext
        let isOvercast = context.lightingConditions.contains(.overcast)
        let neutralArchitecture = (analysis.architectureStatistics?.averageSaturation ?? 1) < 0.18
            && (analysis.architectureMask?.activeCoverage ?? 0) >= 0.08
        let neutralDominant = analysis.averageSaturation < 0.2 || neutralArchitecture

        if isOvercast {
            let neutralCoverage = analysis.architectureMask?.activeCoverage ?? 0
            recipe.temperatureShift = recipe.temperatureShift.clamped(to: -25...25)
            recipe.tintShift = recipe.tintShift.clamped(to: -1.5...1.5)
            if recipe.cinematicColorGradeMode == .measuredCoolCinematic {
                // PT-AESTHETIC-012: a low-chroma overcast sky is not evidence for
                // blue-sky saturation, but it also must not cancel a measured
                // cool-grey shadow/midtone relationship. Protect bright neutrals
                // locally and keep the grade within bounded diagnostic limits.
                recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.56)
                recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.46)
                recipe.midtoneCoolAmount = min(recipe.midtoneCoolAmount, 0.34)
                recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.02)
                recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.025)
                recipe.neutralHighlightProtection = max(
                    recipe.neutralHighlightProtection,
                    min(0.94, 0.74 + neutralCoverage * 0.35)
                )
                recipe.colorContrast = min(recipe.colorContrast, 0.07)
            } else {
                let gradeLimit: Float = max(0.04, 0.065 - neutralCoverage * 0.06)
                let coolLimit: Float = max(0.012, 0.025 - neutralCoverage * 0.03)
                recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, gradeLimit)
                recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, coolLimit)
                recipe.midtoneCoolAmount = min(recipe.midtoneCoolAmount, coolLimit)
                recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.025)
                recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.03)
                recipe.colorContrast = min(recipe.colorContrast, 0.035)
            }
            recipe.hsl.cyanSaturation = min(0, max(recipe.hsl.cyanSaturation, -0.035))
            recipe.hsl.blueSaturation = min(0, max(recipe.hsl.blueSaturation, -0.035))
            recipe.hsl.greenSaturation = min(0.01, recipe.hsl.greenSaturation)
            recipe.skySaturation = min(recipe.skySaturation, 1)
            recipe.exposureEV = max(recipe.exposureEV, -0.025)
            recipe.rgbCurves.intensity = min(recipe.rgbCurves.intensity, 0.38)
            recipe.tonalColorGrade.shadows.amount = min(
                recipe.tonalColorGrade.shadows.amount,
                0.34
            )
            recipe.tonalColorGrade.midtones.amount = min(
                recipe.tonalColorGrade.midtones.amount,
                0.24
            )
            recipe.tonalColorGrade.highlights.amount = min(
                recipe.tonalColorGrade.highlights.amount,
                0.08
            )
            recipe.tonalColorGrade.neutralChromaProtection = max(
                recipe.tonalColorGrade.neutralChromaProtection,
                0.84
            )
            recipe.tonalColorGrade.highlightNeutralProtection = max(
                recipe.tonalColorGrade.highlightNeutralProtection,
                0.92
            )
            actions.append(PhotographyAction(
                title: "阴天中性色保护",
                reason: "阴天与低色度天空不具备蓝天证据，因此禁止强制青蓝或暖黄分离，只保留动态范围、结构和局部层次。"
            ))
        }

        if neutralDominant {
            recipe.temperatureShift = recipe.temperatureShift.clamped(to: -45...45)
            recipe.tintShift = recipe.tintShift.clamped(to: -2.5...2.5)
            recipe.saturation = min(recipe.saturation, 1.005)
            recipe.vibrance = min(recipe.vibrance, 0.075)
            if recipe.cinematicColorGradeMode == .measuredCoolCinematic {
                recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.48)
                recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.40)
                recipe.midtoneCoolAmount = min(recipe.midtoneCoolAmount, 0.28)
                recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.02)
                recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.025)
                recipe.neutralHighlightProtection = max(recipe.neutralHighlightProtection, 0.82)
                recipe.colorContrast = min(recipe.colorContrast, 0.065)
            } else {
                recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.09)
                recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.04)
                recipe.midtoneCoolAmount = min(recipe.midtoneCoolAmount, 0.035)
                recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.035)
                recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.045)
                recipe.colorContrast = min(recipe.colorContrast, 0.045)
            }
            recipe.rgbCurves.intensity = min(recipe.rgbCurves.intensity, 0.42)
            recipe.tonalColorGrade.neutralChromaProtection = max(
                recipe.tonalColorGrade.neutralChromaProtection,
                0.82
            )
            recipe.tonalColorGrade.highlightNeutralProtection = max(
                recipe.tonalColorGrade.highlightNeutralProtection,
                0.92
            )
            actions.append(PhotographyAction(
                title: "白色与灰色材质保护",
                reason: "画面包含大面积低色度或建筑中性色，限制全局色偏，避免白车、灰墙和阴天天空被染色。"
            ))
        }
    }

    private func treatmentPlan(
        analysis: PhotoAnalysis,
        context: PhotographyContext,
        target: AdaptivePhotographyTarget,
        recipe: AutomaticEditingRecipe
    ) -> PhotographyTreatmentPlan {
        var regions = [
            RegionalTreatment(
                region: .global,
                objective: "依据当前照片测量完成曝光、动态范围、白平衡、曲线和全图色彩关系的整体制作。"
            )
        ]
        func usable(_ mask: NormalizedPhotoMask?) -> Bool {
            guard let mask, mask.isValid else { return false }
            return mask.activeCoverage >= 0.004 && mask.activeCoverage <= 0.86
        }

        if usable(analysis.skyMask),
           abs(recipe.skyExposureEV) > 0.001
                || recipe.skyHighlightAmount < 0.999
                || abs(recipe.skySaturation - 1) > 0.001 {
            regions.append(RegionalTreatment(
                region: .sky,
                objective: "只在可靠天空蒙版内恢复高光、云层和色彩层次。"
            ))
        }
        let measuredRegions: [(TreatmentRegion, String)] = [
                (.subject, "围绕可靠显著主体建立局部明暗、色彩分离和材质层次，不把背景元素一并强化。"),
                (.ground, "在道路与地面蒙版内恢复可用阴影并建立材质层次。"),
                (.vegetation, "在植被蒙版内按区域实测调整绿黄关系，不用全图增绿或增黄。"),
                (.water, "在水面蒙版内控制高光、色彩与局部对比，保留真实反射。"),
                (.architecture, "在建筑与室内结构蒙版内控制光源并增强线条和材质，不影响人物。")
        ]
        for (region, objective) in measuredRegions {
                guard let adjustment = RegionalPixelAdjustment.make(
                    region: region,
                    analysis: analysis,
                    recipe: recipe
                ) else { continue }
                regions.append(RegionalTreatment(
                    region: region,
                    objective: objective,
                    reason: adjustment.reason,
                    parameters: adjustment.traceSummary,
                    maximumSafeAdjustment: "仅受有限数值、颜色空间、蒙版可用性和渲染器数学定义域约束。",
                    confidence: adjustment.confidence,
                    fallback: adjustment.fallback
                ))
        }
        if analysis.containsPersonEvidence, analysis.personMask?.isValid == true {
            regions.append(RegionalTreatment(
                region: .person,
                objective: "以整个人物蒙版协调人物与环境明暗，不单独改脸、不改变外貌。"
            ))
            if recipe.backgroundSeparation > 0.001 {
                regions.append(RegionalTreatment(
                    region: .background,
                    objective: "在人物外区域建立空间层次，不对人物区域做变相美颜。"
                ))
            }
        }

        let lighting = context.lightingConditions.map(\.rawValue).joined(separator: ",")
        return PhotographyTreatmentPlan(
            finalLook: "按逐图目标协调影调、色彩和区域关系：\(target.summaryText)",
            lightingDesign: "\(context.lightDirection.rawValue) · \(lighting.isEmpty ? "unclassified" : lighting)",
            regionalTreatments: regions,
            portraitProtection: analysis.containsPersonEvidence ? .strict : .inactive
        )
    }

    @available(*, unavailable, message: "PT-PARAMETER-FREEDOM-001 removed the legacy conservative context strategy from formal B")
    private func applyContextStrategy(
        context: PhotographyContext,
        analysis: PhotoAnalysis,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        let recoverableHighlights = max(0, analysis.highlightRatio - analysis.whiteRatio)
        let recoverableShadows = max(0, analysis.shadowRatio - analysis.blackRatio)

        switch context.style {
        case .blueHour:
            let coolEvidence = min(1, max(0, (analysis.blueAverage - analysis.redAverage) * 5))
            recipe.saturation = min(recipe.saturation, 1.0)
            recipe.vibrance = min(recipe.vibrance, 0.1 + coolEvidence * 0.025)
            recipe.hsl.cyanSaturation = min(recipe.hsl.cyanSaturation, -0.02 - coolEvidence * 0.045)
            recipe.hsl.blueSaturation = min(recipe.hsl.blueSaturation, -0.015 - coolEvidence * 0.035)
            recipe.hsl.orangeSaturation = max(recipe.hsl.orangeSaturation, 0.01)
            recipe.highlightAmount = min(recipe.highlightAmount, 0.62 - recoverableHighlights * 0.3)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.1)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.07)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.12)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.22)
        case .goldenHour:
            let warmEvidence = min(1, max(0, (analysis.redAverage - analysis.blueAverage) * 5))
            recipe.temperatureShift += 35 + 70 * warmEvidence
            recipe.hsl.orangeSaturation = min(0.08, recipe.hsl.orangeSaturation + 0.015 + warmEvidence * 0.025)
            recipe.highlightAmount = min(recipe.highlightAmount, 0.66 - recoverableHighlights * 0.32)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.18)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.06)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.12)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.24)
        case .commercialPortrait, .environmentalPortrait:
            recipe.skinTextureProtection = max(recipe.skinTextureProtection, 0.68)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.055)
            recipe.sharpeningAmount = min(recipe.sharpeningAmount, 0.1)
            recipe.localContrastAmount = min(recipe.localContrastAmount, 0.09)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.12)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.18)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.22)
        case .interiorAtmosphere:
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, analysis.mixedLightScore > 0.18 ? 0.16 : 0.22)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.035)
            recipe.hsl.cyanSaturation = min(recipe.hsl.cyanSaturation, -0.035)
            recipe.hsl.blueSaturation = min(recipe.hsl.blueSaturation, -0.025)
            recipe.shadowAmount = max(recipe.shadowAmount, min(0.3, recoverableShadows * 0.55))
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.1)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.15)
        case .urbanArchitecture:
            let safeDetail = max(0, analysis.detailScore - analysis.noiseEstimate)
            recipe.localContrastAmount = min(0.12, max(recipe.localContrastAmount, 0.045 + safeDetail * 0.16))
            recipe.sharpeningAmount = min(0.11, max(recipe.sharpeningAmount, 0.055 + safeDetail * 0.12))
            if analysis.highlightSourceCount > 0 {
                recipe.bloomIntensity = min(recipe.bloomIntensity, 0.003)
                recipe.halationIntensity = min(recipe.halationIntensity, 0.001)
                recipe.highlightGlowThreshold = max(recipe.highlightGlowThreshold, 0.965)
            }
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.2)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.06)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.1)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.14)
        case .professionalLandscape:
            if analysis.skyMask?.isValid == true {
                recipe.skyExposureEV = min(recipe.skyExposureEV, -min(0.18, recoverableHighlights * 0.8))
            } else {
                recipe.skyExposureEV = 0
            }
            let vegetationSaturation = analysis.vegetationStatistics?.averageSaturation ?? analysis.averageSaturation
            let skySaturation = analysis.skyStatistics?.averageSaturation ?? analysis.averageSaturation
            recipe.hsl.greenSaturation = max(-0.08, min(recipe.hsl.greenSaturation, vegetationSaturation > 0.38 ? -0.04 : 0.025))
            recipe.hsl.blueSaturation = max(-0.07, min(recipe.hsl.blueSaturation, skySaturation > 0.42 ? -0.035 : 0.035))
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.18)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.07)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.08)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.12)
            if context.sceneFacets.contains(.forest) || context.sceneFacets.contains(.countryRoad) {
                let naturalWarmth = min(1, max(0, (analysis.redAverage - analysis.blueAverage + 0.04) * 4))
                recipe.hsl.yellowSaturation = min(0.07, -0.015 + naturalWarmth * 0.055)
                recipe.hsl.yellowLuminance = min(0.035, naturalWarmth * 0.025)
                recipe.hsl.orangeSaturation = min(0.065, recipe.hsl.orangeSaturation + naturalWarmth * 0.025)
            }
        case .stillLife:
            recipe.localContrastAmount = min(0.11, max(recipe.localContrastAmount, 0.055))
            recipe.sharpeningAmount = min(0.115, max(recipe.sharpeningAmount, 0.065))
            recipe.saturation = min(recipe.saturation, 1.01)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.18)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.04)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.1)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.14)
        case .lifestyle, .naturalDocumentary:
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.14)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.035)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.07)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.09)
        }

        actions.append(PhotographyAction(
            title: "多维摄影语境：\(context.style.rawValue)",
            reason: context.styleReason
        ))
    }

    private func reconcileQualitySignals(
        analysis: PhotoAnalysis,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        let recoverableShadow = max(0, analysis.shadowRatio - analysis.blackRatio)
        recipe.shadowZoneExposureEV = min(
            analysis.semanticScene == .night ? 0.12 : 0.18,
            max(0.025, recoverableShadow * 0.28)
        )
        recipe.highlightZoneExposureEV = -min(0.2, max(0.035, analysis.highlightRatio * 0.9))
        recipe.luminanceMaskStrength = min(
            0.82,
            max(0.3, (recoverableShadow + analysis.highlightRatio) * 1.45)
        )

        if analysis.spatialLuminanceVariance > 0.18 {
            recipe.localContrastAmount = min(recipe.localContrastAmount, 0.1)
            recipe.contrast = min(recipe.contrast, 1.035)
            actions.append(PhotographyAction(
                title: "按空间光比塑造影调",
                reason: "九宫格测光显示局部光比明显，使用亮度蒙版保护亮源并恢复可用阴影，而不是继续增加全局对比度。"
            ))
        }

        if analysis.highlightSourceCount > 0 && analysis.highlightConcentration > 0.28 {
            recipe.highlightZoneExposureEV = min(recipe.highlightZoneExposureEV, -0.1)
            recipe.bloomIntensity = min(recipe.bloomIntensity, 0.004)
            recipe.halationIntensity = min(recipe.halationIntensity, 0.0015)
            recipe.highlightGlowThreshold = max(recipe.highlightGlowThreshold, 0.96)
            actions.append(PhotographyAction(
                title: "保护真实光源形态",
                reason: "检测到集中的高亮光源，优先保留灯具核心和边缘，只允许极弱的高光扩散。"
            ))
        }

        if analysis.noiseEstimate > 0.12 {
            recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, min(0.055, analysis.noiseEstimate * 0.22))
            recipe.sharpeningAmount = min(recipe.sharpeningAmount, 0.09)
            recipe.localContrastAmount = min(recipe.localContrastAmount, 0.09)
            recipe.grainAmount = min(recipe.grainAmount, 0.01)
            actions.append(PhotographyAction(
                title: "按实测高频残差保护细节",
                reason: "画面存在噪点风险，因此限制锐化、清晰度和颗粒，避免把噪点强化成伪纹理。"
            ))
        } else if analysis.detailScore < 0.12 {
            recipe.sharpeningAmount = min(max(recipe.sharpeningAmount, 0.06), 0.12)
        }

        if analysis.mixedLightScore > 0.18 {
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.28)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.12)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.2)
            actions.append(PhotographyAction(
                title: "约束混合光调色",
                reason: "画面同时存在明显冷暖区域，减少统一染色并保留现场光源关系。"
            ))
        }

        if analysis.whiteRatio > 0.025 || analysis.highlightRatio > 0.12 {
            recipe.bloomIntensity = min(recipe.bloomIntensity, 0.006)
            recipe.halationIntensity = min(recipe.halationIntensity, 0.002)
            recipe.highlightGlowThreshold = max(recipe.highlightGlowThreshold, 0.955)
        }

        if analysis.blackRatio > 0.38 && analysis.semanticScene == .night {
            recipe.blackPoint = 0
            recipe.shadowAmount = max(recipe.shadowAmount, 0.18)
            recipe.shadowRollOff = max(recipe.shadowRollOff, 0.24)
            recipe.shadowZoneExposureEV = min(recipe.shadowZoneExposureEV, 0.1)
        }
    }

    private func applyExposureStrategy(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        if problems.contains(.underexposed) {
            if analysis.semanticScene == .night {
                recipe.exposureEV += 0.05
                recipe.shadowAmount = max(recipe.shadowAmount, 0.12)
                recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.04)
            } else {
                recipe.exposureEV += problems.severity(of: .underexposed) == .strong ? 0.18 : 0.14
                recipe.highlightAmount = min(recipe.highlightAmount, 0.86)
                recipe.shadowAmount = max(recipe.shadowAmount, 0.3)
                recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.018)
            }
            actions.append(
                PhotographyAction(
                    title: analysis.semanticScene == .night ? "保留夜景氛围" : "有控制地提亮",
                    reason: analysis.semanticScene == .night
                        ? "画面较暗但属于夜景，只轻提可用暗部并加强降噪，不把夜晚修成白天。"
                        : "画面整体偏暗，适度提亮曝光和阴影，同时避免灰雾感。"
                )
            )
        } else if problems.contains(.overexposed) {
            recipe.exposureEV -= problems.severity(of: .overexposed) == .strong ? 0.14 : 0.1
            recipe.highlightAmount = min(recipe.highlightAmount, 0.5)
            recipe.contrast = max(recipe.contrast, 1.02)
            actions.append(
                PhotographyAction(
                    title: "保护高光",
                    reason: "画面偏亮，应该优先恢复高光细节，而不是继续整体提亮。"
                )
            )
        }

        if problems.contains(.clippedHighlights) {
            recipe.highlightAmount = min(
                recipe.highlightAmount,
                problems.severity(of: .clippedHighlights) == .strong ? 0.42 : 0.58
            )
            actions.append(
                PhotographyAction(
                    title: "恢复亮部过渡",
                    reason: "问题诊断发现高光区域占比偏高，进一步收拢高光，避免天空和灯光失去细节。"
                )
            )
        }

        if problems.contains(.blockedShadows) && analysis.semanticScene != .night {
            recipe.shadowAmount = max(
                recipe.shadowAmount,
                problems.severity(of: .blockedShadows) == .strong ? 0.24 : 0.14
            )
            actions.append(
                PhotographyAction(
                    title: "打开有效暗部",
                    reason: "暗部堵塞比例偏高；只恢复可用层次，夜景和逆光主体仍由场景策略限制强度。"
                )
            )
        }

        if problems.contains(.noiseRisk) {
            recipe.noiseReductionAmount = max(
                recipe.noiseReductionAmount,
                problems.severity(of: .noiseRisk) == .strong ? 0.05 : 0.03
            )
            actions.append(
                PhotographyAction(
                    title: "控制暗部噪点",
                    reason: "问题诊断预判暗部提亮会暴露噪点，因此使用克制降噪并限制锐化。"
                )
            )
        }
    }

    private func applyContrastStrategy(
        problems: PhotoProblemReport,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        if problems.contains(.flatContrast) {
            recipe.contrast += 0.055
            recipe.vibrance += 0.05
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.3)
            recipe.sharpeningAmount += 0.07
            actions.append(
                PhotographyAction(
                    title: "增加层次",
                    reason: "画面层次偏平，适度增加对比和细节会更有立体感。"
                )
            )
        } else if problems.contains(.harshContrast) {
            recipe.contrast -= 0.03
            recipe.highlightAmount = min(recipe.highlightAmount, 0.58)
            recipe.shadowAmount = max(recipe.shadowAmount, 0.12)
            actions.append(
                PhotographyAction(
                    title: "柔化对比",
                    reason: "场景对比已经较强，成片应尽量保留高光和暗部细节。"
                )
            )
        }
    }

    private func applyColorStrategy(
        problems: PhotoProblemReport,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        if problems.contains(.coolCast) {
            recipe.temperatureShift += 140
            actions.append(
                PhotographyAction(
                    title: "校正偏冷色温",
                    reason: "问题诊断确认冷色不是当前场景的合理氛围，轻微提高色温而不增加全局饱和度。"
                )
            )
        } else if problems.contains(.warmCast) {
            recipe.temperatureShift -= 80
            recipe.saturation -= 0.008
            actions.append(
                PhotographyAction(
                    title: "控制暖色偏移",
                    reason: "问题诊断确认暖色不是日落或食物的记忆色，轻微回正色温，避免黄色滤镜感。"
                )
            )
        } else if problems.contains(.greenCast) {
            recipe.tintShift += 5
            recipe.saturation -= 0.01
            actions.append(
                PhotographyAction(
                    title: "控制偏绿",
                    reason: "问题诊断排除自然风景记忆色后确认偏绿，向洋红方向轻微校正。"
                )
            )
        }

        if problems.contains(.oversaturated) {
            recipe.saturation = min(recipe.saturation, 0.96)
            recipe.vibrance = min(recipe.vibrance, 0.04)
            actions.append(
                PhotographyAction(
                    title: "恢复真实色彩",
                    reason: "原片平均饱和度过高，降低全局饱和度并限制后续自然饱和增强。"
                )
            )
        }
    }

    @available(*, unavailable, message: "PT-PARAMETER-FREEDOM-001 permits only renderer/math safety boundaries in formal B")
    private func applyProblemSafetyLimits(
        problems: PhotoProblemReport,
        recipe: inout AutomaticEditingRecipe
    ) {
        if problems.contains(.clippedHighlights) {
            recipe.highlightAmount = min(recipe.highlightAmount, 0.58)
            recipe.bloomIntensity = min(recipe.bloomIntensity, 0.008)
            recipe.halationIntensity = min(recipe.halationIntensity, 0.003)
            recipe.highlightGlowThreshold = max(recipe.highlightGlowThreshold, 0.95)
        }

        if problems.contains(.oversaturated) {
            recipe.saturation = min(recipe.saturation, 0.96)
            recipe.vibrance = min(recipe.vibrance, 0.04)
        }

        if problems.contains(.noiseRisk) {
            recipe.sharpeningAmount = min(recipe.sharpeningAmount, 0.1)
            recipe.localContrastAmount = min(recipe.localContrastAmount, 0.12)
            recipe.grainAmount = min(recipe.grainAmount, 0.014)
        }
    }

    private func applyCinematicStrategy(
        analysis: PhotoAnalysis,
        strategy: SceneStrategy,
        problems: PhotoProblemReport,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        let intensity: CinematicIntensity
        switch strategy {
        case .portrait, .backlitPortrait, .food:
            intensity = .natural
        case .general:
            let isAlreadyBalanced = problems.isEmpty
                && analysis.exposureProfile == .balanced
                && analysis.contrastProfile == .balanced
            intensity = isAlreadyBalanced ? .natural : .standard
        case .night, .street:
            intensity = .standard
        case .sunset:
            intensity = analysis.contrastRange > 0.48 ? .dramatic : .standard
        case .highContrast:
            intensity = problems.contains(.clippedHighlights) ? .standard : .dramatic
        default:
            intensity = .standard
        }
        recipe.cinematicIntensity = intensity

        switch intensity {
        case .natural:
            recipe.shadowRollOff = max(recipe.shadowRollOff, 0.1)
            recipe.lowerMidtoneLift = max(recipe.lowerMidtoneLift, 0.004)
            recipe.upperMidtoneSeparation = max(recipe.upperMidtoneSeparation, 0.008)
            recipe.highlightRollOff = max(recipe.highlightRollOff, 0.12)
            recipe.whitePoint = min(recipe.whitePoint, 0.995)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.1)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.04)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.04)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.05)
            recipe.colorContrast = min(recipe.colorContrast, 0.05)
            recipe.bloomIntensity = min(recipe.bloomIntensity, 0.002)
            recipe.backgroundSeparation = min(recipe.backgroundSeparation, analysis.containsFaces ? 0.045 : 0.025)
        case .standard:
            recipe.shadowRollOff = max(recipe.shadowRollOff, 0.22)
            recipe.lowerMidtoneLift = max(recipe.lowerMidtoneLift, 0.007)
            recipe.midtoneBias = max(recipe.midtoneBias, 0.002)
            recipe.upperMidtoneSeparation = max(recipe.upperMidtoneSeparation, 0.016)
            recipe.highlightRollOff = max(recipe.highlightRollOff, 0.28)
            recipe.whitePoint = min(recipe.whitePoint, 0.988)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.18)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.09)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.08)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.11)
            recipe.colorContrast = min(recipe.colorContrast, 0.09)
            recipe.bloomIntensity = min(recipe.bloomIntensity, 0.004)
            recipe.halationIntensity = min(recipe.halationIntensity, 0.0015)
            recipe.grainAmount = min(recipe.grainAmount, 0.006)
            recipe.backgroundSeparation = min(recipe.backgroundSeparation, 0.065)
        case .dramatic:
            recipe.shadowRollOff = max(recipe.shadowRollOff, 0.36)
            recipe.lowerMidtoneLift = min(recipe.lowerMidtoneLift, -0.005)
            recipe.midtoneBias = min(recipe.midtoneBias, -0.008)
            recipe.upperMidtoneSeparation = max(recipe.upperMidtoneSeparation, 0.045)
            recipe.highlightRollOff = max(recipe.highlightRollOff, 0.58)
            recipe.whitePoint = min(recipe.whitePoint, 0.965)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.28)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.16)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.12)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.2)
            recipe.colorContrast = min(recipe.colorContrast, 0.16)
            recipe.bloomIntensity = min(recipe.bloomIntensity, 0.007)
            recipe.halationIntensity = min(recipe.halationIntensity, 0.003)
            recipe.grainAmount = min(recipe.grainAmount, 0.012)
            recipe.backgroundSeparation = min(recipe.backgroundSeparation, 0.09)
        }

        switch strategy {
        case .night, .street, .lowLight:
            recipe.cinematicToneStyle = .lowKey
            recipe.shadowRollOff = min(recipe.shadowRollOff, 0.3)
            recipe.lowerMidtoneLift = max(recipe.lowerMidtoneLift, 0.018)
            recipe.midtoneBias = max(recipe.midtoneBias, 0)
            recipe.highlightRollOff = min(recipe.highlightRollOff, 0.44)
            recipe.whitePoint = max(recipe.whitePoint, 0.98)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.2)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.38)
            recipe.highlightGlowThreshold = 0.94
            recipe.bloomIntensity = analysis.highlightRatio > 0.012
                ? min(max(recipe.bloomIntensity, 0.008), 0.012)
                : 0
            recipe.halationIntensity = analysis.highlightRatio > 0.012
                ? min(recipe.halationIntensity, 0.004)
                : 0
            recipe.vignetteIntensity = min(recipe.vignetteIntensity, 0.035)
        case .portrait, .food, .outdoor, .brightOutdoor:
            recipe.cinematicToneStyle = .bright
            recipe.halationIntensity = min(recipe.halationIntensity, 0.012)
        case .indoor, .workspace, .architecture:
            recipe.cinematicToneStyle = .natural
            recipe.shadowRollOff = min(recipe.shadowRollOff, 0.3)
            recipe.upperMidtoneSeparation = min(recipe.upperMidtoneSeparation, 0.02)
            recipe.highlightRollOff = min(recipe.highlightRollOff, 0.4)
            recipe.whitePoint = max(recipe.whitePoint, 0.982)
            recipe.highlightGlowThreshold = 0.96
            recipe.bloomIntensity = min(recipe.bloomIntensity, 0.004)
            recipe.halationIntensity = 0
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.08)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.3)
            recipe.localContrastAmount = min(recipe.localContrastAmount, 0.16)
        case .landscape, .sunset, .backlitPortrait, .flatScene, .highContrast, .general:
            recipe.cinematicToneStyle = .natural
        }

        if analysis.averageSaturation > 0.52 || problems.contains(.oversaturated) {
            recipe.colorContrast = min(recipe.colorContrast, 0.16)
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.4)
        }

        actions.append(
            PhotographyAction(
                title: intensity.title,
                reason: "根据场景、动态范围和原片质量自动选择电影强度，并驱动七段影调、三段色彩、空间层次与可选镜头特征。"
            )
        )
    }

    private func applySkyStrategy(
        analysis: PhotoAnalysis,
        strategy: SceneStrategy,
        problems: PhotoProblemReport,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        guard analysis.skyMask?.isValid == true else { return }

        let context = analysis.photographyContext
        let skyStatistics = analysis.skyStatistics
        let skyHighlightRatio = skyStatistics?.highlightRatio ?? analysis.highlightRatio
        let skyContrast = skyStatistics?.contrastRange ?? analysis.contrastRange
        let skySaturation = skyStatistics?.averageSaturation ?? analysis.averageSaturation
        let recoverableHighlights = max(0, skyHighlightRatio - analysis.whiteRatio)
        let recoveryStrength = min(1, max(0, recoverableHighlights * 3.2 + max(0, skyContrast - 0.42)))
        let saturationHeadroom = min(1, max(0, (0.48 - skySaturation) * 2.5))

        switch strategy {
        case .landscape, .outdoor, .brightOutdoor, .highContrast:
            recipe.skyExposureEV = -(0.025 + 0.105 * recoveryStrength)
            recipe.skyHighlightAmount = 0.78 - 0.26 * recoveryStrength
            recipe.skySaturation = 1 + 0.08 * saturationHeadroom
            if context.lightingConditions.contains(.overcast) {
                recipe.skyExposureEV = max(recipe.skyExposureEV, -0.055)
                recipe.skySaturation = min(recipe.skySaturation, 0.995)
            }
            if problems.contains(.oversaturated) { recipe.skySaturation = min(recipe.skySaturation, 0.98) }
        case .sunset:
            recipe.skyExposureEV = -(0.045 + 0.085 * recoveryStrength)
            recipe.skyHighlightAmount = 0.68 - 0.18 * recoveryStrength
            recipe.skySaturation = problems.contains(.oversaturated) ? 0.98 : 1 + 0.025 * saturationHeadroom
        case .backlitPortrait:
            recipe.skyExposureEV = -(0.055 + 0.075 * recoveryStrength)
            recipe.skyHighlightAmount = 0.68 - 0.16 * recoveryStrength
            recipe.skySaturation = 1.0
        default:
            return
        }

        actions.append(
            PhotographyAction(
                title: "分区保护天空",
                reason: "离线语义分割确认天空约占画面 \(Int((analysis.skyCoverage * 100).rounded()))%，只在天空蒙版内恢复高光和层次，不压暗人物或地面。"
            )
        )
    }

    @available(*, unavailable, message: "Formal B may not map scene labels to capped photography parameters")
    private func applySceneStrategy(
        analysis: PhotoAnalysis,
        strategy: SceneStrategy,
        problems: PhotoProblemReport,
        recipe: inout AutomaticEditingRecipe,
        actions: inout [PhotographyAction]
    ) {
        switch strategy {
        case .portrait:
            recipe.hsl.orangeHue = 0
            recipe.hsl.orangeSaturation = 0
            recipe.hsl.orangeLuminance = 0
            recipe.hsl.cyanSaturation = -0.035
            recipe.saturation = min(recipe.saturation, 1.01)
            recipe.vibrance = min(max(recipe.vibrance, 0.035), 0.075)
            recipe.sharpeningAmount = min(max(recipe.sharpeningAmount, 0.1), 0.16)
            recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.012)
            recipe.skinTextureProtection = 0.56
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.38)
            recipe.toneCurveStyle = .portrait
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.055)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.03)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.025)
            if let faceLuminance = analysis.faceAverageLuminance, faceLuminance < 0.44 {
                let correction = min(max((0.46 - faceLuminance) * 0.9, 0.06), 0.24)
                recipe.subjectExposureEV = analysis.personMask == nil
                    ? 0.0
                    : min(max(correction * 0.36, 0.03), 0.09)
            } else if analysis.faceAverageLuminance == nil,
                      analysis.averageLuminance < 0.4 {
                recipe.subjectExposureEV = analysis.personMask == nil ? 0.0 : 0.04
            }
            actions.append(
                PhotographyAction(
                    title: "保护肤色与皮肤纹理",
                    reason: "检测到人脸，因此限制饱和度、锐化和降噪强度，只在画面偏暗时进行轻微局部补光。"
                )
            )
        case .backlitPortrait:
            recipe.hsl.orangeHue = 0
            recipe.hsl.orangeSaturation = 0
            recipe.hsl.orangeLuminance = 0
            recipe.exposureEV = min(recipe.exposureEV, -0.04)
            recipe.highlightAmount = min(recipe.highlightAmount, 0.5)
            recipe.shadowAmount = min(max(recipe.shadowAmount, 0.12), 0.28)
            recipe.saturation = min(recipe.saturation, 1.01)
            recipe.vibrance = min(max(recipe.vibrance, 0.035), 0.075)
            recipe.sharpeningAmount = min(max(recipe.sharpeningAmount, 0.1), 0.16)
            recipe.skinTextureProtection = 0.62
            let faceLuminance = analysis.faceAverageLuminance ?? analysis.averageLuminance
            let backgroundLuminance = analysis.backgroundAverageLuminance ?? analysis.averageLuminance
            let backgroundSeparation = max(0, backgroundLuminance - faceLuminance)
            recipe.subjectExposureEV = analysis.personMask == nil
                ? 0.0
                : min(max(0.1 + (backgroundSeparation * 0.42), 0.1), 0.26)
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.48)
            recipe.toneCurveStyle = .softHighlights
            recipe.colorGradeIntensity = min(recipe.colorGradeIntensity, 0.06)
            recipe.highlightWarmAmount = min(recipe.highlightWarmAmount, 0.035)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.025)
            actions.append(
                PhotographyAction(
                    title: "保天空并协调人物与环境光比",
                    reason: "分区测光确认人物暗于背景；只在可靠人物蒙版内调整整个人物，同时压住背景高光，不单独提亮人脸。"
                )
            )
        case .landscape:
            let recoverableHighlights = max(0, analysis.highlightRatio - analysis.whiteRatio)
            let recoverableShadows = max(0, analysis.shadowRatio - analysis.blackRatio)
            recipe.hsl.greenSaturation = 0.035
            recipe.hsl.greenLuminance = 0.012
            recipe.hsl.blueSaturation = 0.03
            recipe.hsl.blueLuminance = -0.012
            if !problems.contains(.clippedHighlights) {
                let highlightTarget = max(0.78, 1 - min(0.2, recoverableHighlights * 1.4))
                recipe.highlightAmount = min(recipe.highlightAmount, highlightTarget)
            }
            if !problems.contains(.blockedShadows), recoverableShadows > 0.24 {
                recipe.shadowAmount = max(recipe.shadowAmount, min(0.13, (recoverableShadows - 0.24) * 0.5))
            }
            let contrastLift: Float = analysis.contrastRange < 0.48
                ? 0.045
                : (analysis.contrastRange < 0.72 ? 0.03 : 0.012)
            recipe.contrast += contrastLift
            recipe.saturation += analysis.averageSaturation < 0.3 ? 0.008 : 0
            recipe.vibrance += min(0.15, max(0.07, (0.42 - analysis.averageSaturation) * 0.5))
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.62)
            recipe.toneCurveStyle = .landscape
            recipe.colorGradeIntensity = max(recipe.colorGradeIntensity, 0.34)
            recipe.shadowCoolAmount = max(recipe.shadowCoolAmount, 0.28)
            recipe.highlightWarmAmount = max(recipe.highlightWarmAmount, 0.12)
            recipe.localContrastAmount = max(
                recipe.localContrastAmount,
                min(0.13, 0.075 + max(0, analysis.detailScore - analysis.noiseEstimate) * 0.2)
            )
            recipe.sharpeningAmount = max(recipe.sharpeningAmount, 0.16)
            actions.append(
                PhotographyAction(
                    title: "建立风景层次",
                    reason: "按风景场景保护亮部和云层，适度打开暗部，并增强中间调层次与自然色彩。"
                )
            )
        case .night:
            recipe.hsl.cyanSaturation = -0.08
            recipe.hsl.blueSaturation = -0.065
            recipe.hsl.blueLuminance = 0.012
            recipe.highlightAmount = min(recipe.highlightAmount, 0.6)
            recipe.shadowAmount = min(
                max(recipe.shadowAmount, analysis.shadowRatio > 0.55 ? 0.2 : 0.14),
                0.28
            )
            recipe.contrast = min(max(recipe.contrast, 1.01), 1.025)
            recipe.blackPoint = 0
            recipe.saturation = min(recipe.saturation, 0.995)
            recipe.vibrance = min(max(recipe.vibrance, 0.06), 0.1)
            recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.045)
            recipe.sharpeningAmount = min(max(recipe.sharpeningAmount, 0.055), 0.1)
            recipe.temperatureShift -= 35
            recipe.tintShift += 1
            recipe.toneCurveAmount = min(max(recipe.toneCurveAmount, 0.36), 0.46)
            recipe.toneCurveStyle = .cinematic
            recipe.colorGradeIntensity = min(max(recipe.colorGradeIntensity, 0.28), 0.38)
            recipe.shadowCoolAmount = min(max(recipe.shadowCoolAmount, 0.12), 0.2)
            recipe.midtoneWarmAmount = min(recipe.midtoneWarmAmount, 0.16)
            recipe.highlightWarmAmount = min(max(recipe.highlightWarmAmount, 0.18), 0.28)
            recipe.localContrastAmount = min(recipe.localContrastAmount, 0.08)
            recipe.grainAmount = min(max(recipe.grainAmount, 0.01), 0.018)
            recipe.vignetteIntensity = min(recipe.vignetteIntensity, 0.025)
            actions.append(
                PhotographyAction(
                    title: "控制灯光高光与噪点",
                    reason: "夜景不粗暴拉亮暗部，优先保住灯牌和路灯高光，适度降噪并维持冷暖电影感。"
                )
            )
        case .street:
            recipe.hsl.cyanSaturation = -0.055
            recipe.hsl.blueSaturation = -0.04
            recipe.highlightAmount = min(recipe.highlightAmount, 0.58)
            recipe.shadowAmount = min(max(recipe.shadowAmount, 0.1), 0.22)
            recipe.contrast = min(max(recipe.contrast, 1.015), 1.03)
            recipe.saturation = min(recipe.saturation, 0.99)
            recipe.vibrance = max(recipe.vibrance, 0.09)
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.6)
            recipe.toneCurveStyle = .cinematic
            recipe.colorGradeIntensity = max(recipe.colorGradeIntensity, 0.48)
            recipe.shadowCoolAmount = min(max(recipe.shadowCoolAmount, 0.14), 0.22)
            recipe.midtoneWarmAmount = max(recipe.midtoneWarmAmount, 0.2)
            recipe.highlightWarmAmount = max(recipe.highlightWarmAmount, 0.36)
            recipe.localContrastAmount = min(max(recipe.localContrastAmount, 0.08), 0.14)
            actions.append(
                PhotographyAction(
                    title: "建立街头冷暖与光影秩序",
                    reason: "控制招牌和天空高光，保留街道暗部深度，并以克制冷暖分离突出城市氛围。"
                )
            )
        case .outdoor:
            recipe.hsl.greenSaturation = 0.018
            recipe.hsl.blueSaturation = 0.015
            recipe.highlightAmount = min(recipe.highlightAmount, 0.68)
            recipe.shadowAmount = max(recipe.shadowAmount, 0.13)
            recipe.contrast = max(recipe.contrast, 1.025)
            recipe.vibrance = max(recipe.vibrance, 0.085)
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.48)
            recipe.toneCurveStyle = .softHighlights
            recipe.colorGradeIntensity = max(recipe.colorGradeIntensity, 0.3)
            recipe.shadowCoolAmount = max(recipe.shadowCoolAmount, 0.2)
            recipe.highlightWarmAmount = max(recipe.highlightWarmAmount, 0.2)
            actions.append(
                PhotographyAction(
                    title: "塑造自然光电影层次",
                    reason: "保护户外亮部并整理中间调，维持植被、天空和主体的可信颜色。"
                )
            )
        case .food:
            recipe.temperatureShift += 160
            recipe.contrast += 0.03
            recipe.saturation += 0.02
            recipe.vibrance += 0.12
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.48)
            recipe.toneCurveStyle = .portrait
            recipe.colorGradeIntensity = max(recipe.colorGradeIntensity, 0.36)
            recipe.highlightWarmAmount = max(recipe.highlightWarmAmount, 0.5)
            recipe.sharpeningAmount = max(recipe.sharpeningAmount, 0.18)
            recipe.vignetteIntensity = 0.06
            recipe.subjectExposureEV = analysis.salientSubjectMask == nil ? 0.0 : 0.04
            actions.append(
                PhotographyAction(
                    title: "恢复食物质感与自然暖色",
                    reason: "轻微升温并增强局部观感，但限制饱和度，避免食物颜色失真。"
                )
            )
        case .architecture:
            recipe.highlightAmount = min(recipe.highlightAmount, 0.76)
            recipe.contrast += 0.045
            recipe.vibrance += 0.06
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.56)
            recipe.toneCurveStyle = .landscape
            recipe.colorGradeIntensity = max(recipe.colorGradeIntensity, 0.28)
            recipe.shadowCoolAmount = max(recipe.shadowCoolAmount, 0.3)
            recipe.sharpeningAmount = max(recipe.sharpeningAmount, 0.24)
            actions.append(
                PhotographyAction(
                    title: "强化结构与材质",
                    reason: "建筑场景采用克制色彩、清晰边缘和受控高光，突出线条而不是套重滤镜。"
                )
            )
        case .sunset:
            recipe.exposureEV = min(recipe.exposureEV, -0.06)
            recipe.highlightAmount = min(recipe.highlightAmount, 0.48)
            recipe.shadowAmount = min(recipe.shadowAmount, 0.12)
            recipe.temperatureShift += 220
            recipe.saturation += 0.018
            recipe.vibrance += 0.12
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.5)
            recipe.toneCurveStyle = .softHighlights
            recipe.colorGradeIntensity = max(recipe.colorGradeIntensity, 0.46)
            recipe.highlightWarmAmount = max(recipe.highlightWarmAmount, 0.68)
            actions.append(
                PhotographyAction(
                    title: "保护太阳高光与暖色渐变",
                    reason: "日落场景不做强 HDR，压住太阳附近高光并保留自然暖色过渡。"
                )
            )
        case .indoor:
            recipe.hsl.cyanSaturation = -0.09
            recipe.hsl.blueSaturation = -0.07
            recipe.hsl.orangeSaturation = -0.015
            recipe.exposureEV += analysis.averageLuminance < 0.36 ? 0.08 : 0
            recipe.highlightAmount = min(
                recipe.highlightAmount,
                analysis.highlightRatio > 0.1 ? 0.52 : 0.66
            )
            recipe.shadowAmount = max(recipe.shadowAmount, 0.26)
            recipe.contrast = min(max(recipe.contrast, 1.01), 1.025)
            recipe.blackPoint = min(recipe.blackPoint, 0.004)
            recipe.localContrastAmount = min(max(recipe.localContrastAmount, 0.06), 0.12)
            recipe.saturation = min(recipe.saturation, 0.995)
            recipe.vibrance = max(recipe.vibrance, 0.075)
            recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.018)
            recipe.sharpeningAmount = min(max(recipe.sharpeningAmount, 0.055), 0.1)
            recipe.toneCurveAmount = min(max(recipe.toneCurveAmount, 0.38), 0.5)
            recipe.toneCurveStyle = .interior
            recipe.colorGradeIntensity = min(max(recipe.colorGradeIntensity, 0.12), 0.22)
            recipe.shadowCoolAmount = min(recipe.shadowCoolAmount, 0.04)
            recipe.highlightWarmAmount = min(max(recipe.highlightWarmAmount, 0.08), 0.16)
            actions.append(
                PhotographyAction(
                    title: "建立专业室内摄影层次",
                    reason: "压制窗户和屏幕高光、恢复家具与地面有效阴影，并以局部对比增强织物和柜体材质；白平衡只按实测色偏修正。"
                )
            )
        case .workspace:
            recipe.hsl.orangeSaturation = -0.025
            recipe.hsl.greenSaturation = -0.035
            recipe.hsl.cyanSaturation = -0.045
            recipe.exposureEV += analysis.averageLuminance < 0.34 ? 0.06 : 0
            recipe.highlightAmount = min(
                recipe.highlightAmount,
                analysis.highlightRatio > 0.08 ? 0.5 : 0.62
            )
            recipe.shadowAmount = min(max(recipe.shadowAmount, 0.18), 0.3)
            recipe.contrast = max(recipe.contrast, 1.045)
            recipe.blackPoint = max(recipe.blackPoint, 0.014)
            recipe.localContrastAmount = min(max(recipe.localContrastAmount, 0.08), 0.15)
            recipe.saturation = min(recipe.saturation, 0.99)
            recipe.vibrance = max(recipe.vibrance, 0.085)
            recipe.toneCurveAmount = min(max(recipe.toneCurveAmount, 0.42), 0.54)
            recipe.toneCurveStyle = .workspace
            recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.012)
            recipe.sharpeningAmount = min(max(recipe.sharpeningAmount, 0.07), 0.12)
            recipe.vignetteIntensity = max(recipe.vignetteIntensity, 0.04)
            actions.append(
                PhotographyAction(
                    title: "整理桌面高光与黑位",
                    reason: "控制显示器高光，适度打开线缆和键盘暗部，同时保留黑色键盘深度，并增强键帽、桌面和玻璃材质。"
                )
            )
        case .lowLight:
            recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.03)
            recipe.toneCurveStyle = .cinematic
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.32)
            recipe.grainAmount = max(recipe.grainAmount, 0.025)
            recipe.colorGradeIntensity = max(recipe.colorGradeIntensity, 0.22)
            recipe.shadowCoolAmount = max(recipe.shadowCoolAmount, 0.28)
        case .brightOutdoor:
            recipe.highlightAmount = min(recipe.highlightAmount, 0.52)
            recipe.toneCurveStyle = .softHighlights
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.28)
        case .flatScene:
            recipe.contrast += 0.018
            recipe.toneCurveStyle = .neutral
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.4)
            recipe.vibrance = max(recipe.vibrance, 0.07)
        case .highContrast:
            recipe.shadowAmount += 0.04
            recipe.toneCurveStyle = .softHighlights
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.3)
        case .general:
            recipe.toneCurveStyle = .neutral
            recipe.toneCurveAmount = max(recipe.toneCurveAmount, 0.26)
            recipe.vibrance = max(recipe.vibrance, 0.045)
            recipe.sharpeningAmount = max(recipe.sharpeningAmount, 0.08)
            actions.append(
                PhotographyAction(
                    title: "克制的通用摄影润色",
                    reason: "场景置信度不足且没有强问题时，仍执行轻量层次、自然饱和度和亮度锐化，不用固定重滤镜强行改变原片。"
                )
            )
        }
    }

    private func intent(for strategy: SceneStrategy) -> String {
        switch strategy {
        case .portrait:
            return "在不改变人物身份和皮肤纹理的前提下，让人物受光更自然。"
        case .backlitPortrait:
            return "保护明亮背景，同时仅对人物进行符合光向的柔和补光。"
        case .landscape:
            return "参考经典风景摄影的动态范围和层次原则，让天空、地面与色彩保持自然。"
        case .night:
            return "保留夜晚和环境灯光氛围，同时控制高光、噪点和暗部层次。"
        case .street:
            return "控制城市高光与暗部，通过真实冷暖关系形成街头电影氛围。"
        case .outdoor:
            return "保留自然光和真实环境颜色，同时建立清晰的主体与背景层次。"
        case .food:
            return "让食物色彩自然诱人，并保留纹理与真实白平衡。"
        case .architecture:
            return "突出建筑线条、材质与明暗秩序，保持色彩克制。"
        case .sunset:
            return "保护太阳高光和暖色渐变，避免过度 HDR。"
        case .indoor:
            return "校正室内混合光色温，让暗部和主体看起来自然。"
        case .workspace:
            return "控制屏幕高光并保留黑色器材深度，让键帽、桌面与玻璃材质更清晰。"
        case .lowLight:
            return "提亮暗部，同时控制噪点和不自然的亮度。"
        case .brightOutdoor:
            return "恢复亮部和高光细节，同时保留干净的户外观感。"
        case .flatScene:
            return "增加画面层次，但避免明显滤镜感。"
        case .highContrast:
            return "在高对比场景中尽量保留细节。"
        case .general:
            return "在保留原始观感的基础上做轻量摄影润色。"
        }
    }

    private func aestheticTarget(for strategy: SceneStrategy) -> AestheticTarget {
        switch strategy {
        case .portrait: return .naturalPortrait
        case .backlitPortrait: return .protectedBacklightPortrait
        case .landscape, .brightOutdoor, .flatScene, .highContrast: return .luminousLandscape
        case .night, .lowLight: return .cinematicNight
        case .street: return .cinematicStreet
        case .outdoor: return .cinematicOutdoor
        case .food: return .appetizingNatural
        case .architecture: return .architecturalClarity
        case .sunset: return .warmSunset
        case .indoor: return .balancedIndoor
        case .workspace: return .workspaceClarity
        case .general: return .neutral
        }
    }

}

struct AestheticPhotographyPlan: Equatable, Sendable {
    let confidence: Float
    let visualUnderstanding: VisualSceneUnderstandingResult
    let primaryObjective: String
    let emphasizedRegions: [String]
    let subduedRegions: [String]
    let protectedRegions: [String]
    let subjectBackgroundDeltaTarget: Float?
    let localContrastTarget: Float
    let shadowCoolTarget: Float
    let midtoneWarmTarget: Float
    let colorSeparationStrength: Float
    let environmentCoolStrength: Float
    let warmAccentStrength: Float
    let ambientDesaturationStrength: Float
    let midtoneCoolTarget: Float
    let highlightWarmTarget: Float
    let neutralHighlightProtectionTarget: Float
    let warmCoolSeparationTarget: Float
    let softHighlightTarget: Float
    let shadowColorVectorTarget: TonalColorVector
    let midtoneColorVectorTarget: TonalColorVector
    let highlightColorVectorTarget: TonalColorVector
    let tonalStructure: AestheticTonalStructure
    let groundLuminanceTarget: Float?
    let vegetationLuminanceTarget: Float?
    let skyLuminanceTarget: Float?
    let architectureLuminanceTarget: Float?
    /// Desired ground/vegetation luminance relationship, derived only when both
    /// masks are reliable and the current pixels show a colour-rich region being
    /// visually dominated by a brighter low-saturation plane. This is not a
    /// scene preset and remains nil when the evidence is absent.
    let groundVegetationLuminanceDeltaTarget: Float?
    /// The structured diagnosis that made this relationship eligible. A non-nil
    /// identifier still means only `eligible`; the regional planner and renderer
    /// separately record `planned` and `executed`.
    let sourceDiagnosisIdentifier: String?
    let sourceDiagnosisEligibility: String
    let measuredIntentStrength: Float
    let intentSelectionStatus: String
    let risks: [String]
    let rationale: [String]

    var traceSummary: String {
        String(
            format: "confidence=%.3f objective=%@ subjectDelta=%@ localContrast=%.3f shadowCool=%.3f midtoneWarm=%.3f colorSeparation=%.3f environmentCool=%.3f warmAccent=%.3f ambientDesaturation=%.3f tonalColor={midtoneCool:%.3f,highlightWarm:%.3f,neutralProtect:%.3f,warmCool:%.3f,softHighlight:%.3f} structure=%@ regionTargets={ground:%@,vegetation:%@,sky:%@,architecture:%@} groundVegetationDelta=%@ diagnosis=%@ eligibility=%@ intentStrength=%.3f intentStatus=%@ emphasize=[%@] subdue=[%@] protect=[%@] risks=[%@] rationale=[%@]",
            confidence,
            primaryObjective,
            subjectBackgroundDeltaTarget.map { String(format: "%.3f", $0) } ?? "n/a",
            localContrastTarget,
            shadowCoolTarget,
            midtoneWarmTarget,
            colorSeparationStrength,
            environmentCoolStrength,
            warmAccentStrength,
            ambientDesaturationStrength,
            midtoneCoolTarget,
            highlightWarmTarget,
            neutralHighlightProtectionTarget,
            warmCoolSeparationTarget,
            softHighlightTarget,
            tonalStructure.rawValue,
            groundLuminanceTarget.map { String(format: "%.3f", $0) } ?? "n/a",
            vegetationLuminanceTarget.map { String(format: "%.3f", $0) } ?? "n/a",
            skyLuminanceTarget.map { String(format: "%.3f", $0) } ?? "n/a",
            architectureLuminanceTarget.map { String(format: "%.3f", $0) } ?? "n/a",
            groundVegetationLuminanceDeltaTarget.map { String(format: "%+.3f", $0) } ?? "n/a",
            sourceDiagnosisIdentifier ?? "n/a",
            sourceDiagnosisEligibility,
            measuredIntentStrength,
            intentSelectionStatus,
            emphasizedRegions.joined(separator: ","),
            subduedRegions.joined(separator: ","),
            protectedRegions.joined(separator: ","),
            risks.joined(separator: ","),
            rationale.joined(separator: " | ")
        )
    }
}

/// Turns measured scene evidence into relationships the solver can pursue. It
/// never selects a preset: every target is a bounded residual from this image.
/// Production B and isolated diagnostics share this planner; the production
/// profile determines whether measured colour separation is justified.
struct AestheticPhotographyPlanner {
    func makePlan(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        targetProfile: PhotographyTargetProfile,
        structuredDiagnosis: StructuredPhotographyDiagnosis? = nil
    ) -> AestheticPhotographyPlan {
        let understanding = analysis.visualSceneUnderstanding
        let resolvedDiagnosis = structuredDiagnosis ?? PhotoProblemDetector().structuredDiagnosis(
            in: analysis,
            report: problems
        )
        let groundVegetationDiagnosis = resolvedDiagnosis.evidence.first {
            $0.identifier == "VISUAL-RELATION-GROUND-VEGETATION"
                && $0.status == .reliable
                && $0.executionStatus == .executable
        }
        let subjectStatistics = reliableSubjectStatistics(analysis)
        let currentSubjectDelta: Float? = {
            if analysis.containsPersonEvidence {
                return analysis.faceToBackgroundLuminanceDelta
            }
            guard let subjectStatistics else { return nil }
            return subjectStatistics.averageLuminance - analysis.averageLuminance
        }()
        let subjectReliability = understanding.subjectConfidence
        let desiredSubjectDelta = currentSubjectDelta.map { current -> Float in
            let darkSubjectNeed = max(0, -0.035 - current)
            let excessiveBrightness = max(0, current - 0.18)
            let correction = darkSubjectNeed * 0.38 - excessiveBrightness * 0.18
            return bounded(current + correction * subjectReliability, -0.08...0.18)
        }
        let contrastResidual = max(
            0,
            targetProfile.localContrastTarget - analysis.contrastRange
        )
        let reliableRegionContrastDeficit = [
            analysis.groundStatistics,
            analysis.vegetationStatistics,
            analysis.architectureStatistics
        ]
            .compactMap { $0 }
            .map { max(0, min(0.66, analysis.contrastRange * 0.88) - $0.contrastRange) }
            .max() ?? 0
        let noiseProtection = max(0.22, 1 - analysis.noiseEstimate * 2.8)
        let localContrastTarget = bounded(
            analysis.contrastRange
                + max(contrastResidual * 0.46, reliableRegionContrastDeficit * 0.5)
                    * noiseProtection,
            0...1
        )

        let hasMixedLightEvidence = analysis.mixedLightScore >= 0.12
            && analysis.highlightSourceCount > 0
        let channelWarmth = analysis.redAverage - analysis.blueAverage
        let colorHeadroom = max(0, 0.10 - abs(channelWarmth))
        let mixedLightSeparation = hasMixedLightEvidence
            ? analysis.mixedLightScore * colorHeadroom
            : 0
        let regionalColorEvidence: Float = {
            guard
                analysis.vegetationMask?.qualityAssessment.isUsable == true,
                let vegetation = analysis.vegetationStatistics
            else { return 0 }
            let yellowPresence = bounded(vegetation.yellowColorRatio / 0.35, 0...1)
            let greenPresence = bounded(vegetation.greenColorRatio / 0.25, 0...1)
            let saturationHeadroom = bounded((0.48 - vegetation.averageSaturation) / 0.48, 0...1)
            let coexistence = min(yellowPresence, greenPresence) * 0.55
            let dominantAccent = yellowPresence * max(0, 1 - greenPresence * 0.35) * 0.35
            let groundSaturation = analysis.groundStatistics?.averageSaturation
                ?? analysis.averageSaturation
            let measuredSaturationGap = max(0, vegetation.averageSaturation - groundSaturation)
            let relationshipEvidence = (measuredSaturationGap * 0.42).clamped(to: 0...0.09)
            return max(
                max(coexistence, dominantAccent) * saturationHeadroom * 0.16,
                relationshipEvidence
            )
        }()
        let regionalIntent = targetProfile.regionalIntent
        let warmAccentStrength = bounded(
            regionalIntent?.warmAccentStrength ?? 0,
            0...1
        )
        let environmentCoolStrength = bounded(
            regionalIntent?.environmentCoolStrength ?? 0,
            0...1
        )
        let ambientDesaturationStrength = bounded(
            regionalIntent?.ambientDesaturationStrength ?? 0,
            0...1
        )
        let colorSeparation = bounded(
            max(
                max(mixedLightSeparation, regionalColorEvidence),
                max(
                    max(targetProfile.regionalColorSeparationTarget, warmAccentStrength),
                    regionalIntent?.selectiveColorStrength ?? 0
                )
            ),
            0...1
        )
        let coolingHeadroom = bounded(
            0.45 + max(0, channelWarmth) * 2.6 + colorHeadroom * 1.8,
            0.35...1
        )
        let shadowCool = bounded(
            environmentCoolStrength * coolingHeadroom,
            0...1
        )
        let midtoneWarm = bounded(
            warmAccentStrength * max(0, -channelWarmth),
            0...1
        )

        // PT-AESTHETIC-009: choose a *relationship* from this image rather than
        // a scene name. A large low-saturation plane may be subdued only when a
        // separate reliable region already carries materially stronger colour
        // and the plane currently dominates it in luminance. The result remains
        // an explicitly uncertain hypothesis until a human preference is logged.
        let hierarchyEvidence: Float
        let groundVegetationDeltaTarget: Float?
        if groundVegetationDiagnosis != nil,
           analysis.groundMask?.qualityAssessment.isUsable == true,
           analysis.vegetationMask?.qualityAssessment.isUsable == true,
           let ground = analysis.groundStatistics,
           let vegetation = analysis.vegetationStatistics {
            let luminanceDominance = bounded(
                max(0, ground.averageLuminance - vegetation.averageLuminance) / 0.22,
                0...1
            )
            let saturationAdvantage = bounded(
                max(0, vegetation.averageSaturation - ground.averageSaturation) / 0.25,
                0...1
            )
            let groundCoverage = analysis.groundMask?.activeCoverage ?? 0
            let vegetationCoverage = analysis.vegetationMask?.activeCoverage ?? 0
            let coverageBalance = min(groundCoverage, vegetationCoverage)
                / max(0.001, max(groundCoverage, vegetationCoverage))
            let maskReliability = min(
                analysis.groundMask?.qualityAssessment.reliability ?? 0,
                analysis.vegetationMask?.qualityAssessment.reliability ?? 0
            )
            // Diagnosis eligibility has already required two reliable,
            // executable masks and carries the relationship confidence. Do not
            // multiply the same confidence/noise gates again here: doing so
            // previously reduced a 0.61 measured relationship to about 0.24 and
            // silently prevented any target from being planned. Noise remains a
            // rendering-strength constraint in AdaptiveRegionalTonePlanner.
            hierarchyEvidence = (
                luminanceDominance * 0.36
                    + saturationAdvantage * 0.44
                    + coverageBalance * 0.20
            ) * maskReliability
            if hierarchyEvidence >= 0.28,
               saturationAdvantage >= 0.24,
               luminanceDominance >= 0.16 {
                // The target is a relative relationship solved from this photo.
                // It is intentionally bounded and never uses a scene name, T,
                // inverse parameters, file name or image hash.
                groundVegetationDeltaTarget = -bounded(
                    0.025
                        + luminanceDominance * 0.04
                        + saturationAdvantage * 0.035
                        + coverageBalance * 0.015,
                    0.03...0.095
                )
            } else {
                groundVegetationDeltaTarget = nil
            }
        } else {
            hierarchyEvidence = 0
            groundVegetationDeltaTarget = nil
        }
        // PT-DIAGNOSIS-001 is authoritative for eligibility. An older target
        // profile is not allowed to manufacture or override this relationship.
        let resolvedGroundVegetationTarget = groundVegetationDeltaTarget
        let measuredIntentStrength = max(
            hierarchyEvidence,
            max(
                colorSeparation,
                targetProfile.regionalIntent.map { bounded($0.midtoneDepth / 0.12, 0...1) } ?? 0
            )
        ).clamped(to: 0...1)
        let intentSelectionStatus: String
        if resolvedGroundVegetationTarget != nil {
            intentSelectionStatus = "structured-diagnosis-eligible-measured-hierarchy-human-review-required"
        } else if let intent = targetProfile.regionalIntent {
            intentSelectionStatus = "measured-\(intent.tonalStructure.rawValue)-hypothesis-human-review-required"
        } else {
            intentSelectionStatus = groundVegetationDeltaTarget == nil
                ? "technical-continuity-no-reliable-hierarchy"
                : "measured-hierarchy-hypothesis-human-review-required"
        }

        var emphasized: [String] = []
        if understanding.subjectConfidence >= 0.58 {
            emphasized.append(understanding.primarySubjectDescription)
        }
        if analysis.groundMask?.qualityAssessment.isUsable == true,
           (analysis.groundMask?.activeCoverage ?? 0) > 0.08 {
            emphasized.append("地面/道路空间引导")
        }
        if let vegetation = analysis.vegetationStatistics,
           analysis.vegetationMask?.qualityAssessment.isUsable == true,
           vegetation.yellowColorRatio >= 0.035 {
            emphasized.append(
                String(format: "植被区域内实测暖黄色关系（占比 %.1f%%，不推断物体身份）", vegetation.yellowColorRatio * 100)
            )
        }
        var subdued: [String] = []
        if analysis.architectureMask?.qualityAssessment.isUsable == true,
           analysis.subjectPriorityProfile.mode == .primarySubject,
           (analysis.architectureMask?.activeCoverage ?? 0) < 0.12 {
            subdued.append("低覆盖建筑背景")
        }
        var risks = understanding.unknowns
        if analysis.noiseEstimate > 0.12 { risks.append("暗部提亮可能放大噪声") }
        if analysis.mixedLightScore > 0.18 { risks.append("混合光下禁止强行统一色温") }
        if analysis.containsPersonEvidence { risks.append("人物区域禁止美颜与局部生成式修改") }

        let objective = understanding.subjectConfidence >= 0.58
            ? "在保持真实氛围与人物/物体颜色身份的前提下，建立主体和环境的可读层次。"
            : "主体证据不足，使用影调、颜色关系和可靠区域完成整图协调。"
        let rationale = [
            "视觉理解：\(understanding.primarySubjectDescription)，置信度 \(String(format: "%.1f", understanding.subjectConfidence * 100))%。",
            String(format: "原图亮度 %.3f、反差 %.3f、阴影 %.3f、高光 %.3f、噪声 %.3f。", analysis.averageLuminance, analysis.contrastRange, analysis.shadowRatio, analysis.highlightRatio, analysis.noiseEstimate),
            analysis.vegetationStatistics.map {
                String(format: "可靠植被区域：黄色比例 %.3f、绿色比例 %.3f、饱和度 %.3f。", $0.yellowColorRatio, $0.greenColorRatio, $0.averageSaturation)
            } ?? "无可靠植被区域颜色统计。",
            "参考特征只校准目标关系，影响 \(String(format: "%.1f", targetProfile.referenceInfluence * 100))%；不复制曲线、HSL 或白平衡。"
        ]
        let reliableMaskCoverage = [
            analysis.skyMask?.qualityAssessment.isUsable == true ? analysis.skyMask?.activeCoverage : nil,
            analysis.groundMask?.qualityAssessment.isUsable == true ? analysis.groundMask?.activeCoverage : nil,
            analysis.vegetationMask?.qualityAssessment.isUsable == true ? analysis.vegetationMask?.activeCoverage : nil,
            analysis.architectureMask?.qualityAssessment.isUsable == true ? analysis.architectureMask?.activeCoverage : nil
        ]
            .compactMap { $0 }
            .reduce(0, +)
            .clamped(to: 0...0.9)
        let recognitionEvidence = analysis.sceneRecognitionDiagnostics.status == .recognized
            ? analysis.sceneRecognitionDiagnostics.topConfidence
            : 0
        let measuredPlanningConfidence = (
            0.12
                + subjectReliability * 0.28
                + reliableMaskCoverage * 0.36
                + recognitionEvidence * 0.16
        ).clamped(to: 0.12...0.82)
        let planningConfidence = targetProfile.referenceApplied
            ? min(targetProfile.referenceMatch.confidence, measuredPlanningConfidence)
            : measuredPlanningConfidence
        return AestheticPhotographyPlan(
            confidence: planningConfidence,
            visualUnderstanding: understanding,
            primaryObjective: objective,
            emphasizedRegions: emphasized,
            subduedRegions: subdued,
            protectedRegions: understanding.protectedRegions,
            subjectBackgroundDeltaTarget: desiredSubjectDelta,
            localContrastTarget: localContrastTarget,
            shadowCoolTarget: shadowCool,
            midtoneWarmTarget: midtoneWarm,
            colorSeparationStrength: colorSeparation,
            environmentCoolStrength: environmentCoolStrength,
            warmAccentStrength: warmAccentStrength,
            ambientDesaturationStrength: ambientDesaturationStrength,
            midtoneCoolTarget: regionalIntent?.midtoneCoolTarget ?? 0,
            highlightWarmTarget: regionalIntent?.highlightWarmTarget ?? 0,
            neutralHighlightProtectionTarget: regionalIntent?.neutralHighlightProtectionTarget ?? 0,
            warmCoolSeparationTarget: regionalIntent?.warmCoolSeparationTarget ?? 0,
            softHighlightTarget: regionalIntent?.softHighlightTarget ?? 0,
            shadowColorVectorTarget: regionalIntent?.shadowColorVectorTarget ?? .neutral,
            midtoneColorVectorTarget: regionalIntent?.midtoneColorVectorTarget ?? .neutral,
            highlightColorVectorTarget: regionalIntent?.highlightColorVectorTarget ?? .neutral,
            tonalStructure: targetProfile.regionalIntent?.tonalStructure ?? .continuity,
            groundLuminanceTarget: targetProfile.regionalIntent?.groundLuminanceTarget,
            vegetationLuminanceTarget: targetProfile.regionalIntent?.vegetationLuminanceTarget,
            skyLuminanceTarget: targetProfile.regionalIntent?.skyLuminanceTarget,
            architectureLuminanceTarget: targetProfile.regionalIntent?.architectureLuminanceTarget,
            groundVegetationLuminanceDeltaTarget: resolvedGroundVegetationTarget,
            sourceDiagnosisIdentifier: groundVegetationDiagnosis?.identifier,
            sourceDiagnosisEligibility: groundVegetationDiagnosis == nil ? "rejected-or-unavailable" : "eligible",
            measuredIntentStrength: measuredIntentStrength,
            intentSelectionStatus: intentSelectionStatus,
            risks: Array(Set(risks)).sorted(),
            rationale: rationale + [String(
                format: "PT-AESTHETIC-009：层级证据 %.3f，地面-植被目标 %@；只使用本图可靠蒙版内的亮度、饱和度与覆盖关系，审美偏好仍待人工确认。",
                hierarchyEvidence,
                resolvedGroundVegetationTarget.map { String(format: "%+.3f", $0) } ?? "n/a"
            )]
        )
    }

    private func reliableSubjectStatistics(_ analysis: PhotoAnalysis) -> PhotoRegionStatistics? {
        analysis.nonPersonPrimarySubjectStatistics
    }

    private func bounded(_ value: Float, _ range: ClosedRange<Float>) -> Float {
        min(range.upperBound, max(range.lowerBound, value))
    }
}

/// PT-AESTHETIC-007 / PT-PRODUCTION-001. Converts measured regional
/// relationships into the same enhanced regional operators used by diagnostics
/// and formal B. It deliberately ignores scene names: masks, luminance, colour
/// occupancy, noise and the per-image target are the only parameter sources.
struct AdaptiveRegionalTonePlanner {
    func makePlan(
        analysis: PhotoAnalysis,
        target: AdaptivePhotographyTarget,
        aestheticPlan: AestheticPhotographyPlan?
    ) -> AdaptiveRegionalTonePlan? {
        // Confidence gates whether a semantic mask may be used (see
        // `reliableStatistics`). It must not repeatedly shrink a correction
        // whose direction and magnitude are already supported by measured
        // pixels inside that reliable mask.
        let noiseHeadroom = (1 - analysis.noiseEstimate * 2.8).clamped(to: 0.28...1)
        let endpointPressure = max(0, analysis.contrastRange - 0.72)
        let colorFocus = aestheticPlan?.colorSeparationStrength ?? 0
        let warmAccent = aestheticPlan?.warmAccentStrength ?? 0
        let ambientDesaturation = aestheticPlan?.ambientDesaturationStrength ?? 0
        let measuredVegetationTarget: Float? = reliableStatistics(
            mask: analysis.vegetationMask,
            statistics: analysis.vegetationStatistics
        ).map { statistics in
            // Preserve or gently lift an already colour-bearing region; its
            // relationship with the ground is solved separately below.
            if let explicit = aestheticPlan?.vegetationLuminanceTarget {
                return explicit.clamped(to: 0.001...0.999)
            }
            return max(
                statistics.averageLuminance - 0.01,
                target.luminance - 0.035 - colorFocus * 0.24
            ).clamped(to: 0.001...0.999)
        }
        var adjustments: [ManualRegionalToneAdjustment] = []
        var evidence: [String] = []

        if let statistics = reliableStatistics(
            mask: analysis.groundMask,
            statistics: analysis.groundStatistics
        ) {
            let luminanceResidual = abs(statistics.averageLuminance - target.luminance)
            let contrastResidual = max(0, target.contrast - statistics.contrastRange)
            let expressionDemand = (
                luminanceResidual / 0.20 + contrastResidual / 0.30
            ).clamped(to: 0...1)
            let response = 0.86 + expressionDemand * 0.14
            let hierarchyDepth = (0.035 + endpointPressure * 0.16 + expressionDemand * 0.055)
                * noiseHeadroom
            let continuityDesired = (target.luminance - hierarchyDepth)
                .clamped(to: 0.001...0.999)
            let relationshipDesired = measuredVegetationTarget.flatMap { vegetationTarget in
                aestheticPlan?.groundVegetationLuminanceDeltaTarget.map {
                    vegetationTarget + $0
                }
            }
            let desired = (aestheticPlan?.groundLuminanceTarget
                ?? min(continuityDesired, relationshipDesired ?? continuityDesired))
                .clamped(to: 0.001...0.999)
            let ev = exposureEV(from: statistics.averageLuminance, to: desired)
            let recoverableShadow = max(0, statistics.shadowRatio - analysis.blackRatio)
            let protectsBrightNeutralEndpoints = aestheticPlan?.sourceDiagnosisIdentifier != nil
            let adjustment = ManualRegionalToneAdjustment(
                region: .ground,
                exposureEV: ev,
                highlightAmount: (1 - max(0, statistics.highlightRatio - 0.08) * 0.9)
                    .clamped(to: 0.64...1),
                shadowAmount: (recoverableShadow * noiseHeadroom).clamped(to: 0...1),
                lowerMidtoneLift: ev < 0 ? (ev * 0.20).clamped(to: -1...0) : 0,
                midtoneBias: (ev * 0.24).clamped(to: -1...1),
                upperMidtoneSeparation: (endpointPressure + contrastResidual).clamped(to: 0...1),
                contrast: (target.contrast / max(statistics.contrastRange, 0.001)).clamped(to: 0...4),
                luminanceLowerBound: 0.12,
                // No vehicle identity is claimed. Protect all bright endpoints
                // through a luminance bound when only a ground class mask exists.
                luminanceUpperBound: protectsBrightNeutralEndpoints ? 0.78 : 0.82,
                luminanceFeather: protectsBrightNeutralEndpoints ? 0.19 : 0.16
            )
            if !adjustment.isNeutral { adjustments.append(adjustment) }
            evidence.append(String(
                format: "ground measured=%.3f continuityTarget=%.3f relationshipTarget=%@ explicitTarget=%@ finalTarget=%.3f EV=%+.3f demand=%.3f response=%.3f range=0.12...%.2f noiseHeadroom=%.3f diagnosis=%@ eligibility=%@",
                statistics.averageLuminance,
                continuityDesired,
                relationshipDesired.map { String(format: "%.3f", $0) } ?? "n/a",
                (aestheticPlan?.groundLuminanceTarget).map { String(format: "%.3f", $0) } ?? "n/a",
                desired,
                ev,
                expressionDemand,
                response,
                protectsBrightNeutralEndpoints ? 0.78 : 0.82,
                noiseHeadroom,
                aestheticPlan?.sourceDiagnosisIdentifier ?? "n/a",
                aestheticPlan?.sourceDiagnosisEligibility ?? "unavailable"
            ))
        }

        if let statistics = reliableStatistics(
            mask: analysis.vegetationMask,
            statistics: analysis.vegetationStatistics
        ) {
            let measuredColorSeparation = (
                (statistics.yellowColorRatio - statistics.greenColorRatio) / 0.45
            ).clamped(to: 0...1)
            let luminanceResidual = abs(statistics.averageLuminance - target.luminance)
            let expressionDemand = (
                luminanceResidual / 0.22
                    + measuredColorSeparation * 0.55
                    + colorFocus / 0.12
            ).clamped(to: 0...1)
            let response = 0.86 + expressionDemand * 0.14
            let desired = (measuredVegetationTarget
                ?? (target.luminance - 0.035 - colorFocus * 0.24))
                .clamped(to: 0.001...0.999)
            let ev = exposureEV(from: statistics.averageLuminance, to: desired)
            let yellowEvidence = (statistics.yellowColorRatio / 0.35).clamped(to: 0...1)
            let greenEvidence = (statistics.greenColorRatio / 0.3).clamped(to: 0...1)
            // PT-AESTHETIC-007: a measured warm/cool foliage separation is
            // evidence in its own right.  Do not let a conservative global
            // aesthetic confidence erase a relationship that is already
            // present inside the reliable vegetation mask.  This remains a
            // bounded per-photo measurement, not an autumn/scene preset.
            let saturationHeadroom = ((0.46 - statistics.averageSaturation) / 0.46)
                .clamped(to: 0...1)
            var hsl = ProfessionalHSLAdjustment.neutral
            hsl.yellowSaturation = (
                yellowEvidence
                    * saturationHeadroom
                    * (0.06 + colorFocus * 1.05 + warmAccent * 0.72 + measuredColorSeparation * 0.12)
            )
                .clamped(to: 0...1)
            hsl.yellowLuminance = (yellowEvidence * max(0, 0.42 - statistics.averageLuminance) * 0.08)
                .clamped(to: 0...1)
            hsl.greenSaturation = (
                -(yellowEvidence - greenEvidence).clamped(to: 0...1) * 0.055
                    - ambientDesaturation * 0.16
            ).clamped(to: -1...0)
            let adjustment = ManualRegionalToneAdjustment(
                region: .vegetation,
                exposureEV: ev,
                highlightAmount: (1 - max(0, statistics.highlightRatio - 0.1) * 0.72)
                    .clamped(to: 0.72...1),
                shadowAmount: (max(0, statistics.shadowRatio - analysis.blackRatio) * noiseHeadroom)
                    .clamped(to: 0...1),
                lowerMidtoneLift: ev < 0 ? (ev * 0.16).clamped(to: -1...0) : 0,
                midtoneBias: (ev * 0.18).clamped(to: -1...1),
                upperMidtoneSeparation: max(0, 0.55 - statistics.contrastRange)
                    .clamped(to: 0...1),
                contrast: (target.contrast / max(statistics.contrastRange, 0.001)).clamped(to: 0...4),
                hsl: hsl,
                luminanceLowerBound: 0.1,
                luminanceUpperBound: 0.86,
                luminanceFeather: 0.16
            )
            if !adjustment.isNeutral { adjustments.append(adjustment) }
            evidence.append(String(
                format: "vegetation measured=%.3f target=%.3f EV=%+.3f demand=%.3f response=%.3f yellow=%.3f green=%.3f yellowSat=%+.3f",
                statistics.averageLuminance, desired, ev,
                expressionDemand, response,
                statistics.yellowColorRatio, statistics.greenColorRatio,
                hsl.yellowSaturation
            ))
        }

        if let statistics = reliableStatistics(
            mask: analysis.skyMask,
            statistics: analysis.skyStatistics
        ) {
            // A nearly neutral bright sky is protected, not invented into blue.
            let continuityDesired = min(
                statistics.averageLuminance,
                max(target.luminance + 0.16, 0.72)
            )
            let desired = (aestheticPlan?.skyLuminanceTarget ?? continuityDesired)
                .clamped(to: 0.001...0.999)
            let ev = exposureEV(from: statistics.averageLuminance, to: desired)
            let adjustment = ManualRegionalToneAdjustment(
                region: .sky,
                exposureEV: ev,
                highlightAmount: (1 - max(0, statistics.highlightRatio - 0.06) * 0.92)
                    .clamped(to: 0.55...1),
                highlightRollOff: max(0, statistics.highlightRatio - 0.1)
                    .clamped(to: 0...0.18),
                saturation: statistics.averageSaturation < 0.08
                    ? 1
                    : (1 - ambientDesaturation).clamped(to: 0...2),
                luminanceLowerBound: 0.55,
                luminanceUpperBound: 1,
                luminanceFeather: 0.14
            )
            if !adjustment.isNeutral { adjustments.append(adjustment) }
            evidence.append(String(
                format: "sky measured=%.3f target=%.3f EV=%+.3f saturation=%.3f (neutral sky protected)",
                statistics.averageLuminance, desired, ev, statistics.averageSaturation
            ))
        }

        if let statistics = reliableStatistics(
            mask: analysis.architectureMask,
            statistics: analysis.architectureStatistics
        ) {
            let desired = aestheticPlan?.architectureLuminanceTarget
                ?? statistics.averageLuminance
            let ev = exposureEV(from: statistics.averageLuminance, to: desired)
            let adjustment = ManualRegionalToneAdjustment(
                region: .architecture,
                exposureEV: ev,
                highlightAmount: (1 - max(0, statistics.highlightRatio - 0.08) * 0.62)
                    .clamped(to: 0.74...1),
                shadowAmount: (max(0, statistics.shadowRatio - analysis.blackRatio) * noiseHeadroom)
                    .clamped(to: 0...1),
                contrast: (target.contrast / max(statistics.contrastRange, 0.001)).clamped(to: 0...4),
                luminanceLowerBound: 0.14,
                luminanceUpperBound: 0.84,
                luminanceFeather: 0.17
            )
            if !adjustment.isNeutral { adjustments.append(adjustment) }
            evidence.append(String(
                format: "architecture measured=%.3f target=%.3f EV=%+.3f highlights=%.3f neutral/high endpoints protected",
                statistics.averageLuminance, desired, ev, statistics.highlightRatio
            ))
        }

        if let identifier = aestheticPlan?.sourceDiagnosisIdentifier {
            let plannedRegions = Set(adjustments.map(\.region))
            let relationshipPlanned = plannedRegions.contains(.ground)
                && plannedRegions.contains(.vegetation)
            evidence.append(
                "diagnosisLifecycle=\(identifier){eligible=true;planned=\(relationshipPlanned);executed=pending-render;rejected=\(!relationshipPlanned)}"
            )
        }
        guard !adjustments.isEmpty else { return nil }
        return AdaptiveRegionalTonePlan(adjustments: adjustments, evidence: evidence)
    }

    private func reliableStatistics(
        mask: NormalizedPhotoMask?,
        statistics: PhotoRegionStatistics?
    ) -> PhotoRegionStatistics? {
        guard let mask,
              mask.isValid,
              mask.qualityAssessment.isUsable,
              mask.activeCoverage >= 0.004
        else { return nil }
        return statistics
    }

    private func exposureEV(from source: Float, to target: Float) -> Float {
        guard source > 0.015, target > 0.015 else { return 0 }
        return log2(target / source)
    }
}

/// PT-AESTHETIC-008. Uses the first *rendered* regional measurements to make
/// one bounded correction. It does not invent a new look: it either helps the
/// already-solved regional intent reach the pixels, or attenuates only regions
/// that produced measured clipping, neutral loss or mask-boundary risk.
struct AdaptiveRegionalToneFeedbackSolver {
    func makeFeedback(
        plan: AdaptiveRegionalTonePlan?,
        impacts: [PhotographyRegionImpact],
        risks: AdaptiveRegionalToneFeedbackRisks = .none
    ) -> AdaptiveRegionalTonePlan? {
        guard let plan else { return nil }
        let boundaryRisk = risks.maskBoundaryArtifact
        let globalShadowRisk = risks.shadowDetailLoss
        var reasons: [String] = []
        var changed = false

        let adjusted = plan.adjustments.map { requested -> ManualRegionalToneAdjustment in
            guard let impact = impacts.first(where: { $0.region == requested.region }) else {
                return requested
            }
            var value = requested
            let regionalShadowRisk = impact.editedShadowRatio
                > impact.sourceShadowRatio + 0.055
                || impact.detailEnergyRatio < 0.72
            let regionalHighlightRisk = impact.editedHighlightRatio
                > impact.sourceHighlightRatio + 0.045
            if regionalShadowRisk || globalShadowRisk {
                let scale: Float = regionalShadowRisk ? 0.66 : 0.76
                value.exposureEV *= scale
                value.blackPoint *= 0.45
                value.lowerMidtoneLift *= 0.58
                value.midtoneBias *= 0.60
                value.contrast = 1 + (value.contrast - 1) * 0.62
                value.shadowAmount = max(value.shadowAmount, min(0.18, impact.editedShadowRatio * 0.22))
                value.luminanceLowerBound = max(value.luminanceLowerBound, 0.11)
                value.luminanceFeather = max(value.luminanceFeather, 0.18)
                changed = true
                reasons.append(String(
                    format: "%@ shadow/detail fault correction %.3f->%.3f detail=%.3f",
                    requested.region.rawValue,
                    impact.sourceShadowRatio,
                    impact.editedShadowRatio,
                    impact.detailEnergyRatio
                ))
            } else if regionalHighlightRisk {
                value.exposureEV = min(0, value.exposureEV)
                value.highlightAmount = min(value.highlightAmount, 0.72)
                value.highlightRollOff = max(value.highlightRollOff, 0.12)
                value.luminanceUpperBound = min(value.luminanceUpperBound, 0.9)
                value.luminanceFeather = max(value.luminanceFeather, 0.17)
                changed = true
                reasons.append(String(
                    format: "%@ highlight protection %.3f->%.3f",
                    requested.region.rawValue,
                    impact.sourceHighlightRatio,
                    impact.editedHighlightRatio
                ))
            } else {
                let intendedTone = requested.exposureEV
                    + requested.midtoneBias * 0.8
                    + requested.lowerMidtoneLift * 0.5
                let minimumExpectedLuminanceDelta = min(0.055, abs(intendedTone) * 0.12)
                if minimumExpectedLuminanceDelta > 0.012,
                   abs(impact.luminanceDelta) < minimumExpectedLuminanceDelta * 0.55 {
                    value.exposureEV *= 1.22
                    value.lowerMidtoneLift *= 1.18
                    value.midtoneBias *= 1.18
                    value.contrast = 1 + (value.contrast - 1) * 1.12
                    changed = true
                    reasons.append(String(
                        format: "%@ measured tone under-response actual=%+.4f expected>=%.4f",
                        requested.region.rawValue,
                        impact.luminanceDelta,
                        minimumExpectedLuminanceDelta
                    ))
                }
                let requestedColor = abs(requested.hsl.yellowSaturation)
                    + abs(requested.hsl.greenSaturation)
                    + abs(requested.hsl.orangeSaturation)
                let minimumExpectedColorDelta = min(0.035, requestedColor * 0.10)
                if minimumExpectedColorDelta > 0.004,
                   impact.colorDelta < minimumExpectedColorDelta * 0.55 {
                    value.hsl.yellowSaturation *= 1.18
                    value.hsl.yellowLuminance *= 1.12
                    value.hsl.greenSaturation *= 1.12
                    value.hsl.orangeSaturation *= 1.12
                    changed = true
                    reasons.append(String(
                        format: "%@ measured color under-response actual=%.4f expected>=%.4f",
                        requested.region.rawValue,
                        impact.colorDelta,
                        minimumExpectedColorDelta
                    ))
                }
            }

            if boundaryRisk {
                value.exposureEV *= 0.84
                value.lowerMidtoneLift *= 0.82
                value.midtoneBias *= 0.82
                value.luminanceFeather = max(value.luminanceFeather, 0.21)
                changed = true
                reasons.append("\(requested.region.rawValue) boundary feather increased")
            }
            return value.diagnosticClamped()
        }

        guard changed, adjusted != plan.adjustments else { return nil }
        return AdaptiveRegionalTonePlan(
            adjustments: adjusted,
            evidence: plan.evidence + reasons.map { "feedback: \($0)" }
        )
    }
}

/// A dependency-neutral summary of quality-control findings used by the
/// decision core. The app pipeline maps its concrete `QualityIssue` values to
/// these measured risk classes; the Swift package therefore does not need to
/// import the app-only QualityControl module.
struct AdaptiveRegionalToneFeedbackRisks: Equatable, Sendable {
    let maskBoundaryArtifact: Bool
    let neutralIntegrityLoss: Bool
    let shadowDetailLoss: Bool

    static let none = AdaptiveRegionalToneFeedbackRisks(
        maskBoundaryArtifact: false,
        neutralIntegrityLoss: false,
        shadowDetailLoss: false
    )
}

struct AdaptivePhotographySolution: Equatable, Sendable {
    let target: AdaptivePhotographyTarget
    let recipe: AutomaticEditingRecipe
    let parameterEvidence: [PhotographyParameterEvidence]
    let actions: [PhotographyAction]
}

/// Generates a measurable destination from the current image. Lighting labels
/// contribute only an atmosphere-preservation weight; no label selects a recipe.
struct AdaptivePhotographyTargetGenerator {
    func makeTarget(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> AdaptivePhotographyTarget {
        let conditions = Set(analysis.photographyContext.lightingConditions)
        let measuredDarkness = ((0.36 - analysis.averageLuminance) / 0.22).clamped(to: 0...1)
        let nightEvidence: Float = conditions.contains(.night) ? max(0.72, measuredDarkness) : measuredDarkness * 0.42
        let atmosphereProtection = (
            nightEvidence * 0.58
                + analysis.mixedLightScore * 0.24
                + analysis.highlightConcentration * 0.18
        ).clamped(to: 0...1)
        let underexposureEvidence = problems.problems
            .filter { $0.kind == .underexposed }
            .map { $0.confidence * Float($0.severity.rawValue) / 3 }
            .max() ?? 0
        let overexposureEvidence = problems.problems
            .filter { $0.kind == .overexposed }
            .map { $0.confidence * Float($0.severity.rawValue) / 3 }
            .max() ?? 0
        let luminanceCenter = (
            0.455
                + (analysis.midtoneRatio - 0.58) * 0.07
                - atmosphereProtection * 0.14
                - min(0.03, analysis.spatialLuminanceVariance * 0.08)
                + underexposureEvidence * 0.018
                - overexposureEvidence * 0.018
        ).clamped(to: 0.28...0.52)
        let luminanceHalfWidth = (0.045 + atmosphereProtection * 0.02).clamped(to: 0.04...0.07)
        let noisePenalty = (analysis.noiseEstimate * 0.16).clamped(to: 0...0.05)
        let desiredContrastGain = max(0, 0.57 - analysis.contrastRange) * (1 - noisePenalty * 8)
        let targetContrast = (
            analysis.contrastRange + desiredContrastGain * 0.72
                - max(0, analysis.contrastRange - 0.7) * 0.55
        ).clamped(to: 0.46...0.66)
        let recoverableShadow = max(0, analysis.shadowRatio - analysis.blackRatio)
        let shadowFloor = min(analysis.blackRatio, analysis.shadowRatio)
        let targetShadow = (
            analysis.shadowRatio - recoverableShadow * (0.18 + (1 - atmosphereProtection) * 0.12) * max(0.3, 1 - analysis.noiseEstimate * 2.5)
        ).clamped(to: shadowFloor...analysis.shadowRatio)
        let recoverableHighlight = max(0, analysis.highlightRatio - analysis.whiteRatio)
        let highlightFloor = min(analysis.whiteRatio, analysis.highlightRatio)
        let targetHighlight = (
            analysis.highlightRatio - recoverableHighlight * (0.22 + analysis.highlightConcentration * 0.32)
        ).clamped(to: highlightFloor...analysis.highlightRatio)
        let saturationCenter: Float = 0.29
        let saturationTarget = (
            analysis.averageSaturation
                + (saturationCenter - analysis.averageSaturation) * (analysis.averageSaturation < saturationCenter ? 0.28 : 0.16)
        ).clamped(to: 0.12...0.48)

        return AdaptivePhotographyTarget(
            luminance: luminanceCenter,
            luminanceMinimum: luminanceCenter - luminanceHalfWidth,
            luminanceMaximum: luminanceCenter + luminanceHalfWidth,
            contrast: targetContrast,
            shadowRatio: targetShadow,
            highlightRatio: targetHighlight,
            saturation: saturationTarget,
            atmosphereProtection: atmosphereProtection,
            rationale: String(
                format: "由本图亮度 %.3f、中间调 %.3f、反差 %.3f、阴影/黑位 %.3f/%.3f、高光/白位 %.3f/%.3f、饱和度 %.3f、噪声 %.3f、混合光 %.3f共同求得；场景标签只提供氛围保护信号。",
                analysis.averageLuminance,
                analysis.midtoneRatio,
                analysis.contrastRange,
                analysis.shadowRatio,
                analysis.blackRatio,
                analysis.highlightRatio,
                analysis.whiteRatio,
                analysis.averageSaturation,
                analysis.noiseEstimate,
                analysis.mixedLightScore
            )
        )
    }
}

/// The only production parameter source. It starts from a neutral recipe and
/// solves every control from current-image measurements and the generated target.
struct AdaptivePhotographyParameterSolver {
    func solve(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        targetProfile: PhotographyTargetProfile? = nil,
        aestheticPlan: AestheticPhotographyPlan? = nil
    ) -> AdaptivePhotographySolution {
        let target = targetProfile?.resolvedTarget
            ?? AdaptivePhotographyTargetGenerator().makeTarget(
                analysis: analysis,
                problems: problems
            )
        var recipe = AutomaticEditingRecipe.naturalEnhancement
        var actions: [PhotographyAction] = []
        let conditions = Set(analysis.photographyContext.lightingConditions)
        let isNight = conditions.contains(.night) || target.atmosphereProtection > 0.62
        let isOvercast = conditions.contains(.overcast)
        let hasPerson = analysis.containsPersonEvidence
        let productionIdentifier = targetProfile?.hypothesisIdentifier ?? ""
        let usesPhotographicMaster = productionIdentifier == "B-production-photographic-master-v2"
            || productionIdentifier == "B-production-tonal-architecture"
            || productionIdentifier == "B-production-color-relationship"
            || productionIdentifier == "B-production-spatial-hierarchy"

        let targetLuminance = target.luminance
        let luminanceDelta = targetLuminance - analysis.averageLuminance
        // Exposure correctness and photographic tone are separate questions.
        // Solve the requested luminance relationship in stops.  Endpoint risks
        // are evaluated after a real render and corrected by the operator that
        // caused the fault; they do not pre-attenuate every exposure request.
        let sourceLuminance = max(0.015, analysis.averageLuminance)
        let targetInStops = Float(log2(Double(max(0.015, targetLuminance) / sourceLuminance)))
        recipe.exposureEV = targetInStops

        let recoverableHighlights = max(0, analysis.highlightRatio - analysis.whiteRatio)
        let targetHighlightCompression = usesPhotographicMaster
            ? max(0, analysis.highlightRatio - target.highlightRatio)
            : 0
        let highlightCompression = recoverableHighlights * 1.8
            + analysis.whiteRatio * 0.7
            + targetHighlightCompression * 1.15
        recipe.highlightAmount = 1 - highlightCompression
        recipe.highlightRollOff = highlightCompression
        recipe.whitePoint = 1 - analysis.whiteRatio
        recipe.blackPoint = max(
            0,
            (targetProfile?.regionalIntent?.midtoneDepth ?? 0) * 0.55
                + max(0, 0.012 - analysis.blackRatio)
        )

        let recoverableShadows = max(0, analysis.shadowRatio - analysis.blackRatio)
        let noiseHeadroom = max(0, 1 - analysis.noiseEstimate * 2.4)
        let targetShadowOpening = usesPhotographicMaster
            ? max(0, analysis.shadowRatio - target.shadowRatio)
            : 0
        let targetShadowDeepening = usesPhotographicMaster
            ? max(0, target.shadowRatio - analysis.shadowRatio)
            : 0
        recipe.shadowAmount = recoverableShadows * 0.72 * noiseHeadroom
            + targetShadowOpening * 1.45 * noiseHeadroom
            - targetShadowDeepening * 0.52
        recipe.shadowRollOff = recoverableShadows

        let depthTarget = target.contrast
        let contrastDeficit = depthTarget - analysis.contrastRange
        // PT-TONE-003 / PT-AUTOCOLOR-001: the target is a measured output
        // relationship, not a request for a tiny slider movement.  The former
        // 0.16 response left genuinely flat images below the technical minimum
        // even when the requested contrast was substantially higher.  Scale the
        // response with recoverable endpoint/noise headroom while retaining the
        // legacy response for the rollback path.
        recipe.contrast = target.contrast / max(analysis.contrastRange, 0.02)
        recipe.toneCurveAmount = abs(contrastDeficit) < 0.025
            ? 0
            : min(1, abs(contrastDeficit) / max(analysis.contrastRange, 0.08))
        recipe.toneCurveStyle = contrastDeficit >= 0 ? .landscape : .softHighlights
        recipe.localContrastAmount = max(0, contrastDeficit) / max(target.contrast, 0.08)
        recipe.brightness = 0
        recipe.lowerMidtoneLift = targetShadowOpening * noiseHeadroom
        recipe.midtoneBias = luminanceDelta
        recipe.upperMidtoneSeparation = contrastDeficit
        if usesPhotographicMaster, let aestheticPlan {
            // A complete photographic target must still produce a tonal shape
            // when the source already sits inside a broad engineering range.
            // The demand is measured from this image's midtone depth, highlight
            // headroom and reliable regional relationships; it is not a fixed
            // look-strength multiplier.
            let depthDemand = aestheticPlan.measuredIntentStrength.clamped(to: 0...1)
            let measuredMidtoneDepth = targetProfile?.regionalIntent?.midtoneDepth ?? 0
            let tonalDemand = max(
                depthDemand,
                (measuredMidtoneDepth / 0.085).clamped(to: 0...1) * noiseHeadroom
            )
            recipe.toneCurveAmount = max(
                recipe.toneCurveAmount,
                tonalDemand
            )
            // Continuity does not mean flatness. A strongly measured contrast
            // deficit needs a midtone-separating curve; reserve the softer
            // shoulder-only curve for sources already near their depth target.
            recipe.toneCurveStyle = aestheticPlan.tonalStructure == .continuity
                && contrastDeficit < 0.10
                ? .softHighlights : .cinematic
            recipe.midtoneBias = min(
                recipe.midtoneBias,
                -measuredMidtoneDepth
            )
            recipe.upperMidtoneSeparation = max(
                recipe.upperMidtoneSeparation,
                tonalDemand
            )
            recipe.localContrastAmount = max(
                recipe.localContrastAmount,
                tonalDemand * noiseHeadroom
            )
            recipe.highlightRollOff = max(
                recipe.highlightRollOff,
                aestheticPlan.softHighlightTarget
            )
        }

        let neutralEvidence = analysis.neutralColorStatistics
        let hasReliableNeutralEvidence = neutralEvidence?.isReliable == true
        let redBlueDelta: Float = hasReliableNeutralEvidence
            ? (neutralEvidence?.warmBias ?? 0)
            : 0
        let greenExcess: Float = hasReliableNeutralEvidence
            ? (neutralEvidence?.greenBias ?? 0)
            : 0
        if hasReliableNeutralEvidence,
           (problems.contains(.coolCast) || problems.contains(.warmCast)) {
            recipe.temperatureShift = -redBlueDelta * 6_500
        } else {
            recipe.temperatureShift = 0
        }
        recipe.tintShift = hasReliableNeutralEvidence && problems.contains(.greenCast)
            ? greenExcess * 100
            : 0

        if problems.contains(.oversaturated) {
            recipe.saturation = target.saturation / max(analysis.averageSaturation, 0.01)
            recipe.vibrance = 0
        } else {
            let saturationResidual = target.saturation - analysis.averageSaturation
            recipe.saturation = target.saturation / max(analysis.averageSaturation, 0.01)
            recipe.vibrance = saturationResidual
        }

        recipe.noiseReductionAmount = max(0, analysis.noiseEstimate - 0.055)
            + (isNight ? 0.008 : 0)
        let detailDeficit = max(0, 0.2 - analysis.detailScore)
        recipe.sharpeningAmount = max(
            0,
            detailDeficit - max(0, analysis.noiseEstimate - 0.04)
        )

        let photographicDepthDemand = usesPhotographicMaster
            ? bounded((targetProfile?.regionalIntent?.midtoneDepth ?? 0) / 0.08, 0...1)
            : 0
        recipe.shadowZoneExposureEV = recoverableShadows * noiseHeadroom
            + targetShadowOpening * noiseHeadroom
            - targetShadowDeepening
        recipe.highlightZoneExposureEV = -(recoverableHighlights + targetHighlightCompression)
        let luminanceResidual = recoverableShadows + recoverableHighlights
        let rangeTreatmentDemand = max(luminanceResidual, photographicDepthDemand * 0.18)
        recipe.luminanceMaskStrength = rangeTreatmentDemand.clamped(to: 0...1)

        if !hasPerson,
           analysis.subjectPriorityProfile.mode == .primarySubject,
           let subject = reliableSubjectStatistics(analysis) {
            let subjectDeficit = analysis.averageLuminance - subject.averageLuminance
            recipe.subjectExposureEV = Float(log2(Double(
                max(0.015, analysis.averageLuminance)
                    / max(0.015, subject.averageLuminance)
            ))) * analysis.subjectPriorityProfile.confidence
            recipe.backgroundSeparation = max(0, subjectDeficit)
        }

        if let targetProfile,
           targetProfile.referenceApplied || aestheticPlan != nil {
            let localContrastResidual = max(0, (
                aestheticPlan?.localContrastTarget
                    ?? targetProfile.localContrastTarget
            ) - analysis.contrastRange)
            recipe.localContrastAmount = max(
                recipe.localContrastAmount,
                localContrastResidual / max(target.contrast, 0.08)
            )
            if let desiredDelta = aestheticPlan?.subjectBackgroundDeltaTarget
                    ?? targetProfile.subjectBackgroundDeltaTarget {
                if hasPerson,
                   analysis.personMask?.qualityAssessment.isUsable == true,
                   let currentDelta = analysis.faceToBackgroundLuminanceDelta {
                    let residual = desiredDelta - currentDelta
                    recipe.subjectExposureEV += residual
                    recipe.backgroundSeparation += abs(residual)
                } else if analysis.subjectPriorityProfile.confidence >= 0.58,
                          let subject = reliableSubjectStatistics(analysis) {
                    let currentDelta = subject.averageLuminance - analysis.averageLuminance
                    let residual = desiredDelta - currentDelta
                    recipe.subjectExposureEV += residual
                    recipe.backgroundSeparation += abs(residual)
                }
            }
        }

        // HSL is rebuilt from measured regional colour. No scene name is allowed
        // to inject a stock orange/teal/green treatment.
        recipe.hsl = .neutral
        if let aestheticPlan {
            // PT-AESTHETIC-011: reduce environmental colour density while the
            // warm accent is rebuilt selectively below.
            recipe.saturation *= 1 - aestheticPlan.ambientDesaturationStrength
            recipe.vibrance += aestheticPlan.warmAccentStrength
        }
        if analysis.subjectPriorityProfile.confidence >= 0.54 || !analysis.semanticObjectRegions.isEmpty,
           let subject = reliableSubjectStatistics(analysis) {
            let orangeHeadroom = max(0, 0.42 - subject.averageSaturation)
            recipe.hsl.orangeSaturation = orangeHeadroom
            recipe.hsl.orangeLuminance = max(0, analysis.averageLuminance - subject.averageLuminance)
        }
        if let vegetation = analysis.vegetationStatistics {
            let yellowEvidence = vegetation.yellowColorRatio
            let yellowSaturationHeadroom = max(0, 0.34 - vegetation.averageSaturation)
            let yellowStrength = bounded(yellowEvidence / 0.22, 0...1)
            let plannedColorSeparation = bounded(
                (aestheticPlan?.colorSeparationStrength ?? 0) / 0.18,
                0...1
            )
            let warmAccent = aestheticPlan?.warmAccentStrength ?? 0
            let ambientDesaturation = aestheticPlan?.ambientDesaturationStrength ?? 0
            recipe.hsl.yellowSaturation = yellowSaturationHeadroom
                * (0.34 + plannedColorSeparation * 0.72 + warmAccent * 0.92)
                * yellowStrength
            recipe.hsl.yellowLuminance = max(0, analysis.averageLuminance - vegetation.averageLuminance)
                * (0.08 + plannedColorSeparation * 0.16) * yellowStrength
            let measuredYellowDominance = max(0, vegetation.yellowColorRatio - vegetation.greenColorRatio)
            recipe.hsl.greenSaturation = (0.27 - vegetation.averageSaturation) * 0.14
                - measuredYellowDominance * plannedColorSeparation * 0.06
                - ambientDesaturation * 0.12
            recipe.hsl.greenLuminance = analysis.averageLuminance - vegetation.averageLuminance
            if usesPhotographicMaster, let aestheticPlan {
                // Separate the measured yellow accent from adjacent green
                // instead of raising global saturation. The hue movement is
                // only enabled by actual yellow/green pixels in this image.
                let yellowPresence = bounded(vegetation.yellowColorRatio / 0.30, 0...1)
                let greenPresence = bounded(vegetation.greenColorRatio / 0.28, 0...1)
                let warmDemand = aestheticPlan.warmAccentStrength
                recipe.hsl.yellowHue = -warmDemand * yellowPresence
                recipe.hsl.yellowSaturation = max(
                    recipe.hsl.yellowSaturation,
                    warmDemand * yellowPresence
                )
                recipe.hsl.yellowLuminance = max(
                    recipe.hsl.yellowLuminance,
                    warmDemand * yellowPresence
                )
                recipe.hsl.greenHue = warmDemand * greenPresence
                recipe.hsl.greenSaturation = min(
                    recipe.hsl.greenSaturation,
                    -aestheticPlan.ambientDesaturationStrength * greenPresence
                )
            }
        }
        if usesPhotographicMaster,
           analysis.vegetationStatistics == nil,
           let aestheticPlan {
            // Non-semantic colour-range execution. Hue coverage supports HSL
            // ranges without claiming that those pixels are leaves or objects.
            let hue = analysis.hueDistribution
            let yellowPresence = bounded(hue.yellow / 0.14, 0...1)
            let orangePresence = bounded(hue.orange / 0.12, 0...1)
            let greenPresence = bounded(hue.green / 0.20, 0...1)
            let coolPresence = bounded((hue.cyan + hue.blue) / 0.20, 0...1)
            let warmCoverage = hue.orange + hue.yellow
            let warmRangeSelectivity = bounded(
                1 - max(0, warmCoverage - 0.38) / 0.55,
                0.12...1
            )
            recipe.hsl.orangeSaturation = aestheticPlan.warmAccentStrength * orangePresence * warmRangeSelectivity
            recipe.hsl.yellowSaturation = aestheticPlan.warmAccentStrength * yellowPresence * warmRangeSelectivity
            recipe.hsl.yellowLuminance = aestheticPlan.warmAccentStrength * yellowPresence * warmRangeSelectivity
            recipe.hsl.greenSaturation = -aestheticPlan.ambientDesaturationStrength * greenPresence
            recipe.hsl.cyanSaturation -= aestheticPlan.ambientDesaturationStrength * coolPresence
            recipe.hsl.blueSaturation -= aestheticPlan.ambientDesaturationStrength * coolPresence
        }
        if usesPhotographicMaster, let aestheticPlan {
            // PT-AUTOCOLOR-002: eight-range density hierarchy from this image's
            // measured coverage. A broad dominant range is restrained; a real
            // but subordinate range may receive density. This is deliberately
            // independent of scene names and cannot manufacture an absent hue.
            let hue = analysis.hueDistribution
            let hierarchyStrength = bounded(
                max(
                    aestheticPlan.colorSeparationStrength,
                    aestheticPlan.warmCoolSeparationTarget * 0.72
                ),
                0...0.32
            )
            func densityDelta(_ coverage: Float) -> Float {
                guard coverage >= 0.012, hierarchyStrength > 0.001 else { return 0 }
                let accent = bounded((coverage - 0.018) / 0.15, 0...1)
                let dominance = bounded((coverage - 0.28) / 0.38, 0...1)
                return accent * hierarchyStrength - dominance * hierarchyStrength
            }
            recipe.hsl.redSaturation += densityDelta(hue.red)
            recipe.hsl.orangeSaturation += densityDelta(hue.orange)
            recipe.hsl.yellowSaturation += densityDelta(hue.yellow)
            recipe.hsl.greenSaturation += densityDelta(hue.green)
            recipe.hsl.cyanSaturation += densityDelta(hue.cyan)
            recipe.hsl.blueSaturation += densityDelta(hue.blue)
            recipe.hsl.purpleSaturation += densityDelta(hue.purple)
            recipe.hsl.magentaSaturation += densityDelta(hue.magenta)
        }
        if let sky = analysis.skyStatistics,
           analysis.skyMask?.qualityAssessment.isUsable == true {
            let ambientDesaturation = aestheticPlan?.ambientDesaturationStrength ?? 0
            let skyColorHeadroom = (0.28 - sky.averageSaturation) * 0.12
            let allowedBlueGain = isOvercast ? min(0, skyColorHeadroom) : skyColorHeadroom
            recipe.hsl.cyanSaturation = allowedBlueGain - ambientDesaturation
            recipe.hsl.blueSaturation = allowedBlueGain - ambientDesaturation
            let skyTarget = bounded(
                analysis.averageLuminance + (isOvercast ? 0.12 : 0.08),
                0.48...0.72
            )
            recipe.skyExposureEV = Float(log2(Double(
                max(0.015, skyTarget) / max(0.015, sky.averageLuminance)
            )))
            recipe.skyHighlightAmount = 1 - max(0, sky.highlightRatio - 0.08)
            recipe.skySaturation = 1 + recipe.hsl.blueSaturation
        } else {
            recipe.skyExposureEV = 0
            recipe.skyHighlightAmount = 1
            recipe.skySaturation = 1
        }
        if let aestheticPlan {
            // Cool-cinematic colour hierarchy: cyan/blue density is controlled
            // separately from the warm accent. Hue is left unchanged unless the
            // current image actually contains enough cool colour to support it.
            let coolPresence = max(
                analysis.skyStatistics?.averageSaturation ?? 0,
                max(0, analysis.blueAverage - analysis.redAverage)
            )
            let ambientColorEvidence = usesPhotographicMaster
                ? bounded(coolPresence / 0.08, 0...1)
                : 1
            recipe.hsl.cyanSaturation += -aestheticPlan.ambientDesaturationStrength * ambientColorEvidence
                + coolPresence * aestheticPlan.environmentCoolStrength
            recipe.hsl.blueSaturation += -aestheticPlan.ambientDesaturationStrength * ambientColorEvidence
                + coolPresence * aestheticPlan.environmentCoolStrength
        }
        if recipe.hsl != .neutral {
            // Task 2-A's production-capable HSL operator uses true HSL
            // lightness. The historical HSV-value semantics remain available
            // to legacy recipes, but measured formal-B plans use the verified
            // perceptual path.
            recipe.hsl.mathMode = .perceptualHSL
        }

        // PT-AESTHETIC-012. Explicit tonal-colour targets ensure the requested
        // cool-neutral environment is not multiplied down twice into an invisible
        // bias. Every amount below comes from this image's measured plan.
        let channelSpread = max(
            abs(analysis.redAverage - analysis.blueAverage),
            abs(analysis.greenAverage - (analysis.redAverage + analysis.blueAverage) * 0.5)
        )
        let gradeHeadroom = max(0, 1 - channelSpread) * (1 - target.atmosphereProtection)
        let measuredGrade = gradeHeadroom
        if let aestheticPlan {
            recipe.cinematicColorGradeMode = .measuredCoolCinematic
            let gradeDemand = (
                0.22
                    + aestheticPlan.environmentCoolStrength * 0.46
                    + aestheticPlan.warmCoolSeparationTarget * 0.32
            )
            recipe.colorGradeIntensity = gradeDemand
            recipe.shadowCoolAmount = max(aestheticPlan.shadowCoolTarget, aestheticPlan.environmentCoolStrength)
            recipe.midtoneCoolAmount = max(aestheticPlan.midtoneCoolTarget, aestheticPlan.environmentCoolStrength)
            // Warm emphasis is selective orange/yellow HSL first. A global warm
            // midtone would undo the measured cool-grey environment.
            recipe.midtoneWarmAmount = 0
            recipe.highlightWarmAmount = aestheticPlan.highlightWarmTarget
            recipe.neutralHighlightProtection = 0
            recipe.colorContrast = aestheticPlan.warmCoolSeparationTarget
                + aestheticPlan.colorSeparationStrength
            recipe.highlightRollOff = max(
                recipe.highlightRollOff,
                aestheticPlan.softHighlightTarget * 0.42
            )
        } else {
            recipe.cinematicColorGradeMode = .legacy
            let aestheticGradeDemand = max(
                aestheticPlan?.colorSeparationStrength ?? 0,
                (aestheticPlan?.environmentCoolStrength ?? 0) * 0.085
            )
            recipe.colorGradeIntensity = max(measuredGrade, aestheticGradeDemand)
            recipe.shadowCoolAmount = aestheticPlan?.shadowCoolTarget ?? bounded(
                max(0, analysis.redAverage - analysis.blueAverage) * recipe.colorGradeIntensity,
                0...1
            )
            recipe.midtoneCoolAmount = 0
            recipe.midtoneWarmAmount = aestheticPlan?.midtoneWarmTarget ?? bounded(
                max(0, analysis.blueAverage - analysis.redAverage) * recipe.colorGradeIntensity,
                0...1
            )
            recipe.highlightWarmAmount = 0
            recipe.neutralHighlightProtection = 0
            recipe.colorContrast = recipe.colorGradeIntensity
                + (aestheticPlan?.environmentCoolStrength ?? 0)
        }
        if let aestheticPlan {
            let coolStrength = max(
                aestheticPlan.environmentCoolStrength,
                max(aestheticPlan.shadowCoolTarget, aestheticPlan.midtoneCoolTarget)
            ).clamped(to: 0...1)
            let warmStrength = max(
                aestheticPlan.warmAccentStrength,
                aestheticPlan.highlightWarmTarget * 4
            ).clamped(to: 0...1)
            // Older diagnostic profiles predate explicit vector targets. Keep
            // their established behaviour isolated, while all PT-AUTOCOLOR-002
            // production profiles carry source-measured vectors.
            let resolvedShadowVector = aestheticPlan.shadowColorVectorTarget.isNeutral
                ? TonalColorVector(
                    red: -0.052, green: 0.004, blue: 0.058,
                    amount: max(aestheticPlan.shadowCoolTarget, coolStrength * 0.62)
                        .clamped(to: 0...1)
                )
                : aestheticPlan.shadowColorVectorTarget
            let resolvedMidtoneVector = aestheticPlan.midtoneColorVectorTarget.isNeutral
                ? TonalColorVector(
                    red: -0.038, green: 0.003, blue: 0.043,
                    amount: max(aestheticPlan.midtoneCoolTarget, coolStrength * 0.42)
                        .clamped(to: 0...1)
                )
                : aestheticPlan.midtoneColorVectorTarget
            let resolvedHighlightVector = aestheticPlan.highlightColorVectorTarget.isNeutral
                ? TonalColorVector(
                    red: 0.045, green: 0.010, blue: -0.038,
                    amount: max(aestheticPlan.highlightWarmTarget, warmStrength * 0.15)
                        .clamped(to: 0...1)
                )
                : aestheticPlan.highlightColorVectorTarget
            let professionalColorDemand = max(
                max(
                    resolvedShadowVector.amount,
                    resolvedMidtoneVector.amount
                ),
                max(
                    resolvedHighlightVector.amount,
                    max(coolStrength, max(warmStrength, aestheticPlan.warmCoolSeparationTarget))
                )
            )
            if professionalColorDemand > 0.0001 {
                // RGB curves and the three-way grade execute sequentially. The
                // former implementation sent the complete measured colour
                // vector through both operators, doubling the requested colour
                // displacement. Split one target response budget between the
                // two operators; this is operator calibration, not an aesthetic
                // strength cap, and the full [-1, 1] vector domain remains open.
                let curveShare: Float = 0.45
                let gradeShare: Float = 1 - curveShare
                let shadowVector = resolvedShadowVector
                let midtoneVector = resolvedMidtoneVector
                let highlightVector = resolvedHighlightVector
                func channelCurve(
                    shadow: Float,
                    midtone: Float,
                    highlight: Float
                ) -> SevenPointChannelCurve {
                    SevenPointChannelCurve(
                        black: 0,
                        shadow: 0.08 + shadow,
                        lowerMidtone: 0.22 + shadow * 0.13 + midtone * 0.08,
                        midtone: 0.50 + midtone,
                        upperMidtone: 0.72 + midtone * 0.06 + highlight * 0.09,
                        highlight: 0.90 + highlight,
                        white: 1
                    )
                }
                recipe.rgbCurves = ProfessionalRGBCurves(
                    red: channelCurve(
                        shadow: shadowVector.red * shadowVector.amount * curveShare,
                        midtone: midtoneVector.red * midtoneVector.amount * curveShare,
                        highlight: highlightVector.red * highlightVector.amount * curveShare
                    ),
                    green: channelCurve(
                        shadow: shadowVector.green * shadowVector.amount * curveShare,
                        midtone: midtoneVector.green * midtoneVector.amount * curveShare,
                        highlight: highlightVector.green * highlightVector.amount * curveShare
                    ),
                    blue: channelCurve(
                        shadow: shadowVector.blue * shadowVector.amount * curveShare,
                        midtone: midtoneVector.blue * midtoneVector.amount * curveShare,
                        highlight: highlightVector.blue * highlightVector.amount * curveShare
                    ),
                    intensity: 1
                ).clamped()
                recipe.tonalColorGrade = ProfessionalTonalColorGrade(
                    shadows: TonalColorVector(
                        red: shadowVector.red,
                        green: shadowVector.green,
                        blue: shadowVector.blue,
                        amount: shadowVector.amount * gradeShare
                    ),
                    midtones: TonalColorVector(
                        red: midtoneVector.red,
                        green: midtoneVector.green,
                        blue: midtoneVector.blue,
                        amount: midtoneVector.amount * gradeShare
                    ),
                    highlights: TonalColorVector(
                        red: highlightVector.red,
                        green: highlightVector.green,
                        blue: highlightVector.blue,
                        amount: highlightVector.amount * gradeShare
                    ),
                    neutralChromaProtection: 0,
                    highlightNeutralProtection: 0
                ).clamped()
                // The explicit Task 2-A grade supersedes the older colour-grade
                // branch; keeping both would apply the same intent twice.
                recipe.colorGradeIntensity = 0
                recipe.shadowCoolAmount = 0
                recipe.midtoneCoolAmount = 0
                recipe.midtoneWarmAmount = 0
                recipe.highlightWarmAmount = 0
                recipe.colorContrast = 0
            } else if usesPhotographicMaster {
                // A tonal objective is not permission to invent a colour look.
                // Keep the verified tonal curve but leave all colour grading
                // neutral when the source provides no reliable colour relation.
                recipe.cinematicColorGradeMode = .legacy
                recipe.colorGradeIntensity = 0
                recipe.shadowCoolAmount = 0
                recipe.midtoneCoolAmount = 0
                recipe.midtoneWarmAmount = 0
                recipe.highlightWarmAmount = 0
                recipe.colorContrast = 0
                recipe.rgbCurves = .identity
                recipe.tonalColorGrade = .neutral
            }
            switch aestheticPlan.tonalStructure {
            case .spatialHierarchy, .restrainedDepth:
                recipe.cinematicIntensity = .standard
                recipe.cinematicToneStyle = targetLuminance < analysis.averageLuminance - 0.025
                    ? .lowKey : .natural
                recipe.toneCurveStyle = .cinematic
            case .continuity, .referenceCalibration:
                recipe.cinematicIntensity = .natural
                recipe.cinematicToneStyle = targetLuminance > analysis.averageLuminance + 0.04
                    ? .bright : .natural
            }
        }
        recipe.grainAmount = 0

        actions.append(PhotographyAction(
            title: "自适应逐图参数求解",
            reason: String(
                format: "由本图亮度 %.1f%%→目标 %.1f%%、动态范围 %.1f%%、高光 %.1f%%、阴影 %.1f%%、饱和度 %.1f%%、噪声 %.1f%%分别求值；场景标签仅约束意图和安全边界。",
                analysis.averageLuminance * 100,
                targetLuminance * 100,
                analysis.contrastRange * 100,
                analysis.highlightRatio * 100,
                analysis.shadowRatio * 100,
                analysis.averageSaturation * 100,
                analysis.noiseEstimate * 100
            )
        ))
        if let targetProfile, targetProfile.referenceApplied {
            actions.append(PhotographyAction(
                title: "摄影参考目标校准（验证模式）",
                reason: targetProfile.rationale.joined(separator: " ")
            ))
        }
        if let aestheticPlan {
            actions.append(PhotographyAction(
                title: "逐图摄影审美规划",
                reason: aestheticPlan.traceSummary
            ))
        }

        let solved = recipe.clamped()
        let parameterEvidence = evidence(
            recipe: solved,
            analysis: analysis,
            targetLuminance: targetLuminance,
            targetContrast: depthTarget,
            targetSaturation: target.saturation,
            noiseHeadroom: noiseHeadroom
        ).map { item -> PhotographyParameterEvidence in
            let targetDrivenKeys: Set<PhotographyParameterKey> = [
                .exposure, .brightness, .highlights, .shadows, .contrast,
                .toneCurve, .saturation, .vibrance, .localContrast,
                .midtoneContrast, .shadowColor, .midtoneColor, .highlightColor,
                .localExposure, .localColor, .orangeHSL, .yellowHSL,
                .greenHSL, .blueHSL
            ]
            guard targetDrivenKeys.contains(item.key) else { return item }
            var rules: [PhotographyKnowledgeRuleID] = []
            if targetProfile?.referenceApplied == true {
                rules += [
                    .referenceApplicabilityGate,
                    .referenceTargetCalibration,
                    .referenceValidationIsolation
                ]
            }
            if aestheticPlan != nil {
                rules += [
                    .semanticEvidenceBoundary,
                    .measuredVisualHierarchy,
                    .regionalColorHarmony,
                    .measuredIntentSelection,
                    .atmospherePreservation
                ]
                if targetProfile?.hypothesisIdentifier.hasPrefix("B-production-") == true {
                    rules += [.productionMeasuredAutomaticEdit, .parameterFreedom]
                }
            }
            return rules.isEmpty ? item : item.appendingKnowledgeRules(rules)
        }
        return AdaptivePhotographySolution(
            target: target,
            recipe: solved,
            parameterEvidence: parameterEvidence,
            actions: actions
        )
    }

    private func reliableSubjectStatistics(_ analysis: PhotoAnalysis) -> PhotoRegionStatistics? {
        analysis.nonPersonPrimarySubjectStatistics
    }

    private func evidence(
        recipe: AutomaticEditingRecipe,
        analysis: PhotoAnalysis,
        targetLuminance: Float,
        targetContrast: Float,
        targetSaturation: Float,
        noiseHeadroom: Float
    ) -> [PhotographyParameterEvidence] {
        let entries: [(PhotographyParameterKey, String, String, String, Float, Float, String, String)] = [
            (.exposure, "求解目标亮度关系", String(format: "实测亮度 %.3f", analysis.averageLuminance), String(format: "目标亮度 %.3f", targetLuminance), -10, 10, "实际渲染中间调接近目标", "只在非法值或渲染失败时拒绝"),
            (.brightness, "承担曝光之后的中间调残差", String(format: "亮度差 %+.3f", targetLuminance - analysis.averageLuminance), "渲染后残差决定方向", -1, 1, "中间调更接近目标", "无残差时为 0"),
            (.highlights, "组织可恢复高光过渡", String(format: "高光 %.3f / 纯白 %.3f", analysis.highlightRatio, analysis.whiteRatio), "降低高光风险但不伪造已剪切细节", 0, 1, "亮部层次符合逐图目标", "按实际新增裁切重新求解"),
            (.shadows, "组织阴影层次", String(format: "阴影 %.3f / 纯黑 %.3f", analysis.shadowRatio, analysis.blackRatio), String(format: "噪声测量 %.3f", analysis.noiseEstimate), -1, 1, "暗部符合逐图目标", "按实际噪声/裁切重新求解"),
            (.contrast, "求解全局反差", String(format: "实测跨度 %.3f", analysis.contrastRange), String(format: "目标跨度 %.3f", targetContrast), 0, 4, "建立目标层次", "按渲染残差继续优化"),
            (.toneCurve, "分离中间调", String(format: "跨度差 %+.3f", targetContrast - analysis.contrastRange), "按差值选择曲线幅度", 0, 1, "中间调层次改善", "差值很小时保持低强度"),
            (.whitePoint, "控制白色端点", String(format: "纯白占比 %.3f", analysis.whiteRatio), "按高光结构目标求解", 0, 1, "白场符合目标", "实际新增裁切时重新求解"),
            (.blackPoint, "控制黑色端点", String(format: "纯黑占比 %.3f", analysis.blackRatio), "按黑位与中间调目标求解", 0, 0.999, "黑场符合目标", "实际死黑时重新求解"),
            (.temperature, "全局摄影白平衡", neutralEvidenceDescription(analysis, component: .temperature), "由当前像素与摄影目标共同求解", -6499, Float.greatestFiniteMagnitude, "达到目标冷暖关系", "非法 neutral 值才拒绝"),
            (.tint, "全局摄影色调", neutralEvidenceDescription(analysis, component: .tint), "由当前像素与摄影目标共同求解", -Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, "达到目标绿/洋红关系", "仅有限数值约束"),
            (.hue, "八色域色相关系", String(format: "全图 RGB %.3f/%.3f/%.3f", analysis.redAverage, analysis.greenAverage, analysis.blueAverage), "按色域覆盖与目标主次求解", -0.5, 0.5, "颜色关系符合目标", "无对应颜色像素时为 0"),
            (.saturation, "全局颜色密度", String(format: "平均饱和度 %.3f", analysis.averageSaturation), "按目标与实渲染残差求解", 0, 2, "达到目标颜色密度", "实际颜色伪影时重新求解"),
            (.vibrance, "低饱和颜色分离", String(format: "平均饱和度 %.3f", analysis.averageSaturation), "按目标与实渲染残差求解", -1, 1, "低饱和色关系符合目标", "仅数学域约束"),
            (.localContrast, "建立局部层次", String(format: "细节 %.3f / 噪声 %.3f", analysis.detailScore, analysis.noiseEstimate), "由反差残差决定", 0, 1, "纹理和空间层次符合目标", "实际光晕时修正局部算子"),
            (.midtoneContrast, "分离中间调结构", String(format: "中间调 %.3f / 反差差 %+.3f", analysis.midtoneRatio, targetContrast - analysis.contrastRange), "按中间调目标求解", -1, 1, "主体与环境层次更清楚", "按渲染残差继续优化"),
            (.shadowColor, "协调阴影颜色", String(format: "R-B %+.3f", analysis.redAverage - analysis.blueAverage), "按当前照片阴影颜色关系与渲染残差求解", 0, 1, "阴影与整体冷暖协调", "实际出现非法值或渲染伪影时重新求解"),
            (.midtoneColor, "协调中间调颜色", String(format: "B-R %+.3f", analysis.blueAverage - analysis.redAverage), "按当前照片中间调颜色关系与渲染残差求解", 0, 1, "中间调形成目标颜色关系", "实际出现非法值或渲染伪影时重新求解"),
            (.highlightColor, "组织亮部现场光颜色", String(format: "高光 %.3f / 混合光 %.3f", analysis.highlightRatio, analysis.mixedLightScore), "按高光颜色证据和摄影目标求解", 0, 1, "亮部颜色符合逐图目标", "实际高光伪影或非法值时重新求解"),
            (.localExposure, "建立可靠主体与背景的亮度关系", analysis.salientSubjectStatistics.map { String(format: "主体 %.3f / 全图 %.3f", $0.averageLuminance, analysis.averageLuminance) } ?? "无可靠主体统计", "只修正可靠主体的相对亮度差", -10, 10, "主体与背景达到目标关系", "主体蒙版不可靠时关闭对象局部处理"),
            (.localHighlights, "按亮度蒙版组织局部高光", String(format: "可恢复高光 %.3f", max(0, analysis.highlightRatio - analysis.whiteRatio)), "按局部高光目标与实渲染残差求解", 0, 1, "亮部过渡符合摄影目标", "实际裁切或蒙版伪影时重新求解"),
            (.localShadows, "按亮度蒙版组织局部阴影", String(format: "可恢复阴影 %.3f / 噪声 %.3f", max(0, analysis.shadowRatio - analysis.blackRatio), analysis.noiseEstimate), "按局部阴影目标与实渲染残差求解", -1, 1, "暗部层次符合摄影目标", "实际噪声放大或细节损坏时重新求解"),
            (.localColor, "协调可靠区域色彩", String(format: "饱和度 %.3f / 目标 %.3f", analysis.averageSaturation, targetSaturation), "在可靠区域或亮度/颜色范围中调整 HSL", -1, 1, "区域色彩形成逐图目标关系", "蒙版不可用时仅跳过该对象局部处理，不削弱全局摄影"),
            (.localTexture, "组织可靠区域材质", String(format: "细节 %.3f / 噪声 %.3f", analysis.detailScore, analysis.noiseEstimate), "按当前细节、噪声与实渲染反馈求解", 0, 1, "材质符合摄影目标且无渲染伪影", "实际噪声放大或光晕时重新求解"),
            (.noiseReduction, "控制暗部高频残差", String(format: "噪声代理 %.3f", analysis.noiseEstimate), "按噪声实测求解", 0, 0.1, "噪点受控", "实际细节损坏时重新求解"),
            (.sharpening, "补充真实边缘清晰度", String(format: "细节分数 %.3f", analysis.detailScore), "按细节和噪声实测求解", 0, 2, "细节清晰且无白边", "实际伪影时重新求解"),
            (.luminanceMask, "分开处理高光与阴影", String(format: "可恢复阴影 %.3f / 高光 %.3f", max(0, analysis.shadowRatio - analysis.blackRatio), max(0, analysis.highlightRatio - analysis.whiteRatio)), "强度随两端问题增加", 0, 1, "不依赖统一曝光解决局部问题", "区域分割失败时仍可安全使用亮度蒙版"),
            (.orangeHSL, "调整橙色色域关系", String(format: "橙色覆盖 %.3f", analysis.hueDistribution.orange), "按当前色域覆盖与目标求值", -1, 1, "橙色与其他颜色形成目标关系", "无橙色像素时为 0"),
            (.yellowHSL, "调整黄色色域关系", String(format: "黄色覆盖 %.3f", analysis.hueDistribution.yellow), "按当前色域覆盖与目标求值", -1, 1, "黄色与其他颜色形成目标关系", "无黄色像素时为 0"),
            (.greenHSL, "调整绿色色域关系", String(format: "绿色覆盖 %.3f", analysis.hueDistribution.green), "按当前色域覆盖与目标求值", -1, 1, "绿色形成目标层次", "无绿色像素时为 0"),
            (.blueHSL, "调整蓝色色域关系", String(format: "蓝色覆盖 %.3f", analysis.hueDistribution.blue), "按当前色域覆盖与目标求值", -1, 1, "蓝色形成目标层次", "无蓝色像素时为 0")
        ]
        return entries.map { item in
            let value = actualValue(item.0, recipe: recipe)
            let region: TreatmentRegion
            switch item.0 {
            case .localExposure: region = .subject
            case .orangeHSL: region = .subject
            case .yellowHSL: region = .vegetation
            case .greenHSL: region = .vegetation
            case .blueHSL: region = .sky
            default: region = .global
            }
            return PhotographyParameterEvidence(
                key: item.0,
                purpose: item.1,
                inputEvidence: item.2,
                target: item.3,
                minimumValue: item.4,
                maximumValue: item.5,
                actualValue: value,
                expectedResult: item.6,
                fallbackBehavior: item.7,
                affectedRegion: region,
                decisionStatus: decisionStatus(for: item.0, value: value, analysis: analysis),
                knowledgeRuleIDs: knowledgeRules(for: item.0)
            )
        }
    }

    private enum WhiteBalanceEvidenceComponent {
        case temperature
        case tint
    }

    private func neutralEvidenceDescription(
        _ analysis: PhotoAnalysis,
        component: WhiteBalanceEvidenceComponent
    ) -> String {
        guard let neutral = analysis.neutralColorStatistics else {
            return "无中性色样本；全图 RGB 均值不作为白平衡证据"
        }
        guard neutral.isReliable else {
            return String(
                format: "中性色证据不足：覆盖 %.3f、空间 %.3f、置信度 %.3f",
                neutral.coverage,
                neutral.spatialZoneCoverage,
                neutral.confidence
            )
        }
        switch component {
        case .temperature:
            return String(
                format: "中性色 R-B %+.3f / 覆盖 %.3f / 置信度 %.3f / 混合光 %.3f",
                neutral.warmBias,
                neutral.coverage,
                neutral.confidence,
                analysis.mixedLightScore
            )
        case .tint:
            return String(
                format: "中性色 G-RB %+.3f / 覆盖 %.3f / 置信度 %.3f / 混合光 %.3f",
                neutral.greenBias,
                neutral.coverage,
                neutral.confidence,
                analysis.mixedLightScore
            )
        }
    }

    private func knowledgeRules(
        for key: PhotographyParameterKey
    ) -> [PhotographyKnowledgeRuleID] {
        switch key {
        case .exposure, .brightness, .highlights, .whitePoint, .blackPoint:
            return [.toneHistogramRegions]
        case .shadows:
            return [.toneHistogramRegions, .noiseAwareShadowRecovery]
        case .contrast, .toneCurve, .midtoneContrast:
            return [.measuredToneCurve]
        case .temperature, .tint:
            return [.neutralEvidenceWhiteBalance, .mixedLightPreservation, .colorSpaceIntegrity, .skinIsNotNeutralReference]
        case .hue, .saturation, .vibrance, .shadowColor, .midtoneColor, .highlightColor:
            return [.colorSpaceIntegrity]
        case .localExposure, .localColor, .localTexture, .orangeHSL, .yellowHSL, .greenHSL, .blueHSL:
            return [.reliableSemanticMask, .saliencyIsNotIdentity]
        case .localHighlights, .localShadows, .luminanceMask:
            return [.luminanceMaskFallback, .noiseAwareShadowRecovery]
        case .localContrast, .noiseReduction:
            return [.noiseAwareDetail]
        case .sharpening:
            return [.noiseAwareDetail, .edgeAwareSharpening]
        }
    }

    private func decisionStatus(
        for key: PhotographyParameterKey,
        value: Float,
        analysis: PhotoAnalysis
    ) -> PhotographyParameterDecisionStatus {
        _ = analysis
        let neutral: Float
        switch key {
        case .highlights, .whitePoint, .saturation: neutral = 1
        case .shadows, .brightness, .contrast, .toneCurve, .blackPoint,
             .temperature, .tint, .hue, .vibrance, .localContrast, .midtoneContrast,
             .shadowColor, .midtoneColor, .highlightColor, .localExposure,
             .localHighlights, .localShadows, .localColor, .localTexture,
             .noiseReduction, .sharpening, .luminanceMask, .orangeHSL,
             .yellowHSL, .greenHSL, .blueHSL, .exposure:
            neutral = key == .contrast ? 1 : 0
        }
        return abs(value - neutral) > 0.0005 ? .planned : .notNeeded
    }

    private func actualValue(
        _ key: PhotographyParameterKey,
        recipe: AutomaticEditingRecipe
    ) -> Float {
        PhotographyParameterEvidence.actualValue(for: key, recipe: recipe)
    }

    private func bounded(_ value: Float, _ range: ClosedRange<Float>) -> Float {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private func contrastDeficitForBlackPoint(_ analysis: PhotoAnalysis) -> Float {
        max(0, 0.54 - analysis.contrastRange)
    }
}

/// 系统级摄影总监入口。上层管线只向总监提交分析与问题证据，
/// 总监返回已经过人物保护硬约束的、可直接执行的摄影制作决策。
final class PhotographyDirector {
    private let decisionEngine: PhotographyDecisionEngine

    init(decisionEngine: PhotographyDecisionEngine = PhotographyDecisionEngine()) {
        self.decisionEngine = decisionEngine
    }

    func direct(
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport,
        targetProfile: PhotographyTargetProfile? = nil,
        structuredDiagnosis: StructuredPhotographyDiagnosis? = nil,
        enableMeasuredAestheticPlanning: Bool = false
    ) -> PhotographyDecision {
        decisionEngine.makeDecision(
            for: analysis,
            problems: problems,
            targetProfile: targetProfile,
            structuredDiagnosis: structuredDiagnosis,
            enableMeasuredAestheticPlanning: enableMeasuredAestheticPlanning
        )
    }
}

/// Produces bounded alternatives from the one authoritative photographer decision.
/// The candidates are not LUTs: every recipe starts from the current photo's measured
/// recipe and is varied only in response to its diagnosed problems and reliable regions.
struct PhotographyCandidatePlanner {
    /// PT-AUTOCOLOR-002. Each photographic-master candidate already comes from
    /// an independently generated target and a complete parameter solve. Do not
    /// mutate the same recipe by a few percent here; preserve the one-to-one
    /// target -> recipe -> rendered-pixel evidence chain.
    func makeTargetExplorationPlan(
        decision: PhotographyDecision
    ) -> PhotographyEditPlan {
        let intent: PhotographyCandidateIntent
        if decision.targetProfileIdentifier.contains("color-relationship") {
            intent = .targeted
        } else if decision.targetProfileIdentifier.contains("spatial-hierarchy") {
            intent = .dimensional
        } else {
            intent = .natural
        }
        return PhotographyEditPlan(
            id: decision.targetProfileIdentifier,
            intent: intent,
            adjustments: adjustments(
                intent: intent,
                recipe: decision.recipe,
                decision: decision,
                problems: PhotoProblemReport(problems: [])
            ),
            recipe: decision.recipe,
            rationale: "独立摄影目标 \(decision.targetProfileIdentifier) 已由当前图测量求解；候选必须真实渲染、复测并通过技术门，选择依据仍是暂定工程代理。",
            parameterEvidence: decision.parameterEvidence
        )
    }

    func makePlans(
        decision: PhotographyDecision,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> [PhotographyEditPlan] {
        var intents: [PhotographyCandidateIntent] = [.natural]
        let tonalKinds: Set<PhotoProblemKind> = [
            .underexposed, .overexposed, .clippedHighlights, .blockedShadows,
            .flatContrast, .harshContrast
        ]
        let localKinds: Set<PhotoProblemKind> = [
            .backlitSubject, .regionalUnderexposure, .regionalFlatness,
            .regionalHighlightRisk, .noiseRisk, .coolCast, .warmCast,
            .greenCast, .oversaturated
        ]
        let diagnosedKinds = Set(problems.problems.map(\.kind))
        let tonalResidual = !diagnosedKinds.isDisjoint(with: tonalKinds)
            || abs(decision.adaptiveTarget.luminance - analysis.averageLuminance) > 0.055
            || abs(decision.adaptiveTarget.contrast - analysis.contrastRange) > 0.07
        let localResidual = !diagnosedKinds.isDisjoint(with: localKinds)
            || decision.treatmentPlan.regionalTreatments.contains { $0.region != .global }
        let measuredDepthIntent = (decision.aestheticPlan?.measuredIntentStrength ?? 0) >= 0.18
            || decision.aestheticPlan?.tonalStructure == .spatialHierarchy
            || decision.aestheticPlan?.tonalStructure == .restrainedDepth
        let measuredRegionalIntent = !(decision.adaptiveRegionalTonePlan?.adjustments.isEmpty ?? true)
        if tonalResidual || measuredDepthIntent { intents.append(.dimensional) }
        if localResidual || measuredRegionalIntent { intents.append(.targeted) }

        return intents.map { intent in
            let recipe: AutomaticEditingRecipe
            if intent == .natural {
                recipe = decision.recipe
            } else {
                recipe = candidateRecipe(
                    from: decision.recipe,
                    intent: intent,
                    target: decision.adaptiveTarget,
                    analysis: analysis,
                    problems: problems
                )
            }
            return PhotographyEditPlan(
                id: intent.rawValue,
                intent: intent,
                adjustments: adjustments(
                    intent: intent,
                    recipe: recipe,
                    decision: decision,
                    problems: problems
                ),
                recipe: recipe,
                rationale: rationale(intent: intent, analysis: analysis, problems: problems),
                parameterEvidence: decision.parameterEvidence.map {
                    $0.refreshingActualValue(from: recipe)
                }
            )
        }
    }

    private func candidateRecipe(
        from base: AutomaticEditingRecipe,
        intent: PhotographyCandidateIntent,
        target: AdaptivePhotographyTarget,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> AutomaticEditingRecipe {
        var recipe = base
        let kinds = Set(problems.problems.map(\.kind))
        let contrastDeficit = max(0, target.contrast - analysis.contrastRange)
        let measuredIntentStrength = decisionIntentStrength(
            target: target,
            analysis: analysis
        )
        let subjectLuminanceDeficit = max(
            0,
            analysis.averageLuminance
                - (analysis.nonPersonPrimarySubjectStatistics?.averageLuminance ?? analysis.averageLuminance)
        )
        switch intent {
        case .natural:
            break
        case .dimensional:
            recipe.toneCurveAmount = min(
                0.68,
                recipe.toneCurveAmount + measuredIntentStrength * 0.11
            )
            recipe.localContrastAmount = min(
                0.14,
                recipe.localContrastAmount + measuredIntentStrength * 0.035
            )
            if !recipe.rgbCurves.isIdentity {
                recipe.rgbCurves.intensity = min(
                    0.62,
                    recipe.rgbCurves.intensity + measuredIntentStrength * 0.08
                )
            }
            if kinds.contains(.flatContrast) || analysis.photographyContext.spatialDepthScore < 0.5 {
                recipe.toneCurveAmount = min(0.62, recipe.toneCurveAmount + contrastDeficit * 0.32)
                recipe.localContrastAmount = min(0.13, recipe.localContrastAmount + contrastDeficit * 0.16)
                recipe.upperMidtoneSeparation = min(0.07, contrastDeficit * 0.12)
                recipe.backgroundSeparation = min(
                    0.11,
                    subjectLuminanceDeficit * analysis.subjectPriorityProfile.confidence * 0.42
                )
            }
            if kinds.contains(.harshContrast) {
                recipe.contrast = min(recipe.contrast, 1.025)
                recipe.shadowRollOff = max(recipe.shadowRollOff, 0.22)
                recipe.highlightRollOff = max(recipe.highlightRollOff, 0.28)
            }
        case .targeted:
            applyTargetedProblems(kinds, analysis: analysis, recipe: &recipe)
        }

        if !analysis.containsPersonEvidence {
            switch (analysis.subjectPriorityProfile.mode, intent) {
            case (.primarySubject, .dimensional):
                recipe.subjectExposureEV = min(
                    0.13,
                    max(recipe.subjectExposureEV, subjectLuminanceDeficit * 0.42)
                )
                recipe.localContrastAmount = min(0.125, recipe.localContrastAmount + contrastDeficit * 0.12)
                recipe.backgroundSeparation = min(0.105, subjectLuminanceDeficit * 0.38)
            case (.primarySubject, .targeted):
                recipe.subjectExposureEV = min(
                    0.15,
                    max(recipe.subjectExposureEV, subjectLuminanceDeficit * 0.52)
                )
                recipe.localContrastAmount = min(0.135, recipe.localContrastAmount + contrastDeficit * 0.16)
                recipe.backgroundSeparation = min(0.115, subjectLuminanceDeficit * 0.46)
            case (.globalHarmony, .dimensional):
                recipe.toneCurveAmount = min(0.58, recipe.toneCurveAmount + contrastDeficit * 0.24)
                recipe.localContrastAmount = min(0.115, recipe.localContrastAmount + contrastDeficit * 0.12)
            case (.globalHarmony, .targeted):
                recipe.toneCurveAmount = min(0.64, recipe.toneCurveAmount + contrastDeficit * 0.3)
                recipe.localContrastAmount = min(0.13, recipe.localContrastAmount + contrastDeficit * 0.15)
                if kinds.contains(.regionalUnderexposure) || kinds.contains(.regionalHighlightRisk) {
                    recipe.luminanceMaskStrength = min(0.84, recipe.luminanceMaskStrength + 0.08)
                }
            case (_, .natural):
                break
            }
        }

        if analysis.containsPersonEvidence {
            recipe.faceExposureEV = 0
            // Person evidence is not a colour or tone protection signal.
            // Global photographic controls must affect every pixel, including
            // skin. Only face-specific/beauty-style local operations stay off;
            // a measured whole-person/subject relighting value from the solver
            // remains part of normal photography and must not be erased here.
            recipe.skinTextureProtection = 0
        }

        if analysis.segmentationDiagnostics.status == .failed
            || analysis.segmentationDiagnostics.status == .noUsableRegion {
            recipe.skyExposureEV = 0
            recipe.skyHighlightAmount = 1
            recipe.skySaturation = 1
        }
        return recipe.clamped()
    }

    private func decisionIntentStrength(
        target: AdaptivePhotographyTarget,
        analysis: PhotoAnalysis
    ) -> Float {
        (
            abs(target.luminance - analysis.averageLuminance) * 2.4
                + abs(target.contrast - analysis.contrastRange) * 1.8
                + abs(target.saturation - analysis.averageSaturation) * 1.2
        ).clamped(to: 0...1)
    }

    private func applyTargetedProblems(
        _ kinds: Set<PhotoProblemKind>,
        analysis: PhotoAnalysis,
        recipe: inout AutomaticEditingRecipe
    ) {
        if kinds.contains(.underexposed) {
            recipe.exposureEV = min(0.24, max(recipe.exposureEV, (0.43 - analysis.averageLuminance) * 0.42))
        }
        if kinds.contains(.overexposed) {
            recipe.exposureEV = max(-0.24, min(recipe.exposureEV, (0.55 - analysis.averageLuminance) * 0.38))
        }
        if kinds.contains(.clippedHighlights) {
            recipe.highlightAmount = min(recipe.highlightAmount, max(0.42, 0.78 - analysis.highlightRatio * 1.1))
            recipe.highlightRollOff = max(recipe.highlightRollOff, min(0.58, analysis.highlightRatio * 1.8))
            recipe.whitePoint = min(recipe.whitePoint, 0.975)
        }
        if kinds.contains(.blockedShadows) && !analysis.photographyContext.lightingConditions.contains(.night) {
            recipe.shadowAmount = min(0.52, max(recipe.shadowAmount, analysis.shadowRatio * 0.58))
            recipe.shadowZoneExposureEV = min(0.18, max(recipe.shadowZoneExposureEV, 0.055))
        }
        if kinds.contains(.flatContrast) {
            recipe.toneCurveAmount = min(0.68, max(recipe.toneCurveAmount, 0.32))
            recipe.localContrastAmount = min(0.14, max(recipe.localContrastAmount, 0.075))
        }
        if kinds.contains(.harshContrast) {
            recipe.contrast = min(recipe.contrast, 1.02)
            recipe.shadowRollOff = max(recipe.shadowRollOff, 0.26)
            recipe.highlightRollOff = max(recipe.highlightRollOff, 0.3)
        }
        if kinds.contains(.oversaturated) {
            recipe.saturation = min(recipe.saturation, 0.99)
            recipe.vibrance = min(recipe.vibrance, 0.045)
        }
        if kinds.contains(.noiseRisk) {
            recipe.noiseReductionAmount = max(recipe.noiseReductionAmount, 0.025)
            recipe.sharpeningAmount = min(recipe.sharpeningAmount, 0.07)
            recipe.grainAmount = 0
        }
        if kinds.contains(.backlitSubject), analysis.personMask?.isValid == true {
            recipe.subjectExposureEV = min(0.15, max(recipe.subjectExposureEV, 0.07))
            recipe.backgroundSeparation = min(0.1, max(recipe.backgroundSeparation, 0.04))
        }
        if kinds.contains(.regionalUnderexposure) {
            recipe.luminanceMaskStrength = min(0.85, max(recipe.luminanceMaskStrength, 0.5))
            recipe.shadowZoneExposureEV = min(0.17, max(recipe.shadowZoneExposureEV, 0.07))
        }
        if kinds.contains(.regionalFlatness) {
            recipe.localContrastAmount = min(0.14, max(recipe.localContrastAmount, 0.075))
        }
        if kinds.contains(.regionalHighlightRisk) {
            recipe.highlightRollOff = min(0.65, max(recipe.highlightRollOff, 0.28))
            recipe.highlightZoneExposureEV = max(-0.2, min(recipe.highlightZoneExposureEV, -0.075))
        }
    }

    private func adjustments(
        intent: PhotographyCandidateIntent,
        recipe: AutomaticEditingRecipe,
        decision: PhotographyDecision,
        problems: PhotoProblemReport
    ) -> [PhotographyPlannedAdjustment] {
        var result = problems.problems.map { problem in
            plannedAdjustment(for: problem, recipe: recipe, intent: intent)
        }
        for treatment in decision.treatmentPlan.regionalTreatments where treatment.region != .global {
            result.append(PhotographyPlannedAdjustment(
                targetRegion: treatment.region,
                adjustmentType: .localContrast,
                intensity: recipe.localContrastAmount,
                confidence: treatment.confidence,
                reason: "\(treatment.reason) 置信度只描述证据可靠性，不缩放已经求解的执行参数。",
                minimumValue: 0,
                maximumValue: 1,
                expectedEffect: treatment.objective,
                fallbackBehavior: treatment.fallback
            ))
        }
        if recipe.vibrance > 0.001 {
            result.append(PhotographyPlannedAdjustment(
                targetRegion: .global,
                adjustmentType: .vibrance,
                intensity: recipe.vibrance,
                confidence: 0.85,
                reason: "依据当前照片平均饱和度补充自然饱和度。",
                minimumValue: -1,
                maximumValue: 1,
                expectedEffect: "按本图颜色分布改变低饱和颜色关系，不使用固定美学强度上限。",
                fallbackBehavior: "仅在真实渲染产生裁切、非法值或伪影时重新求解。"
            ))
        }
        if recipe.luminanceMaskStrength > 0.001 {
            result.append(PhotographyPlannedAdjustment(
                targetRegion: .global,
                adjustmentType: .dodgeAndBurn,
                intensity: recipe.luminanceMaskStrength,
                confidence: 0.84,
                reason: "按当前照片高光与阴影分布执行亮度蒙版处理。",
                minimumValue: 0,
                maximumValue: 1,
                expectedEffect: "分别控制高光和阴影，不用统一曝光替代。",
                fallbackBehavior: "暗部噪声或高光异常时由质检限制强度。"
            ))
        }
        if recipe.noiseReductionAmount > 0.001 {
            result.append(PhotographyPlannedAdjustment(
                targetRegion: .global,
                adjustmentType: .noiseReduction,
                intensity: recipe.noiseReductionAmount,
                confidence: 0.82,
                reason: "由暗部与高频残差估计触发。",
                minimumValue: 0,
                maximumValue: 0.1,
                expectedEffect: "控制低照度噪点，同时保留真实纹理。",
                fallbackBehavior: "若真实纹理被破坏则只重新求解降噪轴；人物存在不会衰减全局摄影调色。"
            ))
        }
        if recipe.sharpeningAmount > 0.001 {
            result.append(PhotographyPlannedAdjustment(
                targetRegion: .global,
                adjustmentType: .sharpening,
                intensity: recipe.sharpeningAmount,
                confidence: 0.8,
                reason: "依据当前细节分数执行有限亮度锐化。",
                minimumValue: 0,
                maximumValue: 2,
                expectedEffect: "改善边缘清晰度，不制造锐化白边。",
                fallbackBehavior: "只有实际白边、噪声放大或数值错误才触发重新求解。"
            ))
        }
        if recipe.grainAmount > 0.001 {
            result.append(PhotographyPlannedAdjustment(
                targetRegion: .global,
                adjustmentType: .filmGrain,
                intensity: recipe.grainAmount,
                confidence: 0.65,
                reason: "仅在当前摄影风格和噪声余量允许时保留轻微颗粒。",
                minimumValue: 0,
                maximumValue: 1,
                expectedEffect: "增加克制的摄影质感。",
                fallbackBehavior: "低照度或噪声风险场景立即关闭。"
            ))
        }
        if result.isEmpty {
            result.append(PhotographyPlannedAdjustment(
                targetRegion: .global,
                adjustmentType: .tonalCurve,
                intensity: recipe.toneCurveAmount,
                confidence: 0.8,
                reason: "即使原片没有明显技术缺陷，仍执行由本图摄影表达目标求解的影调曲线。",
                minimumValue: 0,
                maximumValue: 1,
                expectedEffect: "实现本图目标黑位、中间调层次和高光组织，不以接近原图为目标。",
                fallbackBehavior: "仅在真实渲染故障时重新求解对应参数，不回退到保守旧配方。"
            ))
        }
        return result
    }

    private func plannedAdjustment(
        for problem: PhotoProblem,
        recipe: AutomaticEditingRecipe,
        intent: PhotographyCandidateIntent
    ) -> PhotographyPlannedAdjustment {
        let definition: (PhotographyAdjustmentType, Float, Float, Float)
        switch problem.kind {
        case .underexposed, .overexposed:
            definition = (.globalExposure, recipe.exposureEV, -10, 10)
        case .clippedHighlights:
            definition = (.highlightRecovery, 1 - recipe.highlightAmount, 0, 1)
        case .blockedShadows:
            definition = (.shadowRecovery, recipe.shadowAmount, -1, 1)
        case .flatContrast, .harshContrast:
            definition = (.tonalCurve, recipe.toneCurveAmount, 0, 1)
        case .coolCast, .warmCast, .greenCast:
            definition = (.whiteBalance, recipe.temperatureShift, -6_499, Float.greatestFiniteMagnitude)
        case .oversaturated:
            definition = (.saturation, recipe.saturation, 0, 2)
        case .noiseRisk:
            definition = (.noiseReduction, recipe.noiseReductionAmount, 0, 0.1)
        case .backlitSubject:
            definition = (.localExposure, recipe.subjectExposureEV, -10, 10)
        case .regionalUnderexposure:
            definition = (.dodgeAndBurn, recipe.shadowZoneExposureEV, -10, 10)
        case .regionalFlatness:
            definition = (.localContrast, recipe.localContrastAmount, 0, 1)
        case .regionalHighlightRisk:
            definition = (.highlightRecovery, abs(recipe.highlightZoneExposureEV), 0, 10)
        }
        return PhotographyPlannedAdjustment(
            targetRegion: problem.affectedRegions.first ?? .global,
            adjustmentType: definition.0,
            intensity: definition.1,
            confidence: problem.confidence,
            reason: "\(intent.rawValue)：\(problem.evidence)",
            minimumValue: definition.2,
            maximumValue: definition.3,
            expectedEffect: problem.recommendation,
            fallbackBehavior: problem.risk
        )
    }

    private func rationale(
        intent: PhotographyCandidateIntent,
        analysis: PhotoAnalysis,
        problems: PhotoProblemReport
    ) -> String {
        let evidence = problems.problems
            .map { "\($0.kind.title)(\($0.severity.title))" }
            .joined(separator: "、")
        return String(
            format: "%@候选由本图问题[%@]与实测亮度 %.1f%%、动态范围 %.1f%%、噪声 %.1f%%、主体置信度 %.0f%%共同派生；只改变有证据的轴，不统一缩放白平衡、HSL 或全部参数。",
            intent.rawValue,
            evidence.isEmpty ? "无明显问题" : evidence,
            analysis.averageLuminance * 100,
            analysis.contrastRange * 100,
            analysis.noiseEstimate * 100,
            analysis.subjectPriorityProfile.confidence * 100
        )
    }
}

