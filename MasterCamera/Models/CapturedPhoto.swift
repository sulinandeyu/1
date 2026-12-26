import Foundation
import UIKit

struct CapturedPhoto: Identifiable, Equatable, Sendable {
    let id: UUID
    let originalImageData: Data
    let editedImageData: Data
    let capturedAt: Date
    // The source is already in Photos. Never treat it as a new shutter capture
    // (which would stage and save A) or request the historical candidate fan-out.
    let isAlbumImport: Bool
    let isDiagnosticImport: Bool
    let skinMask: NormalizedPhotoMask?
    let analysis: PhotoAnalysis?
    let problemReport: PhotoProblemReport?
    let decision: PhotographyDecision?
    let qualityCheck: QualityCheckResult?
    let processingDiagnostics: ImageProcessingDiagnostics?
    let differenceImageData: Data?
    let processingStagePreviews: [ProcessingStagePreview]
    let diagnosticCandidates: [DiagnosticCandidateEvidence]
    let originalRetentionReceipt: OriginalRetentionReceipt?
    /// Internal-only evidence for a rendered formal-B candidate that was
    /// rejected by technical quality. It is never treated as a deliverable B or
    /// saved automatically, but can be exported locally by an authorised build.
    let rejectedFormalBEvidence: RejectedFormalBEvidence?

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    struct ODDEvidence: Equatable, Sendable {
        let captureID: UUID
        let name: String
        let trace: String
        let diagnostics: String
        let record: Data
        var rejection: String?
        var confirmedEditedSHA256: String?
        var reusedEditedAsset: Bool?
        var memorySession: Data?
        var saveSession: Data?
    }

    private(set) var oddEvidence: ODDEvidence?

    // ODD has its own render receipt. Never fabricate a historical B decision
    // or a passed B quality check to make the result eligible for saving.
    func completingODD(jpeg: Data, evidence: ODDEvidence) -> CapturedPhoto {
        var result = CapturedPhoto(
            id: id,
            originalImageData: originalImageData,
            editedImageData: jpeg,
            capturedAt: capturedAt,
            isAlbumImport: isAlbumImport,
            skinMask: skinMask,
            originalRetentionReceipt: originalRetentionReceipt
        )
        result.oddEvidence = evidence
        return result
    }

    func attachingRunEvidence() -> CapturedPhoto {
        guard oddEvidence != nil, let data = ODDSessions.recent(),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["id"] as? String == id.uuidString else { return self }
        var result = self
        result.oddEvidence?.memorySession = data
        return result
    }

    func recordingAlbumSave(hash: String, reused: Bool) -> CapturedPhoto {
        guard isAlbumImport, hasCompletedProcessing, oddEvidence != nil else { return self }
        var result = self
        result.oddEvidence?.confirmedEditedSHA256 = hash
        result.oddEvidence?.reusedEditedAsset = reused
        return result
    }

    func attachingSaveEvidence() -> CapturedPhoto {
        guard oddEvidence != nil, let data = ODDSessions.transferRecord(),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["id"] as? String == id.uuidString,
              json["source"] as? String == (isAlbumImport ? "album_save" : "shutter_save"),
              (json["details"] as? [String: String])?["transferStage"] == "Photos.addOnly"
        else { return self }
        var result = self
        result.oddEvidence?.saveSession = data
        return result
    }

    // Bind a successful Photos transaction to the immutable payload sent by
    // savePhotos. Add-only access does not permit reading the asset back.
    func recordingODDSave(_ outcome: PhotoLibrarySaveOutcome) -> CapturedPhoto {
        let receipt = outcome.originalReceipt
        var result = replacingOriginalRetentionReceipt(receipt)
        guard oddEvidence != nil, hasCompletedProcessing,
              receipt.captureID == id, receipt.isCommittedToPhotoLibrary,
              outcome.editedAssetIdentifier?.isEmpty == false else { return result }
        result.oddEvidence?.confirmedEditedSHA256 = DiagnosticBundleExporter.sourceSHA256(editedImageData)
        result.oddEvidence?.reusedEditedAsset = outcome.editedWasAlreadySaved
        return result
    }
#endif

    init(
        id: UUID = UUID(),
        originalImageData: Data,
        editedImageData: Data? = nil,
        capturedAt: Date,
        isDiagnosticImport: Bool = false,
        isAlbumImport: Bool = false,
        skinMask: NormalizedPhotoMask? = nil,
        analysis: PhotoAnalysis? = nil,
        problemReport: PhotoProblemReport? = nil,
        decision: PhotographyDecision? = nil,
        qualityCheck: QualityCheckResult? = nil,
        processingDiagnostics: ImageProcessingDiagnostics? = nil,
        differenceImageData: Data? = nil,
        processingStagePreviews: [ProcessingStagePreview] = [],
        diagnosticCandidates: [DiagnosticCandidateEvidence] = [],
        originalRetentionReceipt: OriginalRetentionReceipt? = nil,
        rejectedFormalBEvidence: RejectedFormalBEvidence? = nil
    ) {
        self.id = id
        self.originalImageData = originalImageData
        // A newly captured/imported photo has no AI result yet. Keeping this empty is
        // intentional: copying the original bytes here made an unprocessed capture look
        // like a valid edited deliverable to every downstream caller.
        self.editedImageData = editedImageData ?? Data()
        self.capturedAt = capturedAt
        self.isDiagnosticImport = isDiagnosticImport
        self.isAlbumImport = isAlbumImport && !isDiagnosticImport
        self.skinMask = skinMask
        self.analysis = analysis
        self.problemReport = problemReport
        self.decision = decision
        self.qualityCheck = qualityCheck
        self.processingDiagnostics = processingDiagnostics
        self.differenceImageData = differenceImageData
        self.processingStagePreviews = processingStagePreviews
        self.diagnosticCandidates = diagnosticCandidates
        self.originalRetentionReceipt = originalRetentionReceipt
        self.rejectedFormalBEvidence = rejectedFormalBEvidence
    }

    var originalImage: UIImage? {
        UIImage(data: originalImageData)
    }

    var editedImage: UIImage? {
        guard !editedImageData.isEmpty else { return nil }
        return UIImage(data: editedImageData)
    }

    var hasCompletedProcessing: Bool {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        if let oddEvidence {
            return oddEvidence.captureID == id && oddEvidence.rejection == nil
                && !isDiagnosticImport && !editedImageData.isEmpty && editedImageData != originalImageData
        }
#endif
        guard let qualityCheck else { return false }
        return !editedImageData.isEmpty
            && analysis != nil
            && decision != nil
            && qualityCheck.status != .failed
    }

    var hasRecoverableOriginal: Bool {
        originalRetentionReceipt?.hasRecoverableOriginal == true
            || !originalImageData.isEmpty
    }

    func replacingOriginalRetentionReceipt(
        _ receipt: OriginalRetentionReceipt?
    ) -> CapturedPhoto {
        var result = CapturedPhoto(
            id: id,
            originalImageData: originalImageData,
            editedImageData: editedImageData,
            capturedAt: capturedAt,
            isDiagnosticImport: isDiagnosticImport,
            isAlbumImport: isAlbumImport,
            skinMask: skinMask,
            analysis: analysis,
            problemReport: problemReport,
            decision: decision,
            qualityCheck: qualityCheck,
            processingDiagnostics: processingDiagnostics,
            differenceImageData: differenceImageData,
            processingStagePreviews: processingStagePreviews,
            diagnosticCandidates: diagnosticCandidates,
            originalRetentionReceipt: receipt,
            rejectedFormalBEvidence: rejectedFormalBEvidence
        )
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        result.oddEvidence = oddEvidence
#endif
        return result
    }

    func replacingRejectedFormalBEvidence(
        _ evidence: RejectedFormalBEvidence?
    ) -> CapturedPhoto {
        CapturedPhoto(
            id: id,
            originalImageData: originalImageData,
            editedImageData: editedImageData,
            capturedAt: capturedAt,
            isDiagnosticImport: isDiagnosticImport,
            isAlbumImport: isAlbumImport,
            skinMask: skinMask,
            analysis: analysis,
            problemReport: problemReport,
            decision: decision,
            qualityCheck: qualityCheck,
            processingDiagnostics: processingDiagnostics,
            differenceImageData: differenceImageData,
            processingStagePreviews: processingStagePreviews,
            diagnosticCandidates: diagnosticCandidates,
            originalRetentionReceipt: originalRetentionReceipt,
            rejectedFormalBEvidence: evidence
        )
    }

    var differenceImage: UIImage? {
        guard let differenceImageData else { return nil }
        return UIImage(data: differenceImageData)
    }
}

struct RejectedFormalBEvidence: Equatable, Sendable {
    let candidateImageData: Data
    let recipe: AutomaticEditingRecipe
    let initialQualityCheck: QualityCheckResult
    let finalQualityCheck: QualityCheckResult
    let analysis: PhotoAnalysis
    let regionalExecutionDetails: [String]
    let rejectionReason: String
}

