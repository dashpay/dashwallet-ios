//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Foundation
import SQLite
import Combine

private let logger = AppLogger(category: "transaction-metadata-dao")

// MARK: - Metadata Change Event

enum TransactionMetadataChange {
    case created(TransactionMetadata)
    case updated(TransactionMetadata, previousMetadata: TransactionMetadata)
    case deleted(TransactionMetadata)
    case deletedAll
}

// MARK: - TransactionMetadataDAO

protocol TransactionMetadataDAO {
    func create(dto: TransactionMetadata)
    /// Writes `dto` unless its wallet reads a row of the transaction already: its own or the shared one.
    func createIfMissing(dto: TransactionMetadata)
    /// What `walletId` knows about a transaction: its own row, else the one
    /// written before wallets were told apart. nil reads only the latter.
    func get(by hash: Data, walletId: Data?, ignoreCache: Bool) -> TransactionMetadata?
    /// Writes the fields `dto` sets to the row of `dto.walletId`.
    func update(dto: TransactionMetadata)
    func delete(dto: TransactionMetadata)
    func deleteAll()
}

extension TransactionMetadataDAO {
    func get(by hash: Data, walletId: Data?) -> TransactionMetadata? {
        return get(by: hash, walletId: walletId, ignoreCache: false)
    }
}

// MARK: - TransactionMetadataDAOImpl

class TransactionMetadataDAOImpl: NSObject, TransactionMetadataDAO, ObservableObject {
    private var db: Connection { connection() }
    private let connection: () -> Connection
    /// By transaction, then by the wallet that asked (empty for none). A wallet
    /// without a row of its own holds the shared one here.
    private var cache: [Data: [Data: TransactionMetadata]] = [:]

    private let queue = DispatchQueue(label: "org.dash.infrastructure.queue.transaction-metadata-dao", attributes: .concurrent)
    
    @Published private(set) var lastChange: TransactionMetadataChange?

    /// - Parameter connection: the database read on each call; by default the app's own.
    init(connection: @escaping () -> Connection = { DatabaseConnection.shared.db }) {
        self.connection = connection
        super.init()
    }

    /// Drops what the cache holds for a row that changed. The shared row can be
    /// cached under any wallet.
    private func forget(_ dto: TransactionMetadata) {
        if let walletId = dto.walletId {
            cache[dto.txHash]?[walletId] = nil
        } else {
            cache[dto.txHash] = nil
        }
    }

    private static func row(of dto: TransactionMetadata) -> Table {
        TransactionMetadata.table.filter(
            TransactionMetadata.txHashColumn == dto.txHash
                && TransactionMetadata.walletIdColumn == (dto.walletId ?? Data()))
    }

    /// The rows `walletId` reads of a transaction, first the one that counts:
    /// the wallet's own sorts before the shared one, whose id is empty.
    static func rows(of hash: Data, readBy walletId: Data?) -> Table {
        TransactionMetadata.table
            .filter(TransactionMetadata.txHashColumn == hash
                && [walletId ?? Data(), Data()].contains(TransactionMetadata.walletIdColumn))
            .order(TransactionMetadata.walletIdColumn.desc)
    }

    func create(dto: TransactionMetadata) {
        do {
            try db.run(Self.insertion(of: dto, or: .replace))

        } catch {
            logger.error("TransactionMetadataDAO: create failed: \(error)")
        }

        queue.async(flags: .barrier) { [weak self] in
            self?.forget(dto)
            self?.cache[dto.txHash, default: [:]][dto.walletId ?? Data()] = dto
            
            DispatchQueue.main.async {
                self?.lastChange = .created(dto)
            }
        }
    }

    /// For a caller that found no row: a read that failed looks the same, and a row that is there after all is kept.
    func createIfMissing(dto: TransactionMetadata) {
        do {
            try db.transaction {
                guard try db.scalar(Self.rows(of: dto.txHash, readBy: dto.walletId).count) == 0 else { return }
                try db.run(Self.insertion(of: dto, or: .ignore))
            }
        } catch {
            logger.error("TransactionMetadataDAO: create failed: \(error)")
        }
        guard let stored = get(by: dto.txHash, walletId: dto.walletId, ignoreCache: true) else { return }
        DispatchQueue.main.async { [weak self] in self?.lastChange = .created(stored) }
    }

    private static func insertion(of dto: TransactionMetadata, or conflict: OnConflict) -> Insert {
        TransactionMetadata.table.insert(
            or: conflict,
            TransactionMetadata.txHashColumn <- dto.txHash,
            TransactionMetadata.walletIdColumn <- (dto.walletId ?? Data()),
            TransactionMetadata.txCategoryColumn <- dto.taxCategory.rawValue,
            TransactionMetadata.txRateColumn <- dto.rate,
            TransactionMetadata.txRateCurrencyCodeColumn <- dto.rateCurrency,
            TransactionMetadata.txRateMaximumFractionDigitsColumn <- dto.rateMaximumFractionDigits,
            TransactionMetadata.timestamp <- dto.timestamp,
            TransactionMetadata.memo <- dto.memo,
            TransactionMetadata.service <- dto.service,
            TransactionMetadata.customIconId <- dto.customIconId)
    }

    func all() -> [TransactionMetadata] {
        rows(of: TransactionMetadata.table, operation: "all")
    }

    /// Every wallet's row of one transaction, for what does not depend on the
    /// wallet, such as a merchant's icon.
    func rows(by hash: Data) -> [TransactionMetadata] {
        rows(of: TransactionMetadata.table.filter(TransactionMetadata.txHashColumn == hash), operation: "rows")
    }

    func getCustomIcons() -> [TransactionMetadata] {
        rows(of: TransactionMetadata.table.filter(TransactionMetadata.customIconId != nil), operation: "getCustomIcons")
    }

    private func rows(of query: Table, operation: String) -> [TransactionMetadata] {
        do {
            return try Array(db.prepareRowIterator(query)).map { try TransactionMetadata(row: $0) }
        } catch {
            logger.error("TransactionMetadataDAO: \(operation, privacy: .public) failed: \(error)")
            return []
        }
    }

    func get(by hash: Data, walletId: Data?, ignoreCache: Bool = false) -> TransactionMetadata? {
        let wallet = walletId ?? Data()
        if !ignoreCache, let cached = queue.sync(execute: { cache[hash]?[wallet] }) {
            return cached
        }

        guard let userInfo = rows(of: Self.rows(of: hash, readBy: walletId).limit(1), operation: "get").first else {
            return nil
        }
        queue.async(flags: .barrier) { [weak self] in
            self?.cache[hash, default: [:]][wallet] = userInfo
        }
        return userInfo
    }

    func update(dto: TransactionMetadata) {
        guard let existingDto = get(by: dto.txHash, walletId: dto.walletId) else {
            create(dto: dto)
            return
        }

        // The wallet's first write: its own row starts as a copy of the shared
        // one, which stays as it is for the other wallets.
        guard existingDto.walletId == dto.walletId else {
            var own = existingDto.merging(dto)
            own.walletId = dto.walletId
            create(dto: own)
            return
        }
        
        do {
            var setters: [Setter] = []
            
            if dto.taxCategory != .unknown && existingDto.taxCategory != dto.taxCategory {
                setters.append(TransactionMetadata.txCategoryColumn <- dto.taxCategory.rawValue)
            }
            
            if let rate = dto.rate, existingDto.rate != rate {
                setters.append(TransactionMetadata.txRateColumn <- rate)
            }
            
            if let rateCurrency = dto.rateCurrency, existingDto.rateCurrency != rateCurrency {
                setters.append(TransactionMetadata.txRateCurrencyCodeColumn <- rateCurrency)
            }
            
            if let rateMaximumFractionDigits = dto.rateMaximumFractionDigits, existingDto.rateMaximumFractionDigits != rateMaximumFractionDigits {
                setters.append(TransactionMetadata.txRateMaximumFractionDigitsColumn <- rateMaximumFractionDigits)
            }
            
            if let timestamp = dto.timestamp, existingDto.timestamp != timestamp {
                setters.append(TransactionMetadata.timestamp <- timestamp)
            }
            
            if let memo = dto.memo, existingDto.memo != memo {
                setters.append(TransactionMetadata.memo <- memo)
            }
            
            if let service = dto.service, existingDto.service != service {
                setters.append(TransactionMetadata.service <- service)
            }
            
            if let customIconId = dto.customIconId, existingDto.customIconId != customIconId {
                setters.append(TransactionMetadata.customIconId <- customIconId)
            }
            
            if !setters.isEmpty {
                try db.run(Self.row(of: dto).update(setters))
                queue.async(flags: .barrier) { [weak self] in
                    self?.forget(dto)
                }
                
                // Update cache
                if let updated = get(by: dto.txHash, walletId: dto.walletId, ignoreCache: true) {
                    DispatchQueue.main.async { [weak self] in
                        self?.lastChange = .updated(updated, previousMetadata: existingDto)
                    }
                }
            }
        } catch {
            logger.error("TransactionMetadataDAO: update failed: \(error)")
        }
    }

    /// Deletes the row of `dto.walletId` only. The icon and the label of a
    /// transaction are looked up without a wallet, so it is published as
    /// deleted only when no other row of it is left.
    func delete(dto: TransactionMetadata) {
        do {
            try db.run(Self.row(of: dto).delete())
            let left = rows(by: dto.txHash)
            let change = (left.first { $0.customIconId != nil } ?? left.first)
                .map { TransactionMetadataChange.updated($0, previousMetadata: dto) } ?? .deleted(dto)

            queue.async(flags: .barrier) { [weak self] in
                self?.forget(dto)
                
                DispatchQueue.main.async {
                    self?.lastChange = change
                }
            }
        } catch {
            logger.error("TransactionMetadataDAO: delete failed: \(error)")
        }
    }

    /// Gives `walletId` the rate already recorded for a transaction in another
    /// wallet's row: it is closer to the transaction than today's. False when
    /// there is none.
    func copyRecordedRate(of hash: Data, to walletId: Data?) -> Bool {
        for recorded in rows(by: hash) {
            guard let rate = recorded.rate, let currency = recorded.rateCurrency,
                  let digits = recorded.rateMaximumFractionDigits else { continue }
            var stamp = TransactionMetadata(txHash: hash, walletId: walletId)
            stamp.update(rate: rate, currency: currency, maximumFractionDigits: digits)
            update(dto: stamp)
            return true
        }
        return false
    }

    /// Deletes a removed wallet's rows, and with them what the user set: the
    /// category and the memo. The rate, the icon and the service describe the
    /// transaction and cannot be found again for a wallet that is restored, so
    /// they stay in a row without a wallet. Nothing is published: the wallet's
    /// transactions leave the screen with it.
    func removeWallet(_ walletId: Data) {
        do {
            let wallet = Blob(bytes: [UInt8](walletId))
            try db.transaction {
                try db.run(
                    """
                    INSERT OR IGNORE INTO tx_userinfo
                        (txHash, walletId, taxCategory, rate, rateCurrencyCode, rateMaximumFractionDigits,
                         service, customIconId)
                    SELECT txHash, X'', 0, rate, rateCurrencyCode, rateMaximumFractionDigits, service, customIconId
                    FROM tx_userinfo
                    WHERE walletId = ? AND (rate IS NOT NULL OR service IS NOT NULL OR customIconId IS NOT NULL)
                    """,
                    wallet)
                try db.run("DELETE FROM tx_userinfo WHERE walletId = ?", wallet)
            }
            queue.async(flags: .barrier) { [weak self] in
                self?.cache = [:]
            }
        } catch {
            logger.error("TransactionMetadataDAO: removing a wallet's rows failed: \(error)")
        }
    }

    func deleteAll() {
        do {
            try db.run(TransactionMetadata.table.delete())
            queue.async(flags: .barrier) { [weak self] in
                self?.cache = [:]
                
                // Publish the delete all event
                DispatchQueue.main.async {
                    self?.lastChange = .deletedAll
                }
            }
        } catch {
            logger.error("TransactionMetadataDAO: deleteAll failed: \(error)")
        }
    }

    static let shared = TransactionMetadataDAOImpl()
}
