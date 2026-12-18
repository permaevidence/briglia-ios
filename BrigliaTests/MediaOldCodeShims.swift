import BrigliaLink
import Foundation

#if OLDCODE_MEDIA
// What `5c22847` did, for the old-code run of MediaFullQualityTests (-D
// OLDCODE_MEDIA; only MF2 is run): a file had one copy, and there was no
// "Full quality" switch.
extension OutgoingFile {
    enum Original: Sendable, Equatable {
        case copy(bytes: [UInt8], name: String, mime: String, dimensions: String?)
        case tooLarge(Int)
    }
    var original: Original? {
        get { nil }
        set {}
    }
    func resolved(fullQuality: Bool, compressTooLarge: Bool = false) -> OutgoingFile? { self }
}

extension ChatFront {
    var draftFullQuality: Bool { false }
    func setFullQuality(_ on: Bool) {}
    @discardableResult
    func sendDraft(compressTooLarge: Bool) -> UUID? { sendDraft() }
}
#endif
