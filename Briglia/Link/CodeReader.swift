import AVFoundation
import CryptoKit
import Foundation

/// The camera's side of the scanner: it looks at frames for the pairing
/// code on the computer's screen and hands a code it read to the screen.
///
/// Frames are read by `CodeImage` (the reader the tests use on pictures of
/// the computer's code). A code that was handed on is not handed on again
/// while it stays in view. Nothing is recorded or kept: a frame is looked
/// at and dropped.
///
/// **It hands nothing on after it was stopped.** A frame is read on the
/// camera's queue and its code is handed to the screen on the main queue,
/// a moment later: the screen may have been closed in between. `stop` ends
/// the reader's right to hand anything on at once (not when the camera's
/// queue gets to it), and what was already on its way to the main queue
/// looks before it calls the screen. The same for "the camera was refused".
///
/// There is no camera in the simulator. On a device this was **not run
/// yet**: no device build exists before the company's signing team is on
/// the build machine. What a test can show is shown without the camera:
/// a frame handed to `look(at:)`, a stop, and what reaches the screen.
final class CodeReader: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.permaevidence.briglia.code-camera")
    private let lock = NSLock()
    /// Under `lock`: what the screen wants to be told, and whether the
    /// screen is gone.
    private var onCode: (String) -> Void
    private var onRefused: () -> Void
    private var ended = false
    /// On `queue`: a digest for duplicate suppression, never the last code.
    private var last: SHA256.Digest?
    private var frames = 0
    private var stopped = false
    /// One look in this many frames (a few looks a second are enough).
    static let stride = 6

    init(onCode: @escaping (String) -> Void, onRefused: @escaping () -> Void) {
        self.onCode = onCode
        self.onRefused = onRefused
    }

    /// The screen was drawn again: its closures of this moment.
    func update(onCode: @escaping (String) -> Void, onRefused: @escaping () -> Void) {
        lock.lock()
        self.onCode = onCode
        self.onRefused = onRefused
        lock.unlock()
    }

    /// The screen is gone, or the reader was stopped: nothing is handed on.
    var isEnded: Bool { lock.lock(); defer { lock.unlock() }; return ended }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
            guard let self else { return }
            guard allowed else {
                self.tell { $1() }
                return
            }
            self.queue.async { self.run() }
        }
    }

    private func run() {
        guard !stopped, let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input) else { return }
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { return }
        session.beginConfiguration()
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
    }

    /// The screen closes. From this call on nothing reaches it: not a code
    /// of a frame that is being read, and not one that is already on its
    /// way to the main queue.
    func stop() {
        lock.lock()
        ended = true
        lock.unlock()
        queue.async { [self] in
            stopped = true
            last = nil
            if session.isRunning { session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let frame = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            frames += 1
            return
        }
        look(at: frame)
    }

    /// A frame of the camera (on the camera's queue; a test calls it with
    /// a picture of its own).
    func look(at frame: CVPixelBuffer) {
        frames += 1
        guard !stopped, !isEnded, frames % CodeReader.stride == 0 else { return }
        guard let code = CodeImage.codes(in: frame).first else {
            // Out of view for a while: the same code may be shown again.
            if frames > 90 { last = nil }
            return
        }
        frames = 0
        let fingerprint = SHA256.hash(data: Data(code.utf8))
        guard fingerprint != last else { return }
        last = fingerprint
        tell { onCode, _ in onCode(code) }
    }

    /// On the main queue, and only while the screen is there: looked at
    /// when it runs, not when it was queued.
    private func tell(_ what: @escaping @Sendable ((String) -> Void, () -> Void) -> Void) {
        DispatchQueue.main.async { [self] in
            lock.lock()
            let gone = ended
            let onCode = self.onCode
            let onRefused = self.onRefused
            lock.unlock()
            guard !gone else { return }
            what(onCode, onRefused)
        }
    }
}
