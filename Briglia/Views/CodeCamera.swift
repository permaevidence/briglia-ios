import AVFoundation
import SwiftUI

/// The camera, looking for the pairing code on the computer's screen.
///
/// The view is the camera's picture; what looks at the frames and hands a
/// code on is `CodeReader` (Briglia/Link, where it is tested without a
/// camera). It is stopped when the view is taken down, and from then on
/// hands nothing to the screen that made it.
///
/// There is no camera in the simulator (`isAvailable` is false there, and
/// the scanner offers the code as text). On a device this was **not run
/// yet**: no device build exists before the company's signing team is on
/// the build machine.
struct CodeCamera: UIViewRepresentable {
    static var isAvailable: Bool { AVCaptureDevice.default(for: .video) != nil }

    var onCode: (String) -> Void
    /// The user did not allow the camera.
    var onRefused: () -> Void

    func makeCoordinator() -> CodeReader { CodeReader(onCode: onCode, onRefused: onRefused) }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.layer.session = context.coordinator.session
        view.layer.videoGravity = .resizeAspectFill
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {
        context.coordinator.update(onCode: onCode, onRefused: onRefused)
    }

    static func dismantleUIView(_ view: Preview, coordinator: CodeReader) {
        coordinator.stop()
    }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        override var layer: AVCaptureVideoPreviewLayer { super.layer as! AVCaptureVideoPreviewLayer }
    }
}
