import Foundation

extension NamedHostAction {
    /// Each kind numbers its entries separately, in slots 0 to 15.
    public static let slotCount = 16
    public static let maximumNameLength = 80

    /// "<name> copy", shortened so the result still fits the name limit.
    public static func copyName(_ name: String) -> String {
        let suffix = " copy"
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(base.prefix(maximumNameLength - suffix.count)) + suffix
    }
}

extension Array where Element == NamedHostAction {
    /// The first free slot of a kind, searching upward from `start` and then from 0.
    /// `ignoring` leaves out an entry that is about to be replaced.
    public func freeSlot(kind: String, ignoring id: UUID? = nil, from start: Int = 0) -> Int? {
        let occupied = Set(filter { $0.kind == kind && $0.id != id }.map(\.slot))
        let start = Swift.min(Swift.max(start, 0), NamedHostAction.slotCount)
        let order = Array<Int>(start..<NamedHostAction.slotCount) + Array<Int>(0..<start)
        return order.first { !occupied.contains($0) }
    }

    /// A copy of an entry with a new id and every setting kept, placed right after the original:
    /// next in the list, and in the first free slot after the original's.
    /// nil when the entry is missing or its kind has no free slot.
    public func duplicating(_ id: UUID, as newID: UUID = UUID()) -> (library: [NamedHostAction], copy: NamedHostAction)? {
        guard let position = firstIndex(where: { $0.id == id }) else { return nil }
        let original = self[position]
        guard let slot = freeSlot(kind: original.kind, from: original.slot + 1) else { return nil }
        let copy = NamedHostAction(id: newID, name: NamedHostAction.copyName(original.name), slot: slot, action: original.action)
        var library = self
        library.insert(copy, at: position + 1)
        return (library, copy)
    }
}
