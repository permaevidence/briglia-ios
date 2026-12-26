/// One writer per additional slot. A stop in progress still owns the slot.
/// A failed stop retains the original host.
@MainActor
final class AdditionalLinkCache<Link: AnyObject> {
    private struct Entry {
        let link: Link
        var closing = false
    }
    private var running: [LinkSlot: Entry] = [:]

    func open(_ slot: LinkSlot, make: () throws -> Link) throws -> Link {
        guard slot != .legacy else { throw LinkSlotFactory.Failure.unknownSlot }
        if let entry = running[slot] {
            guard !entry.closing else { throw LinkSlotFactory.Failure.unavailable }
            return entry.link
        }
        let link = try make()
        running[slot] = Entry(link: link)
        return link
    }

    func isOpen(_ link: Link, in slot: LinkSlot) -> Bool {
        guard let entry = running[slot] else { return false }
        return entry.link === link && !entry.closing
    }

    func close(_ link: Link, in slot: LinkSlot, stop: @MainActor () async -> Bool) async -> Bool {
        guard isOpen(link, in: slot) else { return false }
        running[slot]?.closing = true
        let stopped = await stop()
        if stopped {
            running[slot] = nil
        } else {
            running[slot]?.closing = false
        }
        return stopped
    }
}
