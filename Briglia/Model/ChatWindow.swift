import Foundation

/// The leading edge is a message, not a count from the moving tail.
/// Only the first appearance (or a reset) takes the last 60.
struct ChatWindow: Equatable {
    static let initial = 60
    static let step = 60

    private(set) var place: String
    private(set) var first: UUID?

    init(place: String, messages: [ChatMessage], scrollTo: Int? = nil) {
        self.place = place
        var start = max(0, messages.count - Self.initial)
        if let scrollTo, messages.indices.contains(scrollTo) {
            start = min(start, scrollTo)
        }
        first = messages.dropFirst(start).first?.id
    }

    /// Resolve before rendering, including a replacement without an intervening
    /// empty frame. The caller adopts the returned edge for subsequent appends.
    func resolved(place: String, messages: [ChatMessage]) -> ChatWindow {
        if self.place == place, let first, messages.lastIndex(where: { $0.id == first }) != nil { return self }
        return ChatWindow(place: place, messages: messages)
    }

    func shown(in messages: [ChatMessage]) -> ArraySlice<ChatMessage> {
        guard let first, let index = messages.lastIndex(where: { $0.id == first }) else {
            return messages.suffix(Self.initial)
        }
        return messages[index...]
    }

    mutating func showEarlier(in messages: [ChatMessage]) {
        let start = shown(in: messages).startIndex
        guard start > 0 else { return }
        first = messages[max(0, start - Self.step)].id
    }
}
