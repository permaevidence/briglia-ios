import SwiftUI

// MARK: - Welcome

struct WelcomeScreen: View {
    var onScan: () -> Void
    var onDemo: (() -> Void)?
    /// Something that ended the pairing the user was making and that he
    /// has not seen on the screen he made it on (that screen is gone).
    var notice: String?

    var body: some View {
        GeometryReader { proxy in
        let art = min(268, proxy.size.height * 0.32)
        // Scrolls when large text needs more than the screen.
        ScrollView {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            ZStack {
                Circle().fill(Palette.cream).frame(width: art * 0.93, height: art * 0.93)
                Image("MascotFull").resizable().scaledToFit().frame(height: art).offset(y: 6)
            }
            .accessibilityHidden(true)

            Text("Briglia")
                .font(.display(.largeTitle, weight: .bold))
                .foregroundStyle(Palette.ink)
                .padding(.top, 26)
            Text("Your assistant lives on your computer.\nThis is how you talk to it.")
                .font(.title3)
                .lineSpacing(3)
                .foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, 24)

            VStack(alignment: .leading, spacing: 14) {
                step(1, "On your computer, open the Briglia app or **briglia menu**.")
                step(2, "Choose **Pair your iPhone** (in the menu: **Phone app**). A code appears.")
                step(3, "Scan the code with this phone.")
            }
            .padding(.top, 30)
            .padding(.horizontal, 30)

            Spacer(minLength: 20)

            if let notice {
                Text(notice)
                    .font(.subheadline)
                    .foregroundStyle(Palette.warn)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 12)
                    .accessibilityIdentifier("welcome.removed")
            }

            VStack(spacing: 4) {
                Button(action: onScan) {
                    Label("Scan the code", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("welcome.scan")
                // The demo is the sample data's; the real link layer has
                // nothing to pretend with.
                if let onDemo {
                    Button("Try the demo first", action: onDemo)
                        .buttonStyle(QuietButtonStyle())
                }
            }
            .padding(.horizontal, 24)

            Label("End-to-end encrypted. No account.", systemImage: "lock")
                .font(.footnote)
                .foregroundStyle(Palette.inkFaint)
                .padding(.top, 6)
                .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        }
        .background(Palette.paper.ignoresSafeArea())
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("\(number)")
                .font(.footnote.weight(.bold))
                .foregroundStyle(Palette.chestnut)
                .frame(width: 26, height: 26)
                .background(Palette.cream, in: Circle())
            Text(text).font(.body).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Scanner

extension PairingProblem {
    /// Why the code was not taken, in plain words.
    var text: String {
        switch self {
        case .notACode: return L("This is not a Briglia pairing code.")
        case .expired: return L("This code has expired. Show a new one on your computer.")
        case .relay: return L("This code cannot be used with this version of the app.")
        case .alreadyPaired: return L("This computer is already connected, or is being connected right now. If it can't be reached, disconnect it in Settings first.")
        case .removing: return L("This computer is still being removed from this phone. Wait a moment.")
        case .unreadable: return L("This computer may already be connected, but its chat can't be opened right now. Try again.")
        case .storage: return L("The code could not be saved on this phone. Try again.")
        case .withdrawn: return L("The connection was interrupted. Try again.")
        }
    }
}

/// Pairing: the phone reads the code the computer shows (`briglia menu`,
/// Phone app). The camera reads the picture; the same code can be pasted
/// as text (the computer shows it under the picture), which is also the
/// only way where there is no camera. Either way it is one string, read
/// strictly by BrigliaLink: anything that is not exactly a pairing code is
/// refused and nothing is written.
///
/// With the sample data there is no camera and no computer: a stand-in
/// picture of a code on a screen is drawn; tapping it "reads" the code.
struct ScannerScreen: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var phase
    var isCurrent: () -> Bool = { true }
    var onDone: (_ paired: Bool) -> Void

    @State private var scanner = PairingScanner()
    @State private var typing = false
    @State private var cameraRefused = false
    @State private var cameraPaused = false
    @State private var suspended = false
    @State private var submitted = false
    @AccessibilityFocusState private var reviewing: Bool

    private var usesCamera: Bool { store.isLive && CodeCamera.isAvailable && !typing && !cameraRefused }
    private var problem: PairingProblem? { scanner.problem }

    var body: some View {
        let input = scanner.input
        ZStack {
            Color.black.ignoresSafeArea()
            if suspended {
                Color.black
            } else if scanner.asking, let review = scanner.review {
                PairingPage {
                    let expires = Date(timeIntervalSince1970: Double(review.expires))
                    PairingWaitView(wait: PairingWait(name: review.name, expires: expires)) {
                        guard scanner.review?.id == review.id else { return }
                        scanner.withdraw()
                    }
                }
            } else if !store.isLive {
                FakeCameraFeed().ignoresSafeArea().opacity(0.9)
                Viewfinder()
                    .frame(width: 262, height: 262)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard isCurrent(), scanner.door.isOpen else { return }
                        scanner.close()
                        store.pair(code: "demo") { _ in onDone(true) }
                    }
                    .ignoresSafeArea()
                cameraChrome
            } else if usesCamera, let review = scanner.review {
                VStack {
                    closeButton
                    ScrollView { confirmation(review).padding(.top, 36) }
                }
            } else if usesCamera && cameraPaused {
                PairingPage { cameraChrome }
            } else if usesCamera {
                CodeCamera(onCode: { text in
                    guard phase == .active, isCurrent(), !cameraPaused else { return }
                    scanner.read(text, input: input, camera: true)
                    if scanner.review != nil { cameraPaused = true }
                }, onRefused: {
                    guard scanner.door.isOpen, scanner.input == input, scanner.review == nil else { return }
                    scanner.withdraw()
                    cameraRefused = true
                }).id(input).ignoresSafeArea()
                Viewfinder().frame(width: 262, height: 262).ignoresSafeArea()
                PairingPage { cameraChrome }
            } else {
                ScrollView { typedEntry }.scrollDismissesKeyboard(.interactively)
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(scanner.asking)
        .onAppear {
            if phase == .background { suspended = true } else { scanner.open(store, isCurrent: isCurrent) }
        }
        .onDisappear { scanner.close() }
        .onChange(of: phase) { _, phase in
            if phase == .background {
                suspended = true
                cameraPaused = true
                scanner.close()
            } else if phase == .active {
                if suspended { scanner.open(store, isCurrent: isCurrent); suspended = false }
                completeIfReady()
            }
        }
        .onChange(of: scanner.ready) { _, _ in completeIfReady() }
        .onChange(of: store.revision) { _, _ in scanner.checkReview() }
        .onChange(of: scanner.review?.id) { _, review in
            if review != nil { cameraPaused = true }
        }
        .onChange(of: scanner.problem) { _, issue in
            if issue == .storage || issue == .unreadable, !store.stateKnown, phase == .active { store.scannerRouter?.recover() }
        }
        .task(id: scanner.deadline) {
            while scanner.deadline != nil && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                scanner.expireIfNeeded()
            }
        }
    }

    private func completeIfReady() {
        guard phase == .active, isCurrent(), let row = scanner.ready, scanner.finish(row) else { return }
        onDone(true)
    }

    private func confirmation(_ review: PairingScanner.Review) -> some View {
        VStack(spacing: 14) {
            Text("Connect a computer")
                .font(.display(.title2))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($reviewing)
            if !review.name.isEmpty {
                VStack(spacing: 6) {
                    Text("Name in the code")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                    Text(verbatim: review.name).font(.headline)
                }
                .accessibilityElement(children: .combine)
            }
            Text("This iPhone will be able to use and manage all the assistants on this computer, including ones you create later. Only connect phones you trust.")
                .font(.body)
                .accessibilityIdentifier("pairing.disclosure")
            Button("Connect") {
                guard phase == .active, isCurrent(), scanner.door.isOpen,
                      scanner.review?.id == review.id, !scanner.asking else { return }
                submitted = true
                scanner.connect(review.id)
            }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("pairing.connect")
            Button("Cancel") {
                if scanner.review?.id == review.id { scanner.withdraw() }
            }
            .buttonStyle(QuietButtonStyle())
            .accessibilityIdentifier("pairing.decline")
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .id(review.id)
        .onAppear { reviewing = true }
    }

    private var closeButton: some View {
        HStack {
            Button {
                guard isCurrent(), scanner.door.isOpen else { return }
                scanner.close()
                if submitted, store.pairingRemoved != nil { store.dismissPairingRemoved() }
                onDone(false)
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.16), in: Circle())
            }
            .accessibilityLabel(Text("Close"))
            .accessibilityIdentifier("pairing.close")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// Over the camera's picture.
    private var cameraChrome: some View {
        let input = scanner.input
        return VStack(spacing: 0) {
            closeButton
            Text("Scan the code on your computer")
                .font(.display(.title2))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.top, 18)
                .padding(.horizontal, 32)

            Spacer()

            VStack(spacing: 6) {
                if let problem {
                    Text(problem.text).foregroundStyle(Palette.warn).accessibilityIdentifier("pairing.problem")
                } else if let removed = store.pairingRemoved {
                    Text(removed).foregroundStyle(Palette.warn).accessibilityIdentifier("pairing.removed")
                } else {
                    Text("In the Briglia app: **Pair your iPhone**. In **briglia menu**: **Phone app**.")
                    Text("The code works for 10 minutes and only once.")
                        .foregroundStyle(.white.opacity(0.65))
                }
                if store.isLive {
                    if cameraPaused {
                        Button("Scan the code") {
                            guard scanner.input == input, !scanner.asking else { return }
                            scanner.withdraw()
                            cameraPaused = false
                        }
                        .buttonStyle(PrimaryButtonStyle())
                    }
                    Button("Paste the code instead") {
                        guard scanner.input == input, !scanner.asking else { return }
                        scanner.withdraw()
                        cameraPaused = false
                        typing = true
                    }
                    .buttonStyle(QuietButtonStyle())
                    .padding(.top, 6)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
            .padding(.bottom, 28)
        }
    }

    /// The code as text: pasted, or typed.
    private var typedEntry: some View {
        let input = scanner.input
        return VStack(spacing: 0) {
            closeButton
            Text("Paste the code from your computer")
                .font(.display(.title2))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.top, 18)
                .padding(.horizontal, 32)
            Text(cameraRefused
                 ? "Briglia cannot use the camera. Allow it in the Settings app, or paste the code here."
                 : "Under the picture, your computer shows the same code as text. Copy it and paste it here.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
                .padding(.horizontal, 32)

            if cameraRefused {
                Button("Open iPhone Settings") { SystemSettings.open() }
                    .buttonStyle(QuietButtonStyle())
                    .padding(.top, 4)
            }

            CodeField(scanner: scanner, input: input)
                .id(input)
                .frame(height: 104)
                .padding(8)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if !scanner.hasText {
                        Text("Pairing code")
                            .font(.footnote.monospaced())
                            .foregroundStyle(.white.opacity(0.4))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 22)

            if let problem {
                Text(problem.text)
                    .font(.subheadline)
                    .foregroundStyle(Palette.warn)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 32)
                    .padding(.top, 12)
                    .accessibilityIdentifier("pairing.problem")
            } else if let removed = store.pairingRemoved {
                // The computer ended the pairing that was being made here:
                // said where "connecting…" was, until another code is given.
                Text(removed)
                    .font(.subheadline)
                    .foregroundStyle(Palette.warn)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 32)
                    .padding(.top, 12)
                    .accessibilityIdentifier("pairing.removed")
            }

            if let review = scanner.review {
                confirmation(review)
            } else {
                Button("Check code") { scanner.checkInput(input) }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!scanner.hasText)
                    .padding(.horizontal, 24)
                    .padding(.top, 18)
                    .accessibilityIdentifier("pairing.connect")

                if CodeCamera.isAvailable, !cameraRefused {
                    Button("Scan the code instead") {
                        guard scanner.input == input, !scanner.asking else { return }
                        scanner.withdraw()
                        cameraPaused = false
                        typing = false
                    }
                    .buttonStyle(QuietButtonStyle())
                    .padding(.top, 4)
                }
                Text("The code works for 10 minutes and only once.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.top, 12)
                    .padding(.bottom, 20)
            }
        }
    }
}

/// Keep the usual spacer layout, allowing the entire page to scroll
/// when larger text or a shorter presentation needs more height.
private struct PairingPage<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                content().frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Where the pairing code is pasted or typed. A plain text view with every
/// "smart" change of what is typed turned off: the code is base64 and
/// percent-encoding, and a keyboard that makes a dash of two hyphens, or
/// corrects a word, would make another code of it.
private struct CodeField: UIViewRepresentable {
    let scanner: PairingScanner
    let input: UUID

    func makeCoordinator() -> Coordinator { Coordinator(scanner: scanner, input: input) }

    func makeUIView(context: Context) -> UITextView {
        let view = Entry()
        scanner.clearField = { [weak view] in view?.text = "" }
        view.delegate = context.coordinator
        view.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .white
        view.tintColor = .white
        view.backgroundColor = .clear
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardType = .asciiCapable
        view.isSecureTextEntry = true
        view.accessibilityIdentifier = "pairing.code"
        view.accessibilityLabel = L("Pairing code")
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        view.delegate = nil
        view.text = ""
    }

    private final class Entry: UITextView {
        override var undoManager: UndoManager? { nil }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let scanner: PairingScanner
        private let input: UUID

        init(scanner: PairingScanner, input: UUID) {
            self.scanner = scanner
            self.input = input
        }

        func textViewDidChange(_ textView: UITextView) {
            scanner.read(textView.text, input: input, camera: false)
            if scanner.review != nil { textView.resignFirstResponder() }
        }
    }
}

/// The code was taken and the computer is being asked. When the code's
/// time is over and no answer came, the screen says so: the computer
/// answers a code once, within its ten minutes, and not at all when the
/// code was replaced by a newer one.
private struct PairingWaitView: View {
    let wait: PairingWait
    var onCancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let over = context.date >= wait.expires
            VStack(spacing: 14) {
                Spacer()
                if over {
                    Image(systemName: "clock.badge.exclamationmark").font(.largeTitle).foregroundStyle(Palette.warn)
                    Text("Your computer did not answer. The code may have expired or been used already. Show a new code and try again.")
                        .accessibilityIdentifier("pairing.unanswered")
                } else {
                    ProgressView().controlSize(.large).tint(.white)
                    Text(wait.name.isEmpty ? L("Connecting…") : String(format: L("Connecting to %@…"), wait.name))
                        .font(.display(.title2))
                        .accessibilityIdentifier("pairing.waiting")
                    Text("Waiting for your computer to answer.").foregroundStyle(.white.opacity(0.7))
                }
                Spacer()
                Button(over ? "Try again" : "Cancel", action: onCancel)
                    .buttonStyle(QuietButtonStyle())
                    .padding(.bottom, 28)
                    .accessibilityIdentifier("pairing.cancel")
            }
            .font(.subheadline)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
        }
    }
}

private struct Viewfinder: View {
    var body: some View {
        GeometryReader { proxy in
            let side = proxy.size.width, arm: CGFloat = 34, radius: CGFloat = 22
            Path { path in
                for (x, y, sx, sy) in [(0.0, 0.0, 1.0, 1.0), (side, 0.0, -1.0, 1.0), (0.0, side, 1.0, -1.0), (side, side, -1.0, -1.0)] {
                    path.move(to: CGPoint(x: x, y: y + sy * arm))
                    path.addLine(to: CGPoint(x: x, y: y + sy * radius))
                    path.addQuadCurve(to: CGPoint(x: x + sx * radius, y: y), control: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x + sx * arm, y: y))
                }
            }
            .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
    }
}

/// A dim desk scene with a laptop screen showing a code, drawn in code.
private struct FakeCameraFeed: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .linearGradient(Gradient(colors: [Color(white: 0.16), Color(white: 0.07)]),
                                               startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            let screen = CGRect(x: size.width / 2 - 170, y: size.height / 2 - 150, width: 340, height: 300)
            context.fill(Path(roundedRect: screen, cornerRadius: 10), with: .color(Color(red: 0.96, green: 0.95, blue: 0.92)))
            let cells = 25, cell: CGFloat = 7.6
            let origin = CGPoint(x: size.width / 2 - CGFloat(cells) * cell / 2, y: size.height / 2 - CGFloat(cells) * cell / 2)
            var seed: UInt64 = 0x9E3779B97F4A7C15
            func next() -> Bool { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (seed >> 33) % 100 < 48 }
            func finder(_ col: Int, _ row: Int) -> Bool {
                for (fc, fr) in [(0, 0), (cells - 7, 0), (0, cells - 7)] where col >= fc && col < fc + 7 && row >= fr && row < fr + 7 { return true }
                return false
            }
            let ink = Color(red: 0.13, green: 0.1, blue: 0.09)
            for row in 0..<cells { for col in 0..<cells {
                let on = next()
                if finder(col, row) { continue }
                if on { context.fill(Path(CGRect(x: origin.x + CGFloat(col) * cell, y: origin.y + CGFloat(row) * cell, width: cell, height: cell)), with: .color(ink)) }
            } }
            for (fc, fr) in [(0, 0), (cells - 7, 0), (0, cells - 7)] {
                let outer = CGRect(x: origin.x + CGFloat(fc) * cell, y: origin.y + CGFloat(fr) * cell, width: cell * 7, height: cell * 7)
                context.fill(Path(outer), with: .color(ink))
                context.fill(Path(outer.insetBy(dx: cell, dy: cell)), with: .color(Color(red: 0.96, green: 0.95, blue: 0.92)))
                context.fill(Path(outer.insetBy(dx: cell * 2, dy: cell * 2)), with: .color(ink))
            }
        }
        .blur(radius: 0.6)
    }
}

// MARK: - Paired

struct PairedScreen: View {
    @Environment(AppStore.self) private var store
    @State private var phoneName = L("Alex's iPhone")
    @State private var notifications = true
    var onStart: () -> Void

    var body: some View {
        PairingPage { page }
            .background(Palette.paper.ignoresSafeArea())
    }

    private var page: some View {
        let assistant = store.current
        return VStack(spacing: 0) {
            Spacer(minLength: 20)
            if store.isLive, let portrait = store.assistantPanel.current?.portrait, portrait != .bree {
                Image(portrait.still).resizable().scaledToFit().frame(height: 190).accessibilityHidden(true)
            } else {
                Avatar(accent: .chestnut, size: 128)
            }
            Text(String(format: L("%@ is ready"), assistant?.name ?? "Bree"))
                .font(.display(.largeTitle, weight: .bold))
                .foregroundStyle(Palette.ink)
                .padding(.top, 22)
                .accessibilityIdentifier("paired.title")
            // Only a directory on this exact authenticated main link can
            // supply a computer and roster. Older peers can start at once.
            if store.isLive, let computer = store.pairedComputers.first(where: { $0.main == store.target }) {
                VStack(spacing: 8) {
                    Label {
                        Text(String(format: L("Paired with %@"), computer.name))
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.ok)
                    }
                    .font(.body.weight(.medium))
                    Text(verbatim: computer.members.map(\.name).joined(separator: ", "))
                        .font(.body)
                }
                .foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.top, 12)
            } else if !store.isLive {
                Label {
                    Text(String(format: L("Paired with %@"), assistant?.computer ?? "Mac mini"))
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.ok)
                }
                .font(.body)
                .foregroundStyle(Palette.inkSoft)
                .padding(.top, 6)

                Card(padding: 0) {
                    VStack(spacing: 0) {
                        HStack {
                            Text("This phone's name").foregroundStyle(Palette.ink)
                            TextField("Name", text: $phoneName).multilineTextAlignment(.trailing).foregroundStyle(Palette.inkSoft)
                        }
                        .padding(.horizontal, 16).frame(minHeight: 52)
                        Rectangle().fill(Palette.line).frame(height: 0.5).padding(.leading, 16)
                        Toggle("Notify me about new messages", isOn: $notifications)
                            .tint(Palette.chestnut)
                            .foregroundStyle(Palette.ink)
                            .padding(.horizontal, 16).frame(minHeight: 52)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 32)
            }

            Text("Only messages you send from this app, and the answers to them, appear here.")
                .font(.footnote)
                .foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
                .padding(.top, 14)

            Spacer(minLength: 20)
            Button("Start chatting", action: onStart)
                .buttonStyle(PrimaryButtonStyle())
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
                .accessibilityIdentifier("paired.start")
        }
        .frame(maxWidth: .infinity)
    }
}
