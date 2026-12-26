#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
import XCTest
import UIKit
@testable import MasterCamera

private actor AlbumWriterProbe: PhotoLibraryAssetWriting {
    private let status: PhotoLibraryWriteAuthorization
    private let ambiguous: Bool
    private(set) var writes: [PhotoLibraryAssetPayload] = []

    init(_ status: PhotoLibraryWriteAuthorization = .authorized, ambiguous: Bool = false) {
        self.status = status
        self.ambiguous = ambiguous
    }

    func authorizationStatus() async -> PhotoLibraryWriteAuthorization { status }
    func requestAuthorization() async -> PhotoLibraryWriteAuthorization { status }
    func createAsset(_ payload: PhotoLibraryAssetPayload) async throws -> String {
        writes.append(payload)
        if ambiguous { throw PhotoLibraryAssetWriterError.commitConfirmationUnknown("test") }
        return "edited-id"
    }
}

final class AlbumEditTests: XCTestCase {
    // Inject a receipt to isolate Photos behavior. Real file -> ODD rendering
    // is tested separately, never against a private photo or a real library.
    private func fixture() throws -> CapturedPhoto {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 64), format: format)
        func frame(_ color: UIColor) -> Data {
            renderer.jpegData(withCompressionQuality: 0.94) { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 128, height: 64))
            }
        }
        let a = frame(.orange), final = frame(.purple)
        let input = CapturedPhoto(originalImageData: a, capturedAt: Date(), isAlbumImport: true)
        let record = try JSONSerialization.data(withJSONObject: [
            "sourceSHA256": OriginalPhotoRetentionStore.sha256(a),
            "finalSHA256": OriginalPhotoRetentionStore.sha256(final)
        ])
        return input.completingODD(jpeg: final, evidence: .init(
            captureID: input.id, name: "fixture", trace: "", diagnostics: "", record: record
        ))
    }

    func testAlbumSavesOnlyConfirmedEditedBytesOnceAndBindsReceipt() async throws {
        let photo = try fixture()
        let writer = AlbumWriterProbe()
        let saver = AlbumEditSaver(writer: writer)
        let hash = OriginalPhotoRetentionStore.sha256(photo.editedImageData)
        let first = try await ODDSessions.transfer(id: photo.id, source: "album_save", stage: "Photos.addOnly") {
            try await saver.save(photo)
        }
        let again = try await saver.save(photo)
        XCTAssertEqual(first, .albumEdit(hash: hash, reused: false))
        XCTAssertEqual(again, .albumEdit(hash: hash, reused: true))
        let writes = await writer.writes
        XCTAssertEqual(writes.map(\.data), [photo.editedImageData])
        let saved = photo.recordingAlbumSave(hash: hash, reused: false).attachingSaveEvidence()
        let session = try XCTUnwrap(saved.oddEvidence?.saveSession)
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: session) as? [String: Any])
        XCTAssertEqual(journal["completed"] as? Bool, true)
        XCTAssertEqual(journal["id"] as? String, photo.id.uuidString)
        XCTAssertNotNil(journal["peakBytes"])
        XCTAssertNil(try fixture().attachingSaveEvidence().oddEvidence?.saveSession)
        XCTAssertNil(saved.originalRetentionReceipt)
        XCTAssertEqual(saved.oddEvidence?.confirmedEditedSHA256, hash)
        let archive = try ODDExport.makeArchive(for: saved, saveState: .saved, includePhotos: false)
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
        let zip = try Data(contentsOf: archive)
        XCTAssertNotNil(zip.range(of: Data("memory-save.json".utf8)))
        XCTAssertNotNil(zip.range(of: Data("PT022.ODD.album.v1".utf8)))
        XCTAssertNil(zip.range(of: photo.originalImageData))
        XCTAssertNil(zip.range(of: photo.editedImageData))
        let display = try XCTUnwrap(PhotoPreviewView.thumbnail(photo.editedImageData, edge: 32))
        XCTAssertEqual(display.cgImage?.width, 32)
        XCTAssertEqual(display.cgImage?.height, 16)
    }

    func testAlbumRejectsForgedByteBindingsAndShutter() async throws {
        let photo = try fixture()
        let evidence = try XCTUnwrap(photo.oddEvidence)
        let writer = AlbumWriterProbe()
        let saver = AlbumEditSaver(writer: writer)
        for invalid in [
            photo.completingODD(jpeg: photo.editedImageData + Data([0]), evidence: evidence),
            CapturedPhoto(id: photo.id, originalImageData: Data([0]), capturedAt: Date(), isAlbumImport: true)
                .completingODD(jpeg: photo.editedImageData, evidence: evidence),
            CapturedPhoto(id: photo.id, originalImageData: photo.originalImageData, capturedAt: Date())
                .completingODD(jpeg: photo.editedImageData, evidence: evidence),
            ODDExport.rejected(photo, error: PhotoLibraryError.invalidImageData)
        ] {
            do {
                _ = try await saver.save(invalid)
                XCTFail("Invalid session became a Photos asset")
            } catch is PhotoLibraryError {}
        }
        let writes = await writer.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testAlbumDenialAndAmbiguousWritesAreNotRetried() async throws {
        let photo = try fixture()
        let denied = AlbumWriterProbe(.denied)
        do {
            _ = try await AlbumEditSaver(writer: denied).save(photo)
            XCTFail("Permission denied")
        } catch PhotoLibraryError.permissionDenied {}
        let writes = await denied.writes
        XCTAssertTrue(writes.isEmpty)
        let writer = AlbumWriterProbe(ambiguous: true)
        let saver = AlbumEditSaver(writer: writer)
        do {
            _ = try await saver.save(photo)
            XCTFail("Missing confirmation")
        } catch PhotoSaveCoordinatorError.confirmationUnknown {}
        do {
            _ = try await saver.save(photo)
            XCTFail("Unexpected retry")
        } catch PhotoSaveCoordinatorError.needsReconciliation {}
        let submitted = await writer.writes
        XCTAssertEqual(submitted.map(\.data), [photo.editedImageData])
    }
}
#endif
