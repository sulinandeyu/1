#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
import Foundation

/// Normal shutter and album results. Never invokes the historical engine or a Photos API.
enum ODDExport {
    /// Captured only after the user asks for the historical B in the preview.
    /// Keep the JPEG and its binding, not the entire legacy pipeline in memory.
    struct HistoricalComparison: Sendable {
        let captureID: UUID
        let sourceSHA256: String
        let jpeg: Data

        init(_ result: CapturedPhoto) throws {
            guard result.hasCompletedProcessing, !result.isDiagnosticImport,
                  result.oddEvidence == nil, result.decision != nil else {
                throw PhotoProcessingError.qualityValidationFailed("历史 B 不可用")
            }
            captureID = result.id
            sourceSHA256 = DiagnosticBundleExporter.sourceSHA256(result.originalImageData)
            jpeg = result.editedImageData
        }
    }

    private enum ExportError: LocalizedError {
        case mismatch
        case incompleteReplay

        var errorDescription: String? {
            switch self {
            case .mismatch: return "本次处理、原图、ODD 渲染记录或保存回执不一致，已停止导出。"
            case .incompleteReplay: return "ODD 候选或蒙版重放不完整，可选择仅导出数据。"
            }
        }
    }

    static func rejected(_ original: CapturedPhoto, error: Error) -> CapturedPhoto {
        let record: Data
        if let rejection = error as? ODDRejection {
            record = rejection.record
        } else {
            // Decode/encode errors may happen before a complete candidate trace exists.
            let hash = original.originalRetentionReceipt?.sha256
                ?? DiagnosticBundleExporter.sourceSHA256(original.originalImageData)
            record = (try? JSONSerialization.data(withJSONObject: [
                "sourceSHA256": hash, "state": "render_error", "error": error.localizedDescription
            ])) ?? Data()
        }
        return original.completingODD(jpeg: Data(), evidence: .init(
            captureID: original.id, name: "处理失败", trace: error.localizedDescription,
            diagnostics: "仅保留原图，无 ODD 成片", record: record, rejection: error.localizedDescription
        ))
    }

    static func makeArchive(
        for photo: CapturedPhoto, saveState: SaveState, includePhotos: Bool,
        historical: HistoricalComparison? = nil
    ) throws -> URL {
        let sha = DiagnosticBundleExporter.sourceSHA256
        let source = photo.originalImageData
        let originalHash = sha(source)
        guard !photo.isDiagnosticImport, !source.isEmpty, let evidence = photo.oddEvidence,
              evidence.captureID == photo.id,
              let record = try JSONSerialization.jsonObject(with: evidence.record) as? [String: Any],
              record["sourceSHA256"] as? String == originalHash else { throw ExportError.mismatch }
        if let receipt = photo.originalRetentionReceipt {
            guard receipt.captureID == photo.id, receipt.sha256 == originalHash else { throw ExportError.mismatch }
        }

        // The field contains a downscaled guide of A. Keep only its digest
        // in a data-only archive, even after an interrupted or rejected edit.
        var exportedRecord = evidence.record
        if !includePhotos && record["regionAtlasPixels"] != nil {
            var metadata = record
            metadata.removeValue(forKey: "regionAtlasPixels")
            exportedRecord = try JSONSerialization.data(withJSONObject: metadata,
                options: [.sortedKeys, .withoutEscapingSlashes])
        }
        var files = ["record.json": exportedRecord, "trace.txt": Data(evidence.trace.utf8)]
        files["memory-session.json"] = evidence.memorySession
        files["memory-save.json"] = evidence.saveSession
        for (key, bytes) in ODDSessions.extraRecords(for: photo.id) { files[key] = bytes }
        var images: [[String: Any]] = []
        func addImage(_ name: String, _ bytes: Data, _ provenance: String, _ hash: String) {
            var info = DiagnosticBundleExporter.oddImageIdentity(bytes)
            info["path"] = name
            info["provenance"] = provenance
            info["byteCount"] = bytes.count
            info["sha256"] = hash
            info["included"] = includePhotos
            images.append(info)
            if includePhotos { files[name] = bytes }
        }
        addImage("A.\(DiagnosticBundleExporter.imageFileExtension(source))", source, photo.isAlbumImport ? "photos_picker" : "shutter", originalHash)
        var manifest = DiagnosticBundleExporter().oddEnvironment()
        manifest["schema"] = photo.isAlbumImport ? "PT022.ODD.album.v1" : "PT021.ODD.shutter.v1"
        manifest["source"] = photo.isAlbumImport ? "album" : "shutter"
        manifest["timeSource"] = photo.isAlbumImport ? "import" : "shutter"
        manifest["captureID"] = photo.id.uuidString
        manifest["capturedAt"] = ISO8601DateFormatter().string(from: photo.capturedAt)
        manifest["sourceSHA256"] = originalHash
        manifest["recordSHA256"] = sha(exportedRecord)
        manifest["includesRegionAtlas"] = includePhotos && record["regionAtlasPixels"] != nil
        manifest["diagnostics"] = evidence.diagnostics
        manifest["resultLabel"] = evidence.name
        manifest["includesPhotos"] = includePhotos
        manifest["originalReceiptCommitted"] = photo.originalRetentionReceipt?.isCommittedToPhotoLibrary == true
        manifest["photoLibraryReadback"] = "not_performed_add_only"
        manifest["saveState"] = status(saveState)
        manifest["finalCommitConfirmed"] = false
        manifest["historicalB"] = "not_rendered"
        if let historical {
            guard historical.captureID == photo.id, historical.sourceSHA256 == originalHash else {
                throw ExportError.mismatch
            }
            addImage("B_history.jpg", historical.jpeg, "separate_user_requested_B_from_A", sha(historical.jpeg))
            manifest["historicalB"] = "comparison_only_not_an_ODD_input"
        }
        let replayDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ODDReplay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: replayDirectory) }
        if let rejection = evidence.rejection {
            guard photo.editedImageData.isEmpty, record["finalSHA256"] as? String == nil,
                  evidence.confirmedEditedSHA256 == nil else { throw ExportError.mismatch }
            manifest["renderStatus"] = "failed_original_only"
            manifest["failure"] = rejection
        } else {
            let final = photo.editedImageData
            let finalHash = sha(final)
            guard photo.hasCompletedProcessing, record["finalSHA256"] as? String == finalHash else {
                throw ExportError.mismatch
            }
            manifest["renderStatus"] = "rendered"
            manifest["finalSHA256"] = finalHash
            if let saved = evidence.confirmedEditedSHA256 {
                guard saved == finalHash, photo.isAlbumImport
                        ? photo.originalRetentionReceipt == nil
                        : photo.originalRetentionReceipt?.isCommittedToPhotoLibrary == true
                else { throw ExportError.mismatch }
                manifest["finalCommitConfirmed"] = true
                manifest["confirmedPhotosPayloadSHA256"] = saved
                manifest["reusedEditedAsset"] = evidence.reusedEditedAsset
            }
            // FINAL is always the shutter JPEG, including when replay differs.
            addImage("FINAL.jpg", final, "preview_and_save_payload", finalHash)
            if includePhotos {
                try ODDSessions.check()
                try FileManager.default.createDirectory(
                    at: replayDirectory, withIntermediateDirectories: false,
                    attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]
                )
                ODDSessions.mark("replay_from_A")
                let replay = try ODDEngine.replay(
                    original: source, record: evidence.record, directory: replayDirectory
                )
                let candidates: Set<String> = record["engine"] as? String == "PT026.1"
                    ? ["C.jpg", "D.jpg"] : ["C.jpg", "D.jpg", "D-alt.jpg", "E.jpg"]
                guard candidates.isSubset(of: replay.keys) else { throw ExportError.incompleteReplay }
                guard let winner = record["final"] as? String, candidates.contains(winner + ".jpg"),
                      let replayJPEG = replay[winner + ".jpg"] else { throw ExportError.incompleteReplay }
                manifest["replayWinnerSHA256"] = sha(replayJPEG)
                manifest["replayWinnerMatchesPayloadBytes"] = replayJPEG == final
                for name in replay.keys.sorted() {
                    let isMask = name.hasPrefix("masks/") && name.hasSuffix(".png")
                        && !name.contains("..") && !name.contains("\\")
                    guard candidates.contains(name) || isMask, let data = replay[name], !data.isEmpty
                    else { throw ExportError.incompleteReplay }
                    addImage(name, data, "replay_from_A_at_export", sha(data))
                }
            }
        }
        manifest["images"] = images
        files["manifest.json"] = try JSONSerialization.data(
            withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete]
        )
        let url = directory.appendingPathComponent("XiaoSu_ODD_\(photo.id.uuidString).zip")
        do {
            try ODDSessions.check()
            ODDSessions.mark("zip_stream", ["files": String(files.count)])
            try DiagnosticBundleExporter.writeODDZip(files, to: url)
            try ODDSessions.check()
            return url
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func status(_ state: SaveState) -> String {
        switch state {
        case .idle: return "not_requested"
        case .saving, .savingOriginalOnly: return "in_progress"
        case .saved: return "saved"
        case .savedOriginalOnly, .savedOriginalMemoryRescue: return "original_only"
        case .needsReconciliation: return "needs_reconciliation"
        case .failed: return "failed"
        case .processingFailedOriginalAvailable: return "processing_failed"
        case .originalRetentionFailed: return "original_staging_failed"
        case .savedDiagnosticBundle: return "unrelated_diagnostic_import"
        }
    }
}
#endif
