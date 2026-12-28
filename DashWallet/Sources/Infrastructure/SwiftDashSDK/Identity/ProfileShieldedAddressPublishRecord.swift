//
//  ProfileShieldedAddressPublishRecord.swift
//  DashWallet
//
//  What this device remembers about the profile's shielded address for one
//  identity of one wallet on one network: the auto-publish mark,
//  which is only ever set and goes only with a wipe, and the last known
//  publish state, which each proved profile reading replaces. No address,
//  credits figure or Platform text is stored.
//

import Foundation

/// The last known publish state; the raw values are the stored strings, and any other stored string reads as none.
enum ProfileShieldedAddressPublishState: String {
    case published
    case notPublished
}

final class ProfileShieldedAddressPublishRecord {
    static let markBase = "profileShieldedAddressPublishMark"
    static let stateBase = "profileShieldedAddressLastKnownState"
    static let creditsMessageBase = "profileShieldedAddressCreditsMessage"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether the record can hold anything for `scope`: a scope without a wallet or identity id has no keys.
    func keeps(_ scope: IdentityShieldedScope) -> Bool {
        Self.key(Self.markBase, scope) != nil
    }

    func isMarked(_ scope: IdentityShieldedScope) -> Bool {
        guard let key = Self.key(Self.markBase, scope) else { return false }
        return defaults.bool(forKey: key)
    }

    /// Sets the mark. There is no way to unset it: only `clear(walletIdHex:)` and `clearAll()` remove it. A write
    /// whose facts were read with no `await` before it; one after an `await` passes a ticket.
    func recordMark(_ scope: IdentityShieldedScope) {
        guard let key = Self.key(Self.markBase, scope) else { return }
        defaults.set(true, forKey: key)
    }

    func lastKnownState(_ scope: IdentityShieldedScope) -> ProfileShieldedAddressPublishState? {
        guard let key = Self.key(Self.stateBase, scope) else { return nil }
        return defaults.string(forKey: key).flatMap(ProfileShieldedAddressPublishState.init(rawValue:))
    }

    /// A write whose facts were read with no `await` before it; one after an `await` passes a ticket.
    func setLastKnownState(_ state: ProfileShieldedAddressPublishState, scope: IdentityShieldedScope) {
        setLastKnownState(state, scope: scope, since: ticket(scope))
    }

    // MARK: - The credits message

    /// Whether the credits message stands for `scope`: the automatic write was refused for credits, and since then
    /// the holder has not closed the message, the address was not read as published, no later automatic write
    /// ended any other signed way, and no other identity, wallet or network became the session's.
    func hasCreditsMessage(_ scope: IdentityShieldedScope) -> Bool {
        guard let key = Self.key(Self.creditsMessageBase, scope) else { return false }
        return defaults.bool(forKey: key)
    }

    /// Sets the credits message of `scope` unless the record or the scope's wallet was cleared after `ticket`, or
    /// the scope is marked.
    func setCreditsMessage(_ scope: IdentityShieldedScope, since ticket: Ticket) {
        let written: Bool = Self.lock.withLock {
            // A marked scope is never published automatically again: its credits message no longer applies.
            guard isCurrent(ticket, walletIdHex: scope.walletId.hexEncodedString()), !isMarked(scope),
                  let key = Self.key(Self.creditsMessageBase, scope) else { return false }
            defaults.set(true, forKey: key)
            return true
        }
        if written { announceChange() }
    }

    /// The message of `scope` no longer stands: the holder closed it. A write whose facts were read with no `await`
    /// before it; one after an `await` passes a ticket.
    func clearCreditsMessage(_ scope: IdentityShieldedScope) {
        clearCreditsMessage(scope, since: ticket(scope))
    }

    /// Clears the credits message of `scope` unless the record or the scope's wallet was cleared after `ticket`: a
    /// reading that started before a wipe never ends the message a later run of the same wallet set.
    func clearCreditsMessage(_ scope: IdentityShieldedScope, since ticket: Ticket) {
        let cleared: Bool = Self.lock.withLock {
            guard isCurrent(ticket, walletIdHex: scope.walletId.hexEncodedString()),
                  let key = Self.key(Self.creditsMessageBase, scope), defaults.object(forKey: key) != nil else {
                return false
            }
            defaults.removeObject(forKey: key)
            return true
        }
        if cleared { announceChange() }
    }

    /// Every credits message but `kept`'s, or every one without `kept`: once another identity, wallet or network,
    /// or no identity, is the session's, the messages of the others no longer apply.
    func clearCreditsMessages(keeping kept: ProfileShieldedAddressScopeKey?) {
        let keep = kept.flatMap {
            Self.key(Self.creditsMessageBase, network: $0.network, walletId: $0.walletId, identityId: $0.identityId)
        }
        let prefix = Self.prefix(Self.creditsMessageBase)
        let stale = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) && $0 != keep }
        guard !stale.isEmpty else { return }
        stale.forEach(defaults.removeObject(forKey:))
        announceChange()
    }

    /// Posted, with the record's `UserDefaults` as the object, after a last known state or a credits message was
    /// written or the record was cleared; possibly off the main thread (a wipe clears on its own queue).
    static let didChangeNotification = Notification.Name("ProfileShieldedAddressPublishRecordDidChange")

    /// The clears a write must not cross: taken when the operation behind the write starts (before its first
    /// `await`), it makes the write a no-op once the whole record or the scope's wallet was cleared since. It also
    /// counts the scope's profile writes that had ended, so a reading that a write of this device crossed records
    /// no last known state: the reading after that write does.
    struct Ticket {
        fileprivate let all: Int
        fileprivate let wallet: Int
        fileprivate let writes: Int
    }

    func ticket(_ scope: IdentityShieldedScope) -> Ticket {
        Self.lock.withLock { currentTicket(scope) }
    }

    /// A profile write of `scope`'s shielded address ended that may have changed the profile (written, or not
    /// confirmed): a reading that started before it records no last known state.
    func profileWriteEnded(_ scope: IdentityShieldedScope) {
        guard let key = Self.key(Self.stateBase, scope) else { return }
        Self.lock.withLock { Self.writes[ObjectIdentifier(defaults), default: [:]][key, default: 0] += 1 }
    }

    /// Sets the mark unless the record or the scope's wallet was cleared after `ticket` was taken.
    func recordMark(_ scope: IdentityShieldedScope, since ticket: Ticket) {
        Self.lock.withLock {
            guard isCurrent(ticket, walletIdHex: scope.walletId.hexEncodedString()) else { return }
            recordMark(scope)
        }
    }

    /// Replaces the last known state unless the record or the scope's wallet was cleared after `ticket` was taken,
    /// or a profile write of the scope ended since. Readings that no write crossed: the last to end wins.
    func setLastKnownState(_ state: ProfileShieldedAddressPublishState, scope: IdentityShieldedScope,
                           since ticket: Ticket) {
        let written: Bool = Self.lock.withLock {
            guard isCurrent(ticket, walletIdHex: scope.walletId.hexEncodedString()),
                  currentTicket(scope).writes == ticket.writes,
                  let key = Self.key(Self.stateBase, scope) else { return false }
            defaults.set(state.rawValue, forKey: key)
            return true
        }
        if written { announceChange() }
    }

    /// Removes every base's keys of one wallet, on every network.
    func clear(walletIdHex: String) {
        let wallet = walletIdHex.lowercased()
        guard !wallet.isEmpty else { return }
        Self.lock.withLock {
            Self.clears[ObjectIdentifier(defaults), default: Clears()].wallets[wallet, default: 0] += 1
            removeKeys(ofWallet: wallet)
        }
        announceChange()
    }

    private func removeKeys(ofWallet wallet: String) {
        for key in defaults.dictionaryRepresentation().keys {
            for base in Self.bases {
                let prefix = Self.prefix(base)
                guard key.hasPrefix(prefix) else { continue }
                let segments = key.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
                if segments.count == 3, segments[1] == wallet {
                    defaults.removeObject(forKey: key)
                }
            }
        }
    }

    /// Removes every wallet's keys of every base, for the full wipe.
    func clearAll() {
        let prefixes = Self.bases.map(Self.prefix)
        Self.lock.withLock {
            Self.clears[ObjectIdentifier(defaults), default: Clears()].all += 1
            for key in defaults.dictionaryRepresentation().keys where prefixes.contains(where: { key.hasPrefix($0) }) {
                defaults.removeObject(forKey: key)
            }
        }
        announceChange()
    }

    /// How many times each record over one `UserDefaults` was cleared in this run of the app: every instance over
    /// the same defaults (the wiper makes its own) shares them. Writes and clears hold the lock, so a clear never
    /// falls between a write's check and its write.
    private struct Clears {
        var all = 0
        var wallets: [String: Int] = [:]
    }

    private static let lock = NSLock()
    private static var clears: [ObjectIdentifier: Clears] = [:]
    /// Per state key, how many profile writes of that scope ended in this run (`profileWriteEnded`).
    private static var writes: [ObjectIdentifier: [String: Int]] = [:]

    /// Call with the lock held.
    private func currentTicket(_ scope: IdentityShieldedScope) -> Ticket {
        let seen = Self.clears[ObjectIdentifier(defaults)] ?? Clears()
        let ended = Self.key(Self.stateBase, scope).flatMap { Self.writes[ObjectIdentifier(defaults)]?[$0] } ?? 0
        return Ticket(all: seen.all, wallet: seen.wallets[scope.walletId.hexEncodedString().lowercased()] ?? 0,
                      writes: ended)
    }

    /// Whether no clear of the whole record or of `walletId`'s keys happened since `ticket` was taken.
    func isCurrent(_ ticket: Ticket, walletId: Data) -> Bool {
        Self.lock.withLock { isCurrent(ticket, walletIdHex: walletId.hexEncodedString()) }
    }

    /// Call with the lock held: no clear since `ticket` was taken. A write of the scope does not fence the mark or
    /// the credits message: the mark is true of any proved reading, whenever it ended.
    private func isCurrent(_ ticket: Ticket, walletIdHex: String) -> Bool {
        let seen = Self.clears[ObjectIdentifier(defaults)] ?? Clears()
        return seen.all == ticket.all && (seen.wallets[walletIdHex.lowercased()] ?? 0) == ticket.wallet
    }

    private func announceChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: defaults)
    }

    private static let bases = [markBase, stateBase, creditsMessageBase]

    private static func prefix(_ base: String) -> String {
        "\(base).v1."
    }

    /// `<base>.v1.<network>.<walletIdHex>.<identityIdHex>`, or none for a scope without a wallet or identity id.
    private static func key(_ base: String, _ scope: IdentityShieldedScope) -> String? {
        key(base, network: scope.network, walletId: scope.walletId, identityId: scope.identityId)
    }

    private static func key(_ base: String, network: String, walletId: Data, identityId: Data) -> String? {
        guard !walletId.isEmpty, !identityId.isEmpty else { return nil }
        return "\(prefix(base))\(network).\(walletId.hexEncodedString()).\(identityId.hexEncodedString())"
    }
}
