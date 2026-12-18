import AVKit
import SwiftUI

/// (Media slice) a photo or a video
/// of the chat, full screen: a photo with pinch and double-tap zoom, a video
/// with the system's player; Share and Save to Photos for both; closed with
/// its × or by swiping down. It is given a named copy (`NamedCopies`), never
/// the vault's file, and discards that copy when it closes.
struct MediaViewer: View {
    enum Kind { case photo, video }

    @Environment(\.dismiss) private var dismiss
    let file: URL
    let kind: Kind
    var saving: PhotoSaving = .live

    @State private var drag: CGFloat = 0
    @State private var said: String?
    @State private var busy = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            Group {
                switch kind {
                case .photo: ZoomablePhoto(file: file, onDismissDrag: { drag = $0 }, onDismiss: { dismiss() })
                case .video:
                    VideoView(file: file)
                        .simultaneousGesture(DragGesture(minimumDistance: 30)
                            .onChanged { value in if value.translation.height > 0 { drag = value.translation.height } }
                            .onEnded { value in
                                if value.translation.height > 120 { dismiss() } else { withAnimation(.spring()) { drag = 0 } }
                            })
                }
            }
            .offset(y: drag)
            .opacity(1 - min(0.6, Double(abs(drag)) / 400))
            bar
            if let said {
                VStack {
                    Spacer()
                    Text(said)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal, 24)
                        .padding(.bottom, 40)
                        .accessibilityIdentifier("viewer.said")
                }
            }
        }
        // (Found by the laboratory) a container's identifier given to a plain
        // stack names every element in it: this one is an element that
        // contains the others, which keep their own.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(kind == .photo ? "viewer.photo" : "viewer.video")
        .onDisappear { NamedCopies.discard(file) }
    }

    private var bar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: { circle("xmark") }
                .accessibilityLabel(Text("Close"))
            Spacer()
            ShareLink(item: file) { circle("square.and.arrow.up") }
                .accessibilityLabel(Text("Share"))
            Button {
                guard !busy else { return }
                busy = true
                Task { @MainActor in
                    let outcome = await saving.save(file, video: kind == .video)
                    said = PhotoSaving.words(outcome)
                    busy = false
                }
            } label: { circle("square.and.arrow.down") }
                .accessibilityLabel(Text("Save to Photos"))
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func circle(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(.white)
            .frame(width: 40, height: 40).background(.white.opacity(0.16), in: Circle())
    }
}

/// A photo that zooms: pinch (1× to 5×), double tap (1× or 2.5×), and, when
/// not zoomed, a swipe down closes the viewer.
private struct ZoomablePhoto: View {
    let file: URL
    var onDismissDrag: (CGFloat) -> Void
    var onDismiss: () -> Void

    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .contentShape(Rectangle())
                        .gesture(MagnificationGesture()
                            .onChanged { value in scale = min(5, max(1, lastScale * value)) }
                            .onEnded { _ in
                                lastScale = scale
                                if scale == 1 { offset = .zero; lastOffset = .zero }
                            })
                        .simultaneousGesture(DragGesture(minimumDistance: 10)
                            .onChanged { value in
                                if scale > 1 {
                                    offset = CGSize(width: lastOffset.width + value.translation.width,
                                                    height: lastOffset.height + value.translation.height)
                                } else if value.translation.height > 0 {
                                    onDismissDrag(value.translation.height)
                                }
                            }
                            .onEnded { value in
                                if scale > 1 {
                                    lastOffset = offset
                                } else if value.translation.height > 120 {
                                    onDismiss()
                                } else {
                                    withAnimation(.spring()) { onDismissDrag(0) }
                                }
                            })
                        .onTapGesture(count: 2) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                if scale > 1 {
                                    scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero
                                } else {
                                    scale = 2.5; lastScale = 2.5
                                }
                            }
                        }
                        .accessibilityElement()
                        .accessibilityLabel(Text("Photo"))
                        .accessibilityAddTraits(.isImage)
                        .accessibilityIdentifier("viewer.image")
                        .accessibilityValue(Text(scale > 1 ? "zoomed" : "fit"))
                } else {
                    ProgressView().tint(.white).frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
        }
        .task {
            let url = file
            image = await Task.detached { UIImage(contentsOfFile: url.path) }.value
        }
    }
}

/// The system's player for a video's named copy; it plays at once and stops
/// when the viewer closes.
private struct VideoView: View {
    let file: URL
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .accessibilityIdentifier("viewer.player")
            .onAppear {
                let made = AVPlayer(url: file)
                made.preventsDisplaySleepDuringVideoPlayback = true
                player = made
                made.play()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
    }
}
