import BigInt
import Combine
import Foundation

/// A sent transaction the node's answers settled as failed.
struct SettledTransaction {
    let transaction: Transaction
    /// The journal record's broadcast generation when the node was asked.
    let generation: UInt64
}

/// Historical counterpart of TronKit.TransactionManager. It owns the normalized
/// cache and its publication; it never owns a signer or a Cosmos sequence.
final class TransactionManager: @unchecked Sendable {
    private let storage: TransactionStorage
    private let repository: TransactionRepository
    private let journal: SendJournal
    private let pendingTransactionManager: PendingTransactionManager
    private let chain: Network.Chain
    // The bond last seen on a node, for an unbond of everything, whose memo names no amount.
    private let bondAmount: (String) -> BigUInt?
    private let allTransactionsSubject = PassthroughSubject<([Transaction], Bool), Never>()
    private let transactionsSubject = PassthroughSubject<[Transaction], Never>()

    init(storage: TransactionStorage, repository: TransactionRepository, journal: SendJournal, pendingTransactionManager: PendingTransactionManager, chain: Network.Chain = .thor, bondAmount: @escaping (String) -> BigUInt? = { _ in nil }) {
        self.storage = storage
        self.repository = repository
        self.journal = journal
        self.pendingTransactionManager = pendingTransactionManager
        self.chain = chain
        self.bondAmount = bondAmount
    }

    var allTransactionsPublisher: AnyPublisher<([Transaction], Bool), Never> {
        allTransactionsSubject.eraseToAnyPublisher()
    }

    var transactionsPublisher: AnyPublisher<[Transaction], Never> {
        transactionsSubject.eraseToAnyPublisher()
    }

    func transactions(hash: String? = nil, descending: Bool = true, limit: Int? = nil) -> [Transaction] {
        (try? repository.transactions(hash: hash, descending: descending, limit: limit)) ?? []
    }

    /// The newest ones. Throws when the history cannot be read, which an empty list would hide.
    func latestTransactions(limit: Int) throws -> [Transaction] {
        try repository.transactions(limit: limit)
    }

    func transaction(transactionID: TransactionID) throws -> Transaction? {
        try repository.transaction(transactionID: transactionID)
    }

    @discardableResult
    func save(transactions: [Transaction]) throws -> [Transaction] {
        let changed = try storage.write { db in
            let changed = try repository.save(transactions, in: db)
            try journal.removeIncluded(transactionIDs: transactions.filter(\.isTerminal).map(\.transactionId), in: db)
            return changed
        }
        _ = pendingTransactionManager.refresh()
        return changed
    }

    /// The journal's record of a transaction the kit sent; nil when it has none.
    func sentRecord(transactionID: TransactionID) -> SendJournalRecord? {
        try? journal.record(for: transactionID)
    }

    /// Rows the node settled as failed. Midgard never reports them, so this is also where
    /// their journal entry and sequence reservation end. One that is being broadcast, or was
    /// again since `generation` was read, is left alone: the answer was about an earlier try.
    func save(settled: [SettledTransaction]) throws {
        guard !settled.isEmpty else { return }
        try storage.write { db in
            let transactions = try settled.filter {
                guard let record = try journal.record(for: $0.transaction.transactionId, in: db) else { return false }
                return record.state != .broadcasting && record.broadcastGeneration == $0.generation
            }.map(\.transaction)
            _ = try repository.save(transactions, in: db)
            try journal.removeIncluded(transactionIDs: transactions.map(\.transactionId), in: db)
        }
        _ = pendingTransactionManager.refresh()
    }

    func process(initial: Bool) {
        let transactions: [Transaction]
        do {
            transactions = try storage.write { db in
                let transactions = try repository.unprocessedTransactions(in: db)
                try repository.markProcessed(in: db)
                return transactions
            }
        } catch {
            return
        }
        guard !transactions.isEmpty else { return }
        allTransactionsSubject.send((transactions, initial))
        transactionsSubject.send(transactions)
    }

    func reconcileLocalTransactions() throws {
        let records = try journal.records()
        let pending = records.compactMap { localTransaction($0) }
        let rejected = Set(records.filter { $0.state == .rejected }.map(\.transactionID))

        let changed = try storage.write { db -> Bool in
            var changed = try !(repository.saveLocal(pending, in: db)).isEmpty
            for transactionID in rejected {
                guard let transaction = try repository.pendingTransaction(transactionID: transactionID, in: db) else { continue }
                changed = try !(repository.save([transaction.failed()], in: db)).isEmpty || changed
            }
            return changed
        }
        _ = pendingTransactionManager.refresh()
        if changed { process(initial: false) }
    }

    private func localTransaction(_ record: SendJournalRecord) -> Transaction? {
        let amount = record.amount.isEmpty ? BigUInt(0) : BigUInt(record.amount)
        let bondMemo = chain == .thor && record.recipient.isEmpty ? BondMemo.parse(record.memo) : nil
        guard record.state != .rejected, amount > 0 || bondMemo?.kind == .unbond else { return nil }
        let nanoseconds = Int64(record.createdAt.timeIntervalSince1970 * 1_000_000_000)
        // Midgard notation, because the record that replaces this one will use it. A bare
        // bank denom like "tcy" would never match its own confirmation.
        let asset = (try? chain.asset(for: record.denom.rawValue))?.description ?? chain.nativeAsset.description
        let type: String
        // Midgard notation, matching the record that will replace this one once the
        // action appears: `in` is the sending side, `out` the receiving side.
        var incoming = [CoinTransfer(address: record.sender, asset: asset, amount: amount)]
        var outgoing = [CoinTransfer]()
        switch bondMemo?.kind {
        case .bond:
            type = "bond"
        case .unbond:
            type = "unbond"
            incoming = []
            // What comes back is known only once the node has processed it. Until then the row
            // carries what is expected; a 0 would read as nothing returned.
            let requested = bondMemo?.amount ?? 0
            let expected = requested > 0 ? requested : bondMemo.flatMap { bondAmount($0.nodeAddress) } ?? 0
            if let bondMemo, expected > 0 {
                outgoing = [CoinTransfer(address: bondMemo.nodeAddress, asset: asset, amount: expected)]
            }
        case nil:
            type = "send"
            // A deposit has no recipient, and a transfer to nowhere cannot be read back:
            // the stored form rejects an empty address. Writing one made the row
            // invisible until Midgard replaced it with an indexed action.
            if !record.recipient.isEmpty {
                outgoing = [CoinTransfer(address: record.recipient, asset: asset, amount: amount)]
            }
        }
        return Transaction(
            transactionId: record.transactionID,
            blockHeight: 0,
            timestamp: record.createdAt,
            timestampNanoseconds: nanoseconds,
            type: type,
            status: "pending",
            memo: record.memo,
            incoming: incoming,
            outgoing: outgoing,
            // Quoted at preflight and charged in RUNE whatever was sent.
            fee: record.quotedNativeFee.isEmpty ? nil : BigUInt(record.quotedNativeFee)
        )
    }
}
