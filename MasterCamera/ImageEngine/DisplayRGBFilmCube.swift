import CoreImage
import Foundation

/// PT-012-PRINT. Input to this operator is an opaque SDR photo in the
/// renderer's extended-linear sRGB working space. The table uses *encoded*
/// sRGB on both sides. Do not use this operator for Log, HDR or P3 cubes.
/// No photo selection or automatic substitution of a missing cube here.
struct DisplayRGBFilmCube {
    enum CubeError: Error { case invalidTable, unavailableFilter }

    static let side = 33
    private let data: Data

    /// Float32 RGB triplets with red varying fastest. The consumer must
    /// establish input profile and table provenance before using this API.
    init(encodedSRGB samples: [SIMD3<Float>]) throws {
        let count = Self.side * Self.side * Self.side
        guard samples.count == count else { throw CubeError.invalidTable }
        var rgba: [SIMD4<Float>] = []
        rgba.reserveCapacity(count)
        for rgb in samples {
            guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else {
                throw CubeError.invalidTable
            }
            rgba.append(SIMD4(rgb.x, rgb.y, rgb.z, 1))
        }
        data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func apply(to input: CIImage) throws -> CIImage {
        guard let encode = CIFilter(name: "CILinearToSRGBToneCurve"),
              let cube = CIFilter(name: "CIColorCube"),
              let decode = CIFilter(name: "CISRGBToneCurveToLinear")
        else { throw CubeError.unavailableFilter }
        encode.setValue(input, forKey: kCIInputImageKey)
        guard let encoded = encode.outputImage else { throw CubeError.unavailableFilter }
        cube.setValue(encoded, forKey: kCIInputImageKey)
        cube.setValue(Self.side, forKey: "inputCubeDimension")
        cube.setValue(data, forKey: "inputCubeData")
        guard let printImage = cube.outputImage else { throw CubeError.unavailableFilter }
        decode.setValue(printImage, forKey: kCIInputImageKey)
        guard let result = decode.outputImage else { throw CubeError.unavailableFilter }
        return result.cropped(to: input.extent)
    }
}
