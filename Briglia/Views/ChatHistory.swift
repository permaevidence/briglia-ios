import SwiftUI
import UIKit

/// Lives only while this particular chat is nonempty and on screen.
/// ChatScreen supplies a fresh identity on a change of place.
struct ChatHistory: View {
    @Environment(AppStore.self) private var store
    let messages: [ChatMessage]
    let place: String
    @State private var window: ChatWindow
    @State private var routeTarget: UUID?
    @Environment(\.scenePhase) private var phase

    @State private var geometry: HistoryGeometry?
    private var atBottom: Bool { geometry?.atBottom ?? true }
    @State private var pinned = true
    @State private var request: UUID?
    @State private var jumping = false
    @State private var stationary = true
    @State private var correctionPending = false
    @State private var layout = HistoryLayout()
    @State private var prepend: Prepend?
    @State private var legacy = LegacyScroll()
    #if DEBUG
    @State private var beforeLoad: ReadingPoint?
    @State private var firstShift: CGFloat?
    @State private var maximumDrift: CGFloat = 0
    @State private var loadingPortraitHeight: CGFloat?
    @State private var movingHeaderChanges = 0
    @State private var headerRestores = 0
    #endif

    init(messages: [ChatMessage], place: String, scrollTo: Int?) {
        self.messages = messages
        self.place = place
        _window = State(initialValue: ChatWindow(place: place, messages: messages, scrollTo: scrollTo))
        if let scrollTo, messages.indices.contains(scrollTo) {
            _routeTarget = State(initialValue: messages[scrollTo].id)
        }
    }

    var body: some View {
        let current = window.resolved(place: place, messages: messages)
        let rows = current.shown(in: messages)
        ScrollViewReader { proxy in
            Group {
                if #available(iOS 18.0, *) {
                    PositionedHistory { move in
                        history(current, rows: rows) { delta in
                            if let geometry {
                                correctionPending = true
                                move(geometry.fromTop + delta)
                            }
                        }
                        .onScrollPhaseChange { _, phase in
                            stationary = phase == .idle
                            #if DEBUG
                            if phase == .interacting { store.demoLink?.toggleUpdateDuringDrag() }
                            #endif
                        }
                        .onScrollGeometryChange(for: HistoryGeometry.self) { g in
                            HistoryGeometry(y: g.contentOffset.y, content: g.contentSize.height,
                                            container: g.containerSize.height, top: g.contentInsets.top,
                                            bottom: g.contentInsets.bottom)
                        } action: { _, value in
                            measured(value) { y in
                                correctionPending = true
                                move(y)
                            }
                        }
                    }
                } else {
                    history(current, rows: rows, advance: legacy.advance)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom { jumpButton(proxy) }
            }
            #if DEBUG
            .overlay(alignment: .topLeading) {
                Color.clear.frame(width: 2, height: 2)
                    .accessibilityElement()
                    .accessibilityIdentifier("chat.scrollProbe")
                    .accessibilityLabel(Text(probe(start: rows.startIndex)))
            }
            #endif
            .task(id: nearTop) { @MainActor in
                guard nearTop, rows.startIndex > 0, automatic else { return }
                // Let this scroll sample's row preferences arrive as well.
                // The task stays alive across offsets within the threshold.
                await Task.yield()
                guard !Task.isCancelled, nearTop else { return }
                earlier(current)
            }
            .onChange(of: current) { _, value in
                // Lost the leading row, even if a replacement arrived in the
                // very same update. Ordinary prepends already set window.
                guard value != window else { return }
                window = value
                prepend = nil
                routeTarget = nil
                #if DEBUG
                beforeLoad = nil
                firstShift = nil
                #endif
                pin()
            }
            .onChange(of: store.localSend) { _, send in
                if send?.place == place { pin() }
            }
            .onChange(of: messages) { _, _ in
                if pinned { request = UUID() }
            }
            .onChange(of: phase) { _, next in
                if next == .active, pinned { request = UUID() }
            }
            .task(id: request) { @MainActor [request] in
                guard let request else { return }
                // Coalesce the message, bar and viewport changes, and act
                // on the laid-out end. A new request cancels the old one.
                await Task.yield()
                guard !Task.isCancelled, request == self.request else { return }
                self.request = nil
                if let routeTarget {
                    self.routeTarget = nil
                    correctionPending = true
                    proxy.scrollTo(routeTarget, anchor: .top)
                } else if pinned {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
    }

    private var nearTop: Bool {
        guard let geometry, !pinned, !jumping, request == nil, routeTarget == nil else { return false }
        return !geometry.atBottom && geometry.fromTop <= geometry.container
    }

    private func history(_ current: ChatWindow, rows: ArraySlice<ChatMessage>,
                         advance: @escaping (CGFloat) -> Void) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                if rows.startIndex > 0 {
                    Button("Show earlier messages") { earlier(current) }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("chat.earlier")
                }
                DayLabel(text: "Today")
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(rows) { message in
                        MessageRow(message: message)
                            .background {
                                if message.id == current.first || message.id == prepend?.previousFirst {
                                    GeometryReader { row in
                                        let y = row.frame(in: .named(HistorySpace.stack)).minY
                                        Color.clear.preference(key: HistoryFrames.self,
                                                               value: HistoryLayout(edgeY: [message.id: y]))
                                    }
                                }
                            }
                            #if DEBUG
                            .background { rowProbe(message.id) }
                            #endif
                            .id(message.id)
                    }
                }
                Color.clear.frame(height: 4).id("end")
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .background {
                GeometryReader { stack in
                    Color.clear.preference(key: HistoryFrames.self,
                                           value: HistoryLayout(stack, first: current.first,
                                                                measuring: prepend != nil))
                }
            }
            .coordinateSpace(name: HistorySpace.stack)
            // Measure the real new rows in place, growing upwards out of
            // the old bounds without changing the scrollable extent yet.
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: prepend?.height, alignment: .bottom)
            .background {
                if #unavailable(iOS 18.0) {
                    LegacyReader(scroll: legacy) { measured($0, restore: legacy.restore) }
                }
            }
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .onPreferenceChange(HistoryFrames.self) { next in
            guard next.height != nil, next.first == current.first else { return }
            layout = next
            guard next.measuring, let prepend, prepend.first == next.first else { return }
            guard let y = next.edgeY[prepend.previousFirst] else {
                // Without the old edge we can't correct the offset. Another
                // preference change isn't guaranteed, so release the height.
                self.prepend = nil
                return
            }
            #if DEBUG
            if loadingPortraitHeight == nil, let id = store.demoLink?.portraitRowID {
                loadingPortraitHeight = next.rows[id]?.height
            }
            #endif
            // The old first row moves by the inserted page and any header
            // change. A reply below it contributes nothing. Release the
            // constraint and advance the latest offset in the same update.
            let delta = y - prepend.previousY
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.prepend = nil
                advance(delta)
            }
        }
    }

    private func pin() {
        pinned = true
        request = UUID()
    }

    private func earlier(_ current: ChatWindow) {
        guard prepend == nil, !layout.measuring, current == window, layout.first == current.first,
              let height = layout.height, geometry != nil,
              let first = current.first, let y = layout.edgeY[first] else { return }
        var expanded = current
        expanded.showEarlier(in: messages)
        guard expanded != current else { return }
        #if DEBUG
        beforeLoad = geometry.flatMap { layout.top($0) }
        maximumDrift = 0
        firstShift = nil
        #endif
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            prepend = Prepend(first: expanded.first, height: height, previousFirst: first, previousY: y)
            window = expanded
            #if DEBUG
            // Include the reply in the same layout as the newly requested page.
            store.demoLink?.insertReplyDuringLoad(in: store.currentID)
            #endif
        }
    }

    private var automatic: Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "demoVoiceOver") { return false }
        #endif
        // Leave the button in place while VoiceOver focuses and activates it.
        return !UIAccessibility.isVoiceOverRunning
    }

    private func measured(_ value: HistoryGeometry, restore: (CGFloat) -> Void) {
        guard value.container > 0 else { return }
        let previous = geometry
        let correcting = correctionPending
        correctionPending = false
        geometry = value
        // A reply and a change of bottom inset can arrive together or
        // separately. Follow the pin from before either layout change.
        guard let previous else {
            request = UUID()
            return
        }
        if !previous.sameSize(as: value) {
            // The header can grow or shrink over an existing conversation.
            // Undo automatic top-inset compensation for a stationary reader.
            // A pinned reader still follows the end through the usual path.
            if previous.top != value.top, previous.bottom == value.bottom, previous.content == value.content {
                guard stationary else {
                    #if DEBUG
                    movingHeaderChanges += 1
                    #endif
                    pinned = value.atBottom
                    return
                }
                if !correcting, !pinned, !jumping, request == nil, prepend == nil,
                   !layout.measuring, routeTarget == nil, abs(previous.y - value.y) > 0.5 {
                    #if DEBUG
                    headerRestores += 1
                    #endif
                    restore(max(0, previous.y + value.top))
                    return
                }
            }
            if pinned && abs(value.maxY - value.y) > 0.5 { request = UUID() }
            if value.atBottom { pinned = true }
        } else if request == nil, !jumping, routeTarget == nil, prepend == nil {
            pinned = value.atBottom
        }
    }

    #if DEBUG
    private func rowProbe(_ id: UUID) -> some View {
        GeometryReader { row in
            Color.clear.preference(key: HistoryFrames.self, value: HistoryLayout(
                rows: [id: row.frame(in: .global)]))
            if let before = beforeLoad, before.id == id {
                RowDisplayProbe { y, contentY in
                    guard beforeLoad?.id == id else { return }
                    let shift = y - before.y
                    // Count every displayed shift, even during measurement.
                    if abs(shift) > maximumDrift { maximumDrift = abs(shift) }
                    // Releasing the height constraint moves the row down in
                    // content coordinates even when it stays still on screen.
                    if firstShift == nil, contentY > before.contentY + 0.5 {
                        firstShift = shift
                    }
                }
                .frame(width: row.size.width, height: row.size.height)
            }
        }
    }

    private func probe(start: Int) -> String {
        guard let geometry else { return "" }
        var text = geometry.label + layout.label(start: start, top: layout.top(geometry),
                                                 before: beforeLoad, drift: maximumDrift)
        if let firstShift { text += ";firstShift=\(firstShift)" }
        if let id = store.demoLink?.portraitRowID, let loadingPortraitHeight, let row = layout.rows[id] {
            text += ";loadingPortraitHeight=\(loadingPortraitHeight);portraitHeight=\(row.height)"
        }
        if store.demoLink?.erasedOtherVault == true { text += ";erasedOtherVault=true" }
        text += ";movingHeaders=\(movingHeaderChanges);headerRestores=\(headerRestores)"
        return text + ";atBottom=\(atBottom)"
    }
    #endif

    private func jumpButton(_ proxy: ScrollViewProxy) -> some View {
        Button {
            jumping = true
            pinned = true
            withAnimation {
                proxy.scrollTo("end", anchor: .bottom)
            } completion: {
                jumping = false
                pinned = atBottom
            }
        } label: {
            Image(systemName: "arrow.down")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.ink)
                .frame(width: 40, height: 40)
                .background(Palette.surface, in: Circle())
                .overlay(Circle().strokeBorder(Palette.line, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        }
        .padding(.trailing, 16)
        .padding(.bottom, 10)
        .accessibilityLabel(Text("Jump to latest"))
        .transition(.opacity)
    }
}

private enum HistorySpace { case stack }

private struct Prepend {
    let first: UUID?
    let height: CGFloat
    let previousFirst: UUID
    let previousY: CGFloat
}

private struct HistoryGeometry: Equatable {
    let y, content, container, top, bottom: CGFloat
    var fromTop: CGFloat { y + top }
    var maxY: CGFloat { content - container - top }
    var atBottom: Bool { content <= container || y >= maxY - 24 }
    func sameSize(as other: Self) -> Bool {
        content == other.content && container == other.container && top == other.top && bottom == other.bottom
    }

    #if DEBUG
    var label: String {
        String(format: "y=%.1f;content=%.1f;container=%.1f;top=%.1f;bottom=%.1f;maxY=%.1f",
               y, content, container, top, bottom, maxY)
    }
    #endif
}

@available(iOS 18.0, *)
private struct PositionedHistory<Content: View>: View {
    @State private var position = ScrollPosition(idType: UUID.self)
    let content: (@escaping (CGFloat) -> Void) -> Content

    var body: some View {
        content { y in position.scrollTo(y: y) }
            .scrollPosition($position)
            .defaultScrollAnchor(.top, for: .sizeChanges)
    }
}

private struct HistoryLayout: Equatable {
    var height: CGFloat?
    var first: UUID?
    var measuring = false
    var edgeY: [UUID: CGFloat] = [:]
    #if DEBUG
    var content: CGRect?
    var rows: [UUID: CGRect] = [:]
    #endif
}

private extension HistoryLayout {
    init(_ stack: GeometryProxy, first: UUID?, measuring: Bool) {
        self.init(height: stack.size.height, first: first, measuring: measuring)
        #if DEBUG
        content = stack.frame(in: .global)
        #endif
    }
}

private struct HistoryFrames: PreferenceKey {
    static let defaultValue = HistoryLayout()

    static func reduce(value: inout HistoryLayout, nextValue: () -> HistoryLayout) {
        let next = nextValue()
        if next.height != nil {
            value.height = next.height
            value.first = next.first
            value.measuring = next.measuring
            #if DEBUG
            value.content = next.content
            #endif
        }
        value.edgeY.merge(next.edgeY) { _, new in new }
        #if DEBUG
        value.rows.merge(next.rows) { _, new in new }
        #endif
    }
}

#if DEBUG
private struct ReadingPoint {
    let id: UUID
    let y: CGFloat
    let contentY: CGFloat
}

private extension HistoryLayout {
    func top(_ geometry: HistoryGeometry) -> ReadingPoint? {
        guard let content else { return nil }
        let viewport = CGRect(x: content.minX, y: content.minY + geometry.fromTop,
                              width: content.width, height: geometry.container)
        guard let row = rows.filter({ $0.value.intersects(viewport) })
            .min(by: { $0.value.minY < $1.value.minY }) else { return nil }
        return ReadingPoint(id: row.key, y: row.value.minY, contentY: row.value.minY - content.minY)
    }

    func label(start: Int, top: ReadingPoint?, before: ReadingPoint?, drift: CGFloat) -> String {
        var result = ";first=\(start)"
        if let top { result += ";row=\(top.id);rowY=\(top.y)" }
        if let before, let frame = rows[before.id] {
            result += ";loadedRow=\(before.id);beforeY=\(before.y);afterY=\(frame.minY)"
            result += ";drift=\(drift)"
        }
        return result
    }
}

/// SwiftUI can report the new row positions and the corrected scroll offset
/// in separate preference passes within one frame. Sample the presentation
/// tree of just the reading row on display ticks, including during tracking.
private struct RowDisplayProbe: UIViewRepresentable {
    let sample: (CGFloat, CGFloat) -> Void

    func makeUIView(context: Context) -> RowMarker {
        let marker = RowMarker()
        marker.isUserInteractionEnabled = false
        return marker
    }

    func updateUIView(_ marker: RowMarker, context: Context) {
        marker.sample = sample
    }

    static func dismantleUIView(_ marker: RowMarker, coordinator: ()) {
        marker.stop()
        marker.sample = nil
    }
}

private final class RowMarker: UIView {
    var sample: ((CGFloat, CGFloat) -> Void)?
    private weak var scroll: UIScrollView?
    private var link: CADisplayLink?
    private var deadline: CFTimeInterval = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        stop()
        guard window != nil else { return }
        var parent = superview
        while let view = parent, !(view is UIScrollView) { parent = view.superview }
        scroll = parent as? UIScrollView
        // Cover the insertion and subsequent checks without keeping a
        // display link running for the rest of the chat.
        deadline = CACurrentMediaTime() + 3
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard link.timestamp < deadline else {
            stop()
            return
        }
        guard let row = layer.presentation(), let screen = window?.layer.presentation(),
              let content = scroll?.layer.presentation() else { return }
        sample?(row.convert(row.bounds, to: screen).minY, row.convert(row.bounds, to: content).minY)
    }
}
#endif

/// iOS 17 has no ScrollGeometry. Read the enclosing scroll view from a
/// noninteractive background inside its content. Leave its delegate alone.
private struct LegacyReader: UIViewRepresentable {
    let scroll: LegacyScroll
    let changed: (HistoryGeometry) -> Void

    func makeUIView(context: Context) -> LegacyMarker {
        let marker = LegacyMarker()
        marker.isUserInteractionEnabled = false
        marker.scroll = scroll
        return marker
    }

    func updateUIView(_ marker: LegacyMarker, context: Context) {
        scroll.changed = changed
    }

    static func dismantleUIView(_ marker: LegacyMarker, coordinator: ()) {
        marker.scroll?.attach(nil)
        marker.scroll?.changed = nil
    }
}

private final class LegacyMarker: UIView {
    weak var scroll: LegacyScroll?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        var parent = superview
        while let view = parent, !(view is UIScrollView) { parent = view.superview }
        scroll?.attach(window == nil ? nil : parent as? UIScrollView)
    }
}

@MainActor
private final class LegacyScroll {
    private weak var view: UIScrollView?
    var changed: ((HistoryGeometry) -> Void)?
    private var observations: [NSKeyValueObservation] = []
    private var pendingY: CGFloat?
    private var queued = false

    func attach(_ view: UIScrollView?) {
        observations.removeAll()
        self.view = view
        guard let view else {
            pendingY = nil
            return
        }
        observations = [
            view.observe(\.contentOffset) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.report() }
            },
            view.observe(\.bounds) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.report() }
            },
            view.observe(\.adjustedContentInset) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.report() }
            },
            view.observe(\.contentSize, options: [.old, .new]) { [weak self] view, change in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Apply the correction synchronously, as soon as the
                    // new range exists. Only the SwiftUI report is deferred.
                    if let y = self.pendingY, let old = change.oldValue, view.contentSize.height > old.height {
                        self.pendingY = nil
                        view.contentOffset.y = y - view.adjustedContentInset.top
                    }
                    self.report()
                }
            }
        ]
        report()
    }

    func restore(_ fromTop: CGFloat) {
        guard let view, !view.isDragging, !view.isDecelerating else { return }
        view.contentOffset.y = fromTop - view.adjustedContentInset.top
    }

    func advance(_ delta: CGFloat) {
        guard let view else { return }
        pendingY = view.contentOffset.y + view.adjustedContentInset.top + delta
    }

    private func report() {
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queued = false
            guard let view = self.view else { return }
            let inset = view.adjustedContentInset
            self.changed?(HistoryGeometry(y: view.contentOffset.y, content: view.contentSize.height,
                                          container: view.bounds.height - inset.top - inset.bottom,
                                          top: inset.top, bottom: inset.bottom))
        }
    }
}
