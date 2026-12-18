import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

/// Reads the pairing code out of a picture of it: the QR code the computer
/// shows (`briglia menu`, Phone app; `briglia phone pair`), as the camera
/// sees it. The camera's frames and the tests' pictures go through the
/// same reader, so what a test decodes is what the scanner would.
///
/// Two readers of the system, one after the other: Vision's barcode
/// request, and Core Image's QR detector when Vision reads nothing or
/// cannot run. (Vision's request does not run in the iPhone simulator; on a
/// Mac both read the same pictures, `tools/qr-check-host.sh`.) Neither is
/// the app's own decoder: the app reads no QR code by itself.
///
/// It only reads what the picture says. Whether that is a pairing code is
/// BrigliaLink's to decide (`PairingOffer(payload:)`), strictly.
enum CodeImage {
    enum Reader: CaseIterable {
        case vision
        case coreImage
    }

    struct Unavailable: Error {}

    /// The text of every QR code in the picture.
    static func codes(in image: CGImage) -> [String] {
        for reader in Reader.allCases {
            if let found = try? codes(in: image, with: reader), !found.isEmpty { return found }
        }
        return []
    }

    /// The same for a frame of the camera.
    static func codes(in frame: CVPixelBuffer) -> [String] {
        if let found = try? vision(VNImageRequestHandler(cvPixelBuffer: frame, options: [:])), !found.isEmpty { return found }
        return (try? coreImage(CIImage(cvPixelBuffer: frame))) ?? []
    }

    /// One reader alone. Throws when that reader cannot run here.
    static func codes(in image: CGImage, with reader: Reader) throws -> [String] {
        switch reader {
        case .vision: return try vision(VNImageRequestHandler(cgImage: image, options: [:]))
        case .coreImage: return try coreImage(CIImage(cgImage: image))
        }
    }

    private static func vision(_ handler: VNImageRequestHandler) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try handler.perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue)
    }

    private static func coreImage(_ image: CIImage) throws -> [String] {
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else {
            throw Unavailable()
        }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }
}
