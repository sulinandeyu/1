import Photos

enum PhotoLibrarySaveResult: Equatable, Sendable {
    case captured(PhotoLibrarySaveOutcome)
    case originalMemoryRescue(OriginalRetentionReceipt)
    case albumEdit(hash: String, reused: Bool)
    case diagnosticAssets
}

private struct SystemPhotoLibraryAssetWriter: PhotoLibraryAssetWriting {
    func authorizationStatus() async -> PhotoLibraryWriteAuthorization {
        Self.mapped(PHPhotoLibrary.authorizationStatus(for: .addOnly))
    }

    func requestAuthorization() async -> PhotoLibraryWriteAuthorization {
        Self.mapped(await PHPhotoLibrary.requestAuthorization(for: .addOnly))
    }

    func createAsset(_ payload: PhotoLibraryAssetPayload) async throws -> String {
        let identifier = IdentifierBox()
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = payload.filename
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: payload.data, options: options)
            identifier.value = request.placeholderForCreatedAsset?.localIdentifier
        }
        guard let value = identifier.value, !value.isEmpty else {
            throw PhotoLibraryAssetWriterError.commitConfirmationUnknown(
                "Photos 事务可能已完成，但未返回资产标识。"
            )
        }
        return value
    }

    private static func mapped(_ status: PHAuthorizationStatus) -> PhotoLibraryWriteAuthorization {
        switch status {
        case .authorized, .limited:
            return .authorized
        case .notDetermined:
            return .notDetermined
        default:
            return .denied
        }
    }
}

private final class IdentifierBox: @unchecked Sendable {
    var value: String?
}

enum PhotoLibraryManager {
    private static let systemWriter = SystemPhotoLibraryAssetWriter()
    private static let albumEdits = AlbumEditSaver(writer: systemWriter)
    private static let saveCoordinator = PhotoSaveCoordinator(
        store: .shared,
        writer: systemWriter
    )
    private static let memoryRescueCoordinator = MemoryOriginalRescueCoordinator(
        writer: systemWriter
    )

    static func savePhoto(_ photo: CapturedPhoto) async throws -> PhotoLibrarySaveResult {
        try await savePhotos(photo)
    }

    static func savePhotos(_ photo: CapturedPhoto) async throws -> PhotoLibrarySaveResult {
        guard !photo.originalImageData.isEmpty else {
            throw PhotoLibraryError.invalidImageData
        }

        if photo.isAlbumImport {
            return try await albumEdits.save(photo)
        }
        if photo.isDiagnosticImport {
            guard photo.hasCompletedProcessing else {
                throw PhotoLibraryError.processingIncomplete
            }
            try await saveDiagnosticAssets(photo)
            return .diagnosticAssets
        }

        if let receipt = photo.originalRetentionReceipt,
           case .memoryOnly = receipt.state {
            let receipt = try await memoryRescueCoordinator.save(photo)
            return .originalMemoryRescue(receipt)
        }

        let approvedEdit = photo.hasCompletedProcessing
            ? photo.editedImageData
            : nil
        let result = try await saveCoordinator.save(
            CapturedPhotoSaveRequest(
                captureID: photo.id,
                capturedAt: photo.capturedAt,
                originalData: photo.originalImageData,
                originalReceipt: photo.originalRetentionReceipt,
                approvedEditedData: approvedEdit
            )
        )
        return .captured(result)
    }

    private static func saveDiagnosticAssets(_ photo: CapturedPhoto) async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        let authorized: Bool
        switch status {
        case .authorized, .limited:
            authorized = true
        case .notDetermined:
            let requested = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            authorized = requested == .authorized || requested == .limited
        default:
            authorized = false
        }
        guard authorized else { throw PhotoLibraryError.permissionDenied }

        try await PHPhotoLibrary.shared().performChanges {
            let stamp = Int(photo.capturedAt.timeIntervalSince1970)
            let originalOptions = PHAssetResourceCreationOptions()
            originalOptions.originalFilename = "XiaoSuCamera_\(stamp)_Diagnostic_A_Original.jpg"
            let originalRequest = PHAssetCreationRequest.forAsset()
            originalRequest.addResource(
                with: .photo,
                data: photo.originalImageData,
                options: originalOptions
            )

            let editedOptions = PHAssetResourceCreationOptions()
            editedOptions.originalFilename = "XiaoSuCamera_\(stamp)_Diagnostic_B_Formal.jpg"
            let editedRequest = PHAssetCreationRequest.forAsset()
            editedRequest.addResource(
                with: .photo,
                data: photo.editedImageData,
                options: editedOptions
            )

            let diagnosticExports: [(identifier: String, filename: String)] = [
                ("C", "C_ReferenceCandidate"),
                ("D", "D_MeasuredAesthetic"),
                ("E1", "E1_SpatialEmphasis"),
                ("E2", "E2_RestrainedDepth"),
                ("M", "M_ManualRenderer")
            ]
            for export in diagnosticExports {
                let evidence = photo.diagnosticCandidates.first { $0.identifier == export.identifier }
                guard let candidate = DiagnosticBundleExporter.resolvedPreview(
                    for: evidence,
                    in: photo.processingStagePreviews
                ), !candidate.imageData.isEmpty else { continue }
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "XiaoSuCamera_\(stamp)_\(export.filename).jpg"
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: candidate.imageData, options: options)
            }
        }
    }
}

/// A selected asset is not a new capture. Within this import session a repeated
/// save may only acknowledge the same edited payload. No persistent shutter
/// receipt or new original asset is created for album edits.
actor AlbumEditSaver {
    private let writer: any PhotoLibraryAssetWriting
    private var saved: [UUID: String] = [:]
    private var unconfirmed: Set<UUID> = []
    private var active: Set<UUID> = []

    init(writer: any PhotoLibraryAssetWriting) { self.writer = writer }

    func save(_ photo: CapturedPhoto) async throws -> PhotoLibrarySaveResult {
        guard photo.isAlbumImport, !photo.isDiagnosticImport, photo.originalRetentionReceipt == nil,
              photo.hasCompletedProcessing else { throw PhotoLibraryError.processingIncomplete }
        let hash = OriginalPhotoRetentionStore.sha256(photo.editedImageData)
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        guard let evidence = photo.oddEvidence,
              let record = try JSONSerialization.jsonObject(with: evidence.record) as? [String: Any],
              record["sourceSHA256"] as? String == OriginalPhotoRetentionStore.sha256(photo.originalImageData),
              record["finalSHA256"] as? String == hash else { throw PhotoLibraryError.invalidImageData }
#endif
        guard !unconfirmed.contains(photo.id) else {
            throw PhotoSaveCoordinatorError.needsReconciliation("请先核对相册中导入的成片。")
        }
        if let previous = saved[photo.id] {
            guard previous == hash else { throw PhotoLibraryError.invalidImageData }
            return .albumEdit(hash: hash, reused: true)
        }
        guard active.insert(photo.id).inserted else { throw PhotoSaveCoordinatorError.saveInProgress }
        defer { active.remove(photo.id) }
        var authorization = await writer.authorizationStatus()
        if authorization == .notDetermined { authorization = await writer.requestAuthorization() }
        guard authorization == .authorized else { throw PhotoLibraryError.permissionDenied }
        do {
            let asset = try await writer.createAsset(.init(
                data: photo.editedImageData, filename: "XiaoSuCamera_\(photo.id.uuidString)_Edited.jpg"
            ))
            guard !asset.isEmpty else {
                throw PhotoLibraryAssetWriterError.commitConfirmationUnknown("Photos 未返回成片标识。")
            }
        } catch PhotoLibraryAssetWriterError.commitConfirmationUnknown(let reason) {
            unconfirmed.insert(photo.id)
            throw PhotoSaveCoordinatorError.confirmationUnknown(reason)
        }
        saved[photo.id] = hash
        return .albumEdit(hash: hash, reused: false)
    }
}

/// Process-lifetime idempotency for the emergency path where private staging
/// itself failed. There is deliberately no claim of crash-safe exactly-once
/// behavior because that would require the unavailable persistent store.
private actor MemoryOriginalRescueCoordinator {
    private let writer: any PhotoLibraryAssetWriting
    private var completed: [UUID: OriginalRetentionReceipt] = [:]
    private var inProgress: Set<UUID> = []

    init(writer: any PhotoLibraryAssetWriting) {
        self.writer = writer
    }

    func save(_ photo: CapturedPhoto) async throws -> OriginalRetentionReceipt {
        if let receipt = completed[photo.id] { return receipt }
        guard !inProgress.contains(photo.id) else {
            throw PhotoSaveCoordinatorError.saveInProgress
        }
        inProgress.insert(photo.id)
        defer { inProgress.remove(photo.id) }

        let current = await writer.authorizationStatus()
        let authorization: PhotoLibraryWriteAuthorization
        if current == .notDetermined {
            authorization = await writer.requestAuthorization()
        } else {
            authorization = current
        }
        guard authorization == .authorized else {
            throw PhotoLibraryError.permissionDenied
        }

        let stamp = Int(photo.capturedAt.timeIntervalSince1970)
        let identifier = try await writer.createAsset(
            PhotoLibraryAssetPayload(
                data: photo.originalImageData,
                filename: "XiaoSuCamera_\(stamp)_\(photo.id.uuidString)_Original_Rescue.jpg"
            )
        )
        let now = Date()
        let receipt = OriginalRetentionReceipt(
            captureID: photo.id,
            sha256: OriginalPhotoRetentionStore.sha256(photo.originalImageData),
            capturedAt: photo.capturedAt,
            relativePath: nil,
            state: .committedToPhotoLibrary(
                assetIdentifier: identifier,
                committedAt: now
            ),
            updatedAt: now
        )
        completed[photo.id] = receipt
        return receipt
    }
}

enum PhotoLibraryError: LocalizedError {
    case invalidImageData
    case processingIncomplete
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .invalidImageData:
            return "无法解码拍摄的图片。"
        case .processingIncomplete:
            return "AI 后期尚未完成或未通过质量检查，已阻止把原图保存为 AI 成片。"
        case .permissionDenied:
            return "需要相册写入权限才能保存照片；原图安全副本不会被删除。"
        }
    }
}

