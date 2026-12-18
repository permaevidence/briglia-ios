import Foundation
import Photos

/// (Media slice) "Save to Photos" in
/// the viewer: add-only access to the photo library, asked the first time a
/// photo or a video is saved (never before), with a clear word when it is
/// refused. The decision is here, apart from Photos itself, so the tests can
/// drive it.
struct PhotoSaving {
    enum Outcome: Equatable {
        case saved
        /// Briglia may not add to the library (refused now or before, or
        /// restricted): the screen says where to allow it.
        case denied
        /// Allowed, but the library did not take the file.
        case failed
    }

    /// The add-only authorization as it stands.
    var status: () -> PHAuthorizationStatus
    /// Asks for it (the system's question, shown once).
    var request: () async -> PHAuthorizationStatus
    /// Adds the file as a photo or a video.
    var perform: (_ file: URL, _ video: Bool) async throws -> Void

    static let live = PhotoSaving(
        status: { PHPhotoLibrary.authorizationStatus(for: .addOnly) },
        request: { await PHPhotoLibrary.requestAuthorization(for: .addOnly) },
        perform: { file, video in
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: video ? .video : .photo, fileURL: file, options: options)
            }
        })

    func save(_ file: URL, video: Bool) async -> Outcome {
        var current = status()
        if current == .notDetermined { current = await request() }
        guard current == .authorized || current == .limited else { return .denied }
        do {
            try await perform(file, video)
            return .saved
        } catch {
            return .failed
        }
    }

    /// What the viewer says.
    static func words(_ outcome: Outcome) -> String {
        switch outcome {
        case .saved: return L("Saved to Photos.")
        case .denied: return L("Briglia may not add to your Photos. You can allow it in Settings, Briglia, Photos.")
        case .failed: return L("This could not be saved to Photos.")
        }
    }
}
