#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
import CoreGraphics
import Foundation
import Vision

/// PT-020. Pass an upright preview, not camera bytes carrying EXIF rotation.
/// Both requests execute locally, synchronously on the render worker.
enum ODDVision {
    /// Attention bounds in normalized, top-left coordinates. This is a crop
    /// suggestion for inspection, not an object classification or a mask.
    static func focus(_ cg: CGImage) -> CGRect? {
        autoreleasepool {
            let request = VNGenerateAttentionBasedSaliencyImageRequest()
            do {
                try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
            } catch {
                return nil
            }
            // Vision makes no ordering guarantee for salientObjects.
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            let objects = request.results?.first?.salientObjects ?? []
            let strongest = objects.max { a, b in
                if a.confidence != b.confidence { return a.confidence < b.confidence }
                let l = a.boundingBox, r = b.boundingBox
                return l.width * l.height < r.width * r.height
            }
            guard let rect = strongest?.boundingBox.intersection(unit), !rect.isEmpty else {
                return nil
            }
            return CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
        }
    }

    /// Labels are diagnostic context. They never select a recipe.
    static func scene(_ cg: CGImage) -> [String: Float] {
        let request = VNClassifyImageRequest()
        do {
            try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
            var names = [String: Float]()
            for entry in (request.results ?? []).prefix(6) { names[entry.identifier] = entry.confidence }
            return names
        } catch {
            return [:]
        }
    }

    /// Optional Vision preference signal on a real rendered candidate.
    /// Keep the raw signed result. Missing evidence must not become a zero.
    static func aesthetics(_ cg: CGImage) -> Float? {
        guard #available(iOS 18.0, *) else { return nil }
        return autoreleasepool {
            // Synchronous counterpart of CalculateImageAestheticsScoresRequest.
            // Avoid blocking a cooperative executor on an async task/semaphore.
            let request = VNCalculateImageAestheticsScoresRequest()
            do {
                try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
            } catch {
                return nil
            }
            guard let score = request.results?.first?.overallScore, score.isFinite else {
                return nil
            }
            return score
        }
    }
}
#endif
