import AVFoundation
import Combine
import CoreGraphics
import CoreTransferable
import UniformTypeIdentifiers
import Foundation
import PhotosUI
import SwiftUI

@MainActor
final class CameraViewModel: ObservableObject {
    @Published private(set) var state: CameraState = .idle
    @Published var capturedPhoto: CapturedPhoto?
    @Published var errorMessage: String?
    @Published private(set) var saveState: SaveState = .idle
    @Published private(set) var processingState: ProcessingState = .idle
    @Published private(set) var zoomFactor: CGFloat = 1.0
    @Published private(set) var maximumZoomFactor: CGFloat = 1.0
    @Published private(set) var diagnosticBatchProgress: DiagnosticBatchProgress?
    @Published var diagnosticBatchArchive: DiagnosticBatchArchive?
    @Published private(set) var recoverableOriginalCount = 0
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    @Published var useODD = true
    @Published private(set) var interruptedSession: URL?
#endif

    private var work: Task<Void, Never>?
    private var workID: UUID?
    private var backgrounded = false
    let cameraManager = CameraManager()
    private let originalRetentionStore: OriginalPhotoRetentionStore
    private var recoverableOriginals: [OriginalRetentionReceipt] = []
    private var reconciliationCaptureIDs: Set<UUID> = []

    init(originalRetentionStore: OriginalPhotoRetentionStore = .shared) {
        self.originalRetentionStore = originalRetentionStore
        cameraManager.$state
            .receive(on: DispatchQueue.main)
            .assign(to: &$state)

        cameraManager.$zoomFactor
            .receive(on: DispatchQueue.main)
            .assign(to: &$zoomFactor)

        cameraManager.$maximumZoomFactor
            .receive(on: DispatchQueue.main)
            .assign(to: &$maximumZoomFactor)
    }

    func onAppear() {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        interruptedSession = ODDSessions.lastReport()
#endif
        cameraManager.prepare()
        Task { await initializeOriginalRecovery() }
    }

    func onDisappear() {
        cameraManager.stopSession()
    }

    func enteredBackground() {
        backgrounded = true
        cancelProcessing()
        cameraManager.stopSession()
    }

    func becameActive() {
        backgrounded = false
        if !processingState.isProcessing, capturedPhoto == nil { cameraManager.startSession() }
    }

    func cancelProcessing() {
        work?.cancel()
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        if let workID { ODDSessions.cancel(id: workID) }
#endif
    }

    private func launch(id: UUID, _ body: @MainActor @escaping () async -> Void) {
        workID = id
        processingState = .analyzing
        cameraManager.stopSession()
        work = Task { [weak self] in
            guard let self else { return }
            defer {
                work = nil
                workID = nil
                processingState = .idle
                diagnosticBatchProgress = nil
                if !backgrounded, capturedPhoto == nil { cameraManager.startSession() }
            }
            await body()
        }
        if backgrounded { cancelProcessing() }
    }

    func switchCamera() {
        guard !processingState.isProcessing else { return }
        cameraManager.switchCamera()
    }

    func capturePhoto() {
        guard !processingState.isProcessing, state == .ready else { return }
        processingState = .analyzing
        errorMessage = nil
        cameraManager.capturePhoto { [weak self] result in
            Task { @MainActor in
                switch result {
                case .success(let photo):
                    self?.processCapturedPhoto(photo)
                case .failure(let error):
                    self?.processingState = .idle
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func loadPhoto(_ item: PhotosPickerItem, id: UUID, source: String) async throws -> AlbumFile {
        try Task.checkCancellation()
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        return try await ODDSessions.transfer(id: id, source: source) {
            try await AlbumFile.receive(item)
        }
#else
        return try await AlbumFile.receive(item)
#endif
    }

    func processAlbumItem(_ item: PhotosPickerItem) {
        guard !processingState.isProcessing else { return }
        let id = UUID()
        errorMessage = nil
        saveState = .idle
        launch(id: id) { [self] in
            do {
                let file = try await loadPhoto(item, id: id, source: "album")
                defer { file.discard() }
                processingState = .rendering
                let result: CapturedPhoto
                do {
                    result = try await PhotoWork.run(id: id, source: "album") {
                        try PhotoProcessingPipeline.processAlbumFile(file.url, id: id)
                    }
                } catch {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                    // Keep only decodable, genuinely rejected ODD evidence.
                    // Invalid and unsupported files never go through another decode.
                    if let failure = error as? ODDRejection, !Task.isCancelled {
                        let input = try PhotoProcessingPipeline.albumInput(file.url, id: id)
                        capturedPhoto = ODDExport.rejected(input, error: failure).attachingRunEvidence()
                        saveState = .failed("ODD 无可交付成片。原图仍在相册。")
                        return
                    }
#endif
                    throw error
                }
                processingState = .finalizing
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                capturedPhoto = result.attachingRunEvidence()
#else
                capturedPhoto = result
#endif
            } catch is CancellationError {
                errorMessage = nil
            } catch {
                errorMessage = "相册处理失败，原图仍在相册：\(error.localizedDescription)"
            }
        }
    }

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    func processHistoricalDiagnostic(_ item: PhotosPickerItem) {
        guard !processingState.isProcessing else { return }
        let id = UUID()
        errorMessage = nil
        saveState = .idle
        launch(id: id) { [self] in
            do {
                let file = try await loadPhoto(item, id: id, source: "historical_diagnostic")
                defer { file.discard() }
                processingState = .rendering
                capturedPhoto = try await PhotoWork.run(id: id, source: "historical_diagnostic") {
                    let input = CapturedPhoto(id: id, originalImageData: try file.map(), capturedAt: Date(),
                                              isDiagnosticImport: true)
                    return try PhotoProcessingPipeline().process(input)
                }
            } catch is CancellationError { return }
            catch { errorMessage = "历史诊断失败：\(error.localizedDescription)" }
        }
    }
#endif

    /// A alone enters the legacy pipeline. T is mapped only after rendering.
    func processValidationPair(_ pair: [PhotosPickerItem], oracle: Bool) {
        guard !processingState.isProcessing, pair.count == 2 else { return }
        let id = UUID()
        let route = oracle ? "legacy_oracle" : "legacy_task2a"
        errorMessage = nil
        discardBatchArchive()
        launch(id: id) { [self] in
            do {
                let file = try await loadPhoto(pair[0], id: id, source: route)
                defer { file.discard() }
                processingState = .rendering
                let result = try await PhotoWork.run(id: id, source: route) {
                    let input = CapturedPhoto(id: id, originalImageData: try file.map(), capturedAt: Date(),
                                              isDiagnosticImport: true)
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
                    if oracle {
                        return try PhotoProcessingPipeline(configuration: .ptLearnOracleDiagnostic).process(input)
                    }
#endif
                    return try PhotoProcessingPipeline().process(input)
                }
                processingState = .finalizing
                let target = try await loadPhoto(pair[1], id: id, source: route + "_target")
                defer { target.discard() }
                let archiveURL = try await PhotoWork.run(id: id, source: route + "_zip") {
                    try DiagnosticBundleExporter().makeArchive(
                        for: result, externalResearchTargetData: try target.map()
                    )
                }
                diagnosticBatchArchive = DiagnosticBatchArchive(
                    url: archiveURL, requestedCount: 1, completedCount: 1, failedCount: 0
                )
            } catch is CancellationError { return }
            catch { errorMessage = "A/T 本机渲染或导出失败：\(error.localizedDescription)" }
        }
    }

    private func discardBatchArchive() {
        if let url = diagnosticBatchArchive?.url { try? FileManager.default.removeItem(at: url) }
        diagnosticBatchArchive = nil
    }

    /// Runs the exact production analysis/solver/Core Image pipeline for up to
    /// seven private library assets. Processing is deliberately serial: only
    /// one original and one full-resolution CapturedPhoto are resident at a
    /// time, then its self-contained ZIP is written before advancing.
    func processImportedPhotoBatch(_ items: [PhotosPickerItem]) {
        guard !processingState.isProcessing else { return }
        let selectedItems = Array(items.prefix(7))
        guard !selectedItems.isEmpty else {
            errorMessage = "请至少选择一张诊断原图。"
            return
        }

        errorMessage = nil
        discardBatchArchive()
        diagnosticBatchProgress = DiagnosticBatchProgress(
            completedCount: 0,
            totalCount: selectedItems.count,
            currentItem: 1,
            failureCount: 0
        )

        let id = UUID()
        launch(id: id) { [self] in
            var completedCases: [DiagnosticBatchCase] = []
            var failures: [DiagnosticBatchFailure] = []

            for (offset, item) in selectedItems.enumerated() {
                if Task.isCancelled { break }
                let index = offset + 1
                diagnosticBatchProgress = DiagnosticBatchProgress(
                    completedCount: completedCases.count,
                    totalCount: selectedItems.count,
                    currentItem: index,
                    failureCount: failures.count
                )

                var sourceHash: String?
                do {
                    let file = try await loadPhoto(item, id: id, source: "legacy_batch")
                    defer { file.discard() }
                    processingState = .rendering
                    let processed = try await PhotoWork.run(id: id, source: "legacy_batch") {
                        let input = CapturedPhoto(originalImageData: try file.map(), capturedAt: Date(),
                                                  isDiagnosticImport: true)
                        return try PhotoProcessingPipeline().process(input)
                    }
                    processingState = .finalizing
                    let preparedCase = try await PhotoWork.run(id: id, source: "legacy_batch_case_zip") {
                        let individualArchive = try DiagnosticBundleExporter().makeArchive(for: processed)
                        let imageDirectory = FileManager.default.temporaryDirectory
                            .appendingPathComponent("XiaoSuCamera_BatchCase_\(UUID().uuidString)", isDirectory: true)
                        try FileManager.default.createDirectory(
                            at: imageDirectory,
                            withIntermediateDirectories: true
                        )
                        var blindImages: [DiagnosticBatchImageFile] = []
                        let ext = DiagnosticBundleExporter.imageFileExtension(processed.originalImageData)
                        let originalURL = imageDirectory.appendingPathComponent("A_original." + ext)
                        try processed.originalImageData.write(to: originalURL, options: .atomic)
                        blindImages.append(DiagnosticBatchImageFile(
                            identifier: "A",
                            fileURL: originalURL,
                            technicalStatus: "source",
                            eligibleForPreference: false
                        ))

                        if !processed.editedImageData.isEmpty {
                            let formalBURL = imageDirectory.appendingPathComponent("B_formal_output.jpg")
                            try processed.editedImageData.write(to: formalBURL, options: .atomic)
                            let formalBStatus = processed.qualityCheck?.status.rawValue ?? "notRun"
                            blindImages.append(DiagnosticBatchImageFile(
                                identifier: "B",
                                fileURL: formalBURL,
                                technicalStatus: formalBStatus,
                                eligibleForPreference: processed.qualityCheck.map {
                                    $0.status != .failed
                                } ?? false
                            ))
                        }

                        for identifier in ["D", "E1", "E2", "V2-1", "V2-2", "V2-3", "V2-AUTO"] {
                            guard let candidate = processed.diagnosticCandidates.first(where: { $0.identifier == identifier }) else {
                                continue
                            }
                            guard let preview = DiagnosticBundleExporter.resolvedPreview(
                                for: candidate,
                                in: processed.processingStagePreviews
                            ) else {
                                continue
                            }
                            let quality = candidate.qualityStatus ?? "notRun"
                            let qualityLower = quality.lowercased()
                            let eligible = candidate.states.contains(.executed)
                                && !candidate.states.contains(.rejected)
                                && !qualityLower.contains("failed")
                            let fileURL = imageDirectory.appendingPathComponent("\(identifier)_candidate.jpg")
                            try preview.imageData.write(to: fileURL, options: .atomic)
                            blindImages.append(DiagnosticBatchImageFile(
                                identifier: identifier,
                                fileURL: fileURL,
                                technicalStatus: quality,
                                eligibleForPreference: eligible
                            ))
                        }
                        return (individualArchive, blindImages, DiagnosticBundleExporter.sourceSHA256(processed.originalImageData))
                    }
                    sourceHash = preparedCase.2
                    let summaries = processed.diagnosticCandidates.map { candidate in
                        DiagnosticBatchCandidateSummary(
                            identifier: candidate.identifier,
                            states: candidate.states.map(\.rawValue),
                            qualityStatus: candidate.qualityStatus ?? "notRun",
                            humanAestheticStatus: candidate.humanAestheticStatus
                        )
                    }
                    completedCases.append(DiagnosticBatchCase(
                        index: index,
                        sourceHash: sourceHash ?? "unknown",
                        archiveURL: preparedCase.0,
                        candidates: summaries,
                        blindImages: preparedCase.1
                    ))
                } catch {
                    AppLogger.imageEngine.error(
                        "批量诊断第 \(index) 张失败：\(error.localizedDescription)"
                    )
                    failures.append(DiagnosticBatchFailure(
                        index: index,
                        sourceHash: sourceHash,
                        reason: error.localizedDescription
                    ))
                }

                diagnosticBatchProgress = DiagnosticBatchProgress(
                    completedCount: completedCases.count,
                    totalCount: selectedItems.count,
                    currentItem: min(index + 1, selectedItems.count),
                    failureCount: failures.count
                )
                processingState = .analyzing
            }

            do {
                processingState = .finalizing
                let archive = try await PhotoWork.run(id: id, source: "legacy_batch_zip") { [completedCases, failures] in
                    try DiagnosticBatchBundleExporter().makeArchive(
                        requestedCount: selectedItems.count,
                        cases: completedCases,
                        failures: failures
                    )
                }
                diagnosticBatchArchive = archive
                if archive.failedCount > 0 {
                    errorMessage = "批量取证完成：成功 \(archive.completedCount) 张，失败 \(archive.failedCount) 张。失败原因已写入 ZIP。"
                }
            } catch is CancellationError {
                errorMessage = nil
            } catch {
                AppLogger.imageEngine.error("批量诊断打包失败：\(error.localizedDescription)")
                errorMessage = "批量诊断打包失败：\(error.localizedDescription)"
            }

            for item in completedCases {
                try? FileManager.default.removeItem(at: item.archiveURL)
                if let imageDirectory = item.blindImages.first?.fileURL.deletingLastPathComponent() {
                    try? FileManager.default.removeItem(at: imageDirectory)
                }
            }

            diagnosticBatchProgress = nil
            processingState = .idle
        }
    }

    func focusAndExpose(at point: CGPoint) {
        cameraManager.focusAndExpose(at: point)
    }

    func setZoomFactor(_ factor: CGFloat) {
        guard state == .ready, !processingState.isProcessing else { return }
        cameraManager.setZoomFactor(factor)
    }

    func dismissPreview() {
        guard !saveState.isSaving else { return }
        if !backgrounded { cameraManager.startSession() }
        capturedPhoto = nil
        saveState = .idle
        processingState = .idle
        Task { await refreshRecoverableOriginals() }
    }

    func restoreLatestPendingOriginal() {
        guard !processingState.isProcessing else { return }
        Task {
            await refreshRecoverableOriginals()
            guard let receipt = recoverableOriginals.first else { return }
            do {
                let data = try await originalRetentionStore.originalData(for: receipt)
                capturedPhoto = CapturedPhoto(
                    id: receipt.captureID,
                    originalImageData: data,
                    capturedAt: receipt.capturedAt,
                    originalRetentionReceipt: receipt
                )
                if case .needsReconciliation(let reason) = receipt.state {
                    saveState = .needsReconciliation(reason)
                } else if reconciliationCaptureIDs.contains(receipt.captureID) {
                    saveState = .needsReconciliation(
                        "正式成片的 Photos 提交状态无法确认；已停止自动重试以避免重复资产。"
                    )
                } else {
                    saveState = .idle
                }
                errorMessage = nil
            } catch {
                errorMessage = "恢复原图失败：\(error.localizedDescription)"
            }
        }
    }

    func saveCapturedPhoto() {
        guard let capturedPhoto else { return }
        guard !saveState.isSaving, !saveState.isCompleted else { return }
        if capturedPhoto.isAlbumImport, !capturedPhoto.hasCompletedProcessing { return }
        saveState = capturedPhoto.hasCompletedProcessing ? .saving : .savingOriginalOnly
        Task {
            do {
                let result: PhotoLibrarySaveResult
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                if capturedPhoto.hasCompletedProcessing, capturedPhoto.oddEvidence != nil {
                    result = try await ODDSessions.transfer(
                        id: capturedPhoto.id, source: capturedPhoto.isAlbumImport ? "album_save" : "shutter_save",
                        stage: "Photos.addOnly"
                    ) { try await PhotoLibraryManager.savePhotos(capturedPhoto) }
                } else {
                    result = try await PhotoLibraryManager.savePhotos(capturedPhoto)
                }
#else
                result = try await PhotoLibraryManager.savePhotos(capturedPhoto)
#endif
                guard self.capturedPhoto?.id == capturedPhoto.id else { return }
                errorMessage = nil
                switch result {
                case .albumEdit(let hash, let reused):
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                    self.capturedPhoto = capturedPhoto.recordingAlbumSave(hash: hash, reused: reused).attachingSaveEvidence()
#endif
                    saveState = .saved
                case .diagnosticAssets:
                    saveState = .savedDiagnosticBundle
                case .originalMemoryRescue(let receipt):
                    self.capturedPhoto = capturedPhoto
                        .replacingOriginalRetentionReceipt(receipt)
                    saveState = .savedOriginalMemoryRescue
                case .captured(let outcome):
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                    self.capturedPhoto = capturedPhoto.recordingODDSave(outcome).attachingSaveEvidence()
#else
                    self.capturedPhoto = capturedPhoto
                        .replacingOriginalRetentionReceipt(outcome.originalReceipt)
#endif
                    saveState = outcome.editedAssetIdentifier == nil
                        ? .savedOriginalOnly
                        : .saved
                }
                await refreshRecoverableOriginals()
            } catch {
                guard self.capturedPhoto?.id == capturedPhoto.id else { return }
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                if capturedPhoto.oddEvidence != nil {
                    self.capturedPhoto = capturedPhoto.attachingSaveEvidence()
                }
#endif
                errorMessage = error.localizedDescription
                if let coordinatorError = error as? PhotoSaveCoordinatorError {
                    switch coordinatorError {
                    case .needsReconciliation(let reason),
                         .confirmationUnknown(let reason):
                        saveState = .needsReconciliation(reason)
                    default:
                        saveState = .failed(error.localizedDescription)
                    }
                } else {
                    saveState = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func processCapturedPhoto(_ photo: CapturedPhoto) {
        errorMessage = nil
        saveState = .idle
        processingState = .analyzing
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        let renderWithODD = useODD && !photo.isDiagnosticImport
#endif

        launch(id: photo.id) { [self] in
            let preparedPhoto: CapturedPhoto
            if !OriginalRetentionPolicy.shouldStageNewCapture(
                isDiagnosticImport: photo.isDiagnosticImport
            ) {
                preparedPhoto = photo
            } else {
                do {
                    let receipt = try await originalRetentionStore.stageOriginal(
                        data: photo.originalImageData,
                        captureID: photo.id,
                        capturedAt: photo.capturedAt
                    )
                    preparedPhoto = photo.replacingOriginalRetentionReceipt(receipt)
                    await refreshRecoverableOriginals()
                } catch {
                    // The image file and manifest are separate durability units. If
                    // the verified image reached its final name but manifest commit
                    // was interrupted, retry the same idempotent stage operation.
                    // Do not invoke cold-launch reconciliation during this process.
                    if let recovered = try? await originalRetentionStore.stageOriginal(
                        data: photo.originalImageData,
                        captureID: photo.id,
                        capturedAt: photo.capturedAt
                    ) {
                        preparedPhoto = photo.replacingOriginalRetentionReceipt(recovered)
                        await refreshRecoverableOriginals()
                        AppLogger.imageEngine.warning(
                            "原图 manifest 写入中断后已由完整文件恢复：\(photo.id.uuidString)"
                        )
                    } else {
                        let receipt = OriginalRetentionReceipt.memoryOnly(
                            captureID: photo.id,
                            data: photo.originalImageData,
                            capturedAt: photo.capturedAt,
                            reason: error.localizedDescription
                        )
                        capturedPhoto = photo.replacingOriginalRetentionReceipt(receipt)
                        saveState = .originalRetentionFailed(error.localizedDescription)
                        errorMessage = "原图私有暂存失败，已停止 AI 后期；请立即保存内存中的原图。"
                        processingState = .idle
                        return
                    }
                }
            }

            processingState = .rendering
            do {
                let processedPhoto = try await PhotoWork.run(id: preparedPhoto.id, source: "shutter") {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                    return try PhotoProcessingPipeline.processShutter(preparedPhoto, useODD: renderWithODD)
#else
                    return try PhotoProcessingPipeline().process(preparedPhoto)
#endif
                }
                processingState = .finalizing
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                capturedPhoto = processedPhoto.attachingRunEvidence()
#else
                capturedPhoto = processedPhoto
#endif
            } catch is CancellationError {
                errorMessage = "已取消后期，原图可从待保存列表恢复。"
            } catch {
                AppLogger.imageEngine.error("照片处理失败：\(error.localizedDescription)")
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
                if let processingError = error as? PhotoProcessingError,
                   case let .formalBRejected(_, evidence) = processingError {
                    capturedPhoto = preparedPhoto.replacingRejectedFormalBEvidence(evidence)
                } else {
                    capturedPhoto = preparedPhoto
                }
#else
                capturedPhoto = preparedPhoto
#endif
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                if renderWithODD {
                    capturedPhoto = ODDExport.rejected(preparedPhoto, error: error).attachingRunEvidence()
                }
#endif
                saveState = .processingFailedOriginalAvailable
                errorMessage = "照片处理失败，原图安全副本仍可恢复：\(error.localizedDescription)"
                processingState = .idle
            }
        }
    }

    private func initializeOriginalRecovery() async {
        do {
            let report = try await originalRetentionStore.reconcileAfterColdLaunch()
            applyRecoveryReport(report)

            let cutoff = Date().addingTimeInterval(-30 * 24 * 60 * 60)
            let cleanup = try await originalRetentionStore.cleanupConfirmedOriginals(
                olderThan: cutoff
            )
            for issue in cleanup.issues {
                AppLogger.imageEngine.warning("已确认原图清理：\(issue)")
            }
        } catch {
            AppLogger.imageEngine.error("原图冷启动协调失败：\(error.localizedDescription)")
        }
    }

    private func refreshRecoverableOriginals() async {
        do {
            let report = try await originalRetentionStore.recoverySnapshot()
            applyRecoveryReport(report)
        } catch {
            AppLogger.imageEngine.error("原图恢复索引读取失败：\(error.localizedDescription)")
        }
    }

    private func applyRecoveryReport(_ report: OriginalRetentionRecoveryReport) {
        recoverableOriginals = report.recoverableOriginals
        recoverableOriginalCount = report.recoverableOriginals.count
        reconciliationCaptureIDs = Set(
            report.needsReconciliation.map(\.captureID)
        )
        for issue in report.issues {
            AppLogger.imageEngine.warning("原图恢复协调：\(issue)")
        }
    }
}

private enum DiagnosticBatchProcessingError: LocalizedError {
    case emptyImport

    var errorDescription: String? {
        switch self {
        case .emptyImport:
            return "所选原图无法读取或内容为空。"
        }
    }
}


/// Photos only lends the provider URL during FileRepresentation's callback.
/// Copy while it is valid; only the resulting read-only mapping survives
/// unlink at the end of this operation. No fallback to loading the whole asset.
private final class AlbumFile: Transferable, Sendable {
    let url: URL

    private init(copying providerURL: URL) throws {
        let file = FileManager.default
        let dir = file.temporaryDirectory.appendingPathComponent("PhotoImport-\(UUID().uuidString)", isDirectory: true)
        url = dir.appendingPathComponent("asset")
        try file.createDirectory(at: dir, withIntermediateDirectories: false,
                                 attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        do {
            try Task.checkCancellation()
            try file.copyItem(at: providerURL, to: url)
            try file.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path)
            try Task.checkCancellation()
        } catch {
            try? file.removeItem(at: dir)
            throw error
        }
    }

    func map() throws -> Data {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard !data.isEmpty else { throw DiagnosticBatchProcessingError.emptyImport }
        return data
    }

    func discard() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    deinit { discard() }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try AlbumFile(copying: received.file)
        }
    }

    static func receive(_ item: PhotosPickerItem) async throws -> AlbumFile {
        guard let result = try await item.loadTransferable(type: AlbumFile.self) else {
            throw DiagnosticBatchProcessingError.emptyImport
        }
        try Task.checkCancellation()
        return result
    }
}
