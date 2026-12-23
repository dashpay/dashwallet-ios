//
//  CardsRelayEntryPicker.swift
//  dashpay
//
//  Picks the one CardsRelay entry to keep for a merchant when the sync sends several.
//  Order: enabled, then range (`DenominationType.rangeValues`) before fixed, then the lowest savings, then the
//  first in explore order.
//

import Foundation

enum CardsRelayEntryPicker {
    typealias Info = ExplorePointOfUse.Merchant.GiftCardProviderInfo

    enum Kind: Equatable {
        case fixed
        case range
    }

    struct DuplicateNote: Equatable {
        let keptKind: Kind
        let keptIsEnabled: Bool
        let droppedCount: Int
    }

    struct Result {
        let kept: Info
        let note: DuplicateNote?
    }

    static func pick(from entries: [Info]) -> Result? {
        guard var best = entries.first else { return nil }
        for entry in entries.dropFirst() where isBetter(entry, than: best) {
            best = entry
        }
        let note = entries.count > 1
            ? DuplicateNote(keptKind: kind(of: best),
                            keptIsEnabled: best.isEnabled == true,
                            droppedCount: entries.count - 1)
            : nil
        return Result(kept: best, note: note)
    }

    private static func kind(of entry: Info) -> Kind {
        DenominationType.isRange(entry.denominationsType) ? .range : .fixed
    }

    /// Strictly better only, so a true tie keeps the earlier entry.
    private static func isBetter(_ a: Info, than b: Info) -> Bool {
        let aEnabled = a.isEnabled == true
        let bEnabled = b.isEnabled == true
        if aEnabled != bEnabled { return aEnabled }
        let aKind = kind(of: a)
        let bKind = kind(of: b)
        if aKind != bKind { return aKind == .range }
        return a.savingsPercentage < b.savingsPercentage
    }
}
