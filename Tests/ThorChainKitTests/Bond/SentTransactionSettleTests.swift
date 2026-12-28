import BigInt
import Foundation
@testable import ThorChainKit
import XCTest

final class SentTransactionSettleTests: XCTestCase {
    private let node = BondFixture.nodeA

    func testABondIsPendingWithItsTypeMemoAndTransfers() async throws {
        let harness = try await SendHarness()
        let row = try await sendBond(harness)

        XCTAssertTrue(row.isSentLocally)
        XCTAssertEqual(row.type, "bond")
        XCTAssertEqual(row.memo, "BOND:\(node)")
        XCTAssertEqual(row.incoming, [CoinTransfer(address: harness.sender.raw, asset: "THOR.RUNE", amount: 100)])
        XCTAssertEqual(row.outgoing, [])
    }

    func testAnUnbondIsPendingWithWhatIsExpectedBack() async throws {
        for (amount, known, expected) in [(BigUInt(40), BigUInt(100), BigUInt(40)), (0, 100, 100), (0, nil, nil)] as [(BigUInt, BigUInt?, BigUInt?)] {
            let harness = try await SendHarness(bondAmount: { _ in known })
            let quote = try await harness.kit.unbondQuote(node: Address(node, network: .mainnet), amount: amount)
            _ = try await harness.kit.send(quote: quote, signer: harness.signer)

            let row = try XCTUnwrap(harness.manager.transactions().first)
            XCTAssertTrue(row.isSentLocally)
            XCTAssertEqual(row.type, "unbond")
            XCTAssertEqual(row.incoming, [])
            XCTAssertEqual(row.outgoing, expected.map { [CoinTransfer(address: node, asset: "THOR.RUNE", amount: $0)] } ?? [])
        }
    }

    func testALostAnswerLeavesThePendingRow() async throws {
        let harness = try await SendHarness(answer: .lost)
        let quote = try await harness.kit.bondQuote(node: Address(node, network: .mainnet), amount: 100)
        let submission = try await harness.kit.send(quote: quote, signer: harness.signer)

        XCTAssertEqual(submission.state, .unknown)
        XCTAssertEqual(harness.manager.transactions().first?.isSentLocally, true)
    }

    func testCancellingTheCallerKeepsThePendingRow() async throws {
        let harness = try await SendHarness(answer: .hang)
        let quote = try await harness.kit.bondQuote(node: Address(node, network: .mainnet), amount: 100)
        let sending = Task { try await harness.kit.send(quote: quote, signer: harness.signer) }
        for _ in 0 ..< 200 where harness.broadcast.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(harness.broadcast.count, 1)

        sending.cancel()
        let submission = try await sending.value

        XCTAssertEqual(submission.state, .unknown)
        XCTAssertEqual(harness.manager.transactions().first?.transactionId, submission.transactionId)
        XCTAssertEqual(harness.manager.transactions().first?.isSentLocally, true)
    }

    func testATransactionSyncedBeforeTheAnswerIsAccepted() async throws {
        for (hasOlder, status, expected) in [(false, "success", SendSubmission.State.checkTxAccepted), (true, "success", .checkTxAccepted), (true, nil, .unknown)] as [(Bool, String?, SendSubmission.State)] {
            let harness = try await SendHarness()
            let older = try record(XCTUnwrap(TransactionID(hash: String(repeating: "A", count: 64))), "success", at: Date(timeIntervalSince1970: 100))
            if hasOlder { try harness.manager.save(transactions: [older]) }
            let journal = SendJournal(storage: harness.storage, persistenceNamespace: "bond")
            harness.onBroadcast = { [self] transaction in
                do {
                    if let status {
                        // Ends the journal entry too.
                        try harness.manager.save(transactions: [record(transaction.transactionID, status, at: Date())])
                    } else {
                        try journal.removeIncluded(transactionIDs: [transaction.transactionID])
                    }
                } catch {
                    XCTFail("\(error)")
                }
            }
            let quote = try await harness.kit.bondQuote(node: Address(node, network: .mainnet), amount: 100)
            let submission = try await harness.kit.send(quote: quote, signer: harness.signer)
            XCTAssertEqual(submission.state, expected, "\(hasOlder) \(status ?? "local row")")
        }
    }

    func testATransactionBroadcastAgainIsNotSettled() async throws {
        let harness = try await SendHarness()
        let row = try await sendBond(harness)
        let journal = SendJournal(storage: harness.storage, persistenceNamespace: "bond")
        let generation = try XCTUnwrap(journal.record(for: row.transactionId)).broadcastGeneration
        func settle() throws -> String? {
            try harness.manager.save(settled: [SettledTransaction(transaction: row.failed(), generation: generation)])
            return harness.manager.transactions().first?.status
        }

        XCTAssertTrue(try journal.transition(transactionID: row.transactionId, from: .checkTxAccepted, expectedGeneration: generation, to: .broadcasting, generation: generation))
        XCTAssertEqual(try settle(), "pending")
        XCTAssertTrue(try journal.transition(transactionID: row.transactionId, from: .broadcasting, expectedGeneration: generation, to: .unknown, generation: generation + 1))
        XCTAssertEqual(try settle(), "pending")
        XCTAssertNotNil(try journal.record(for: row.transactionId))
    }

    func testAnUnreadableHistoryIsNotAnEmptyOne() async throws {
        let harness = try await SendHarness()
        _ = try await sendBond(harness)
        XCTAssertEqual(try harness.manager.latestTransactions(limit: 5).count, 1)

        try harness.storage.write { try $0.execute(sql: "UPDATE transactions SET incoming = 'broken'") }
        XCTAssertThrowsError(try harness.manager.latestTransactions(limit: 5))
    }

    func testStaysPendingWhileTheOutcomeIsOpen() async throws {
        // The bond is signed with sequence 2.
        for (outcome, minutes, sequence) in [
            (.notFound, 29, 2), (.included(code: 0), 31, 3), (.included(code: nil), 31, 3), (.undecided, 31, 2),
            // Its sequence was used, so it may well have been included.
            (.notFound, 31, 3),
            // Refused by a node that does not count it as included.
            (.included(code: 5), 1, 2),
            (.notFound, 31, nil), (.included(code: 5), 31, nil),
        ] as [(TransactionOutcome, Double, UInt64?)] {
            let harness = try await SendHarness()
            let row = try await sendBond(harness)
            await sync(harness, outcome: outcome, sequence: sequence, now: row.timestamp.addingTimeInterval(minutes * 60))
            XCTAssertEqual(harness.manager.transactions().first?.status, "pending", "\(outcome) \(minutes) \(String(describing: sequence))")
        }
    }

    func testIsFailedByTheNodesCodeOrWhenNeverIncluded() async throws {
        for (outcome, minutes, sequence) in [(.included(code: 5), 1, 3), (.included(code: 5), 31, 2), (.notFound, 31, 2)] as [(TransactionOutcome, Double, UInt64)] {
            let harness = try await SendHarness()
            let row = try await sendBond(harness)
            await sync(harness, outcome: outcome, sequence: sequence, now: row.timestamp.addingTimeInterval(minutes * 60))

            let failed = try XCTUnwrap(harness.manager.transactions().first)
            XCTAssertEqual(failed.status, "failed")
            XCTAssertEqual(failed.type, "bond")
            XCTAssertEqual(failed.memo, row.memo)
            XCTAssertEqual(failed.incoming, row.incoming)

            // The sequence it held is free again, or no further send could be made.
            let next = try await harness.kit.bondQuote(node: Address(node, network: .mainnet), amount: 7)
            _ = try await harness.kit.send(quote: next, signer: harness.signer)

            // Midgard reports it after all.
            await sync(harness, outcome: .undecided, now: Date(), reported: [row.transactionId: "success"])
            XCTAssertEqual(harness.manager.transactions().first { $0.transactionId == row.transactionId }?.status, "success")
        }
    }

    func testMidgardsRecordReplacesTheRowAndItsPendingIsNotSettledByTheNode() async throws {
        let harness = try await SendHarness()
        let row = try await sendBond(harness)

        await sync(harness, outcome: .included(code: 5), now: Date(), reported: [row.transactionId: "pending"])
        XCTAssertEqual(harness.manager.transactions().first?.status, "pending")
        XCTAssertEqual(harness.manager.transactions().first?.isSentLocally, false)

        // Reported earlier, and now missing from the answer.
        await sync(harness, outcome: .included(code: 5), now: Date())
        XCTAssertEqual(harness.manager.transactions().first?.status, "pending")
    }

    func testReadsTheNodesAnswer() throws {
        let id = try XCTUnwrap(TransactionID(hash: String(repeating: "AB", count: 32)))
        func parse(_ json: String, _ status: Int) -> TransactionOutcome {
            TransactionOutcomeClient.parse(Data(json.utf8), statusCode: status, transactionID: id)
        }

        // The live gateway answers with both the transaction and its response.
        XCTAssertEqual(parse(#"{"tx":{},"tx_response":{"height":"5","txhash":"\#(id.hash)","code":0}}"#, 200), .included(code: 0))
        XCTAssertEqual(parse(#"{"tx_response":{"txhash":"\#(id.hash)","code":5}}"#, 200), .included(code: 5))
        XCTAssertEqual(parse(#"{"tx_response":{"txhash":"\#(id.hash)"}}"#, 200), .included(code: nil))
        XCTAssertEqual(parse(#"{"tx_response":{"txhash":"\#(String(repeating: "C", count: 64))","code":5}}"#, 200), .undecided)
        XCTAssertEqual(parse(#"{"code":5,"message":"tx not found: \#(id.hash)","details":[]}"#, 404), .notFound)
        XCTAssertEqual(parse(#"{"code":5,"message":"not found"}"#, 404), .undecided)
        XCTAssertEqual(parse("<html>", 404), .undecided)
        XCTAssertEqual(parse("{}", 503), .undecided)
    }

    private func record(_ id: TransactionID, _ status: String, at date: Date) -> Transaction {
        Transaction(
            transactionId: id, blockHeight: 5, timestamp: date, timestampNanoseconds: Int64(date.timeIntervalSince1970 * 1_000_000_000), type: "bond",
            status: status, memo: nil, incoming: [], outgoing: [], fee: nil
        )
    }

    private func sendBond(_ harness: SendHarness) async throws -> Transaction {
        let quote = try await harness.kit.bondQuote(node: Address(node, network: .mainnet), amount: 100)
        _ = try await harness.kit.send(quote: quote, signer: harness.signer)
        return try XCTUnwrap(harness.manager.transactions().first)
    }

    private func sync(_ harness: SendHarness, outcome: TransactionOutcome, sequence: UInt64? = 3, now: Date, reported: [TransactionID: String] = [:]) async {
        let syncer = TransactionSyncer(
            provider: ReportingProvider(reported: reported, sender: harness.sender.raw),
            repository: harness.repository,
            transactionManager: harness.manager,
            address: harness.sender,
            outcomeOperation: { _ in outcome },
            sequenceOperation: { sequence },
            now: { now }
        )
        let synced = expectation(description: "synced")
        let cancellable = syncer.statePublisher.sink { if $0 == .synced { synced.fulfill() } }
        syncer.sync()
        await fulfillment(of: [synced], timeout: 5)
        cancellable.cancel()
    }
}

private struct ReportingProvider: IHistoryProvider {
    let reported: [TransactionID: String]
    let sender: String

    func fetchActions(address _: String, limit _: Int, nextPageToken _: String?, transactionID: TransactionID?) async throws -> MidgardActionPage {
        // Asked without an id it lists everything it has indexed.
        let actions = try reported.filter { transactionID == nil || $0.key == transactionID }.map { id, status in
            try JSONDecoder().decode(MidgardAction.self, from: Data("""
            {"date":"1798435427034345914","height":"123","type":"bond","status":"\(status)","in":[{"address":"\(sender)","txID":"\(id.hash)","coins":[{"asset":"THOR.RUNE","amount":"100"}]}],"out":[]}
            """.utf8))
        }
        return MidgardActionPage(actions: actions, nextPageToken: nil)
    }
}
