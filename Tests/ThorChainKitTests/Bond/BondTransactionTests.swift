import BigInt
import Foundation
@testable import ThorChainKit
import XCTest

final class BondTransactionTests: XCTestCase {
    private let node = BondFixture.nodeA

    func testABondIsASingleDepositCarryingTheAmount() async throws {
        let harness = try await SendHarness()
        let quote = try await harness.kit.bondQuote(node: Address(node, network: .mainnet), amount: 150_000_000)
        XCTAssertNil(quote.recipient)
        XCTAssertEqual(quote.amount, 150_000_000)

        _ = try await harness.kit.send(quote: quote, signer: harness.signer)

        let transaction = try XCTUnwrap(harness.broadcast.first)
        let (body, message, gas) = try decode(transaction)
        XCTAssertEqual(body.messages.count, 1)
        XCTAssertEqual(body.messages[0].typeURL, "/types.MsgDeposit")
        XCTAssertEqual(body.memo, "")
        XCTAssertEqual(gas, 600_000_000)
        XCTAssertEqual(message.memo, "BOND:\(node)")
        XCTAssertEqual(message.coins.map(\.amount), ["150000000"])
        XCTAssertEqual(message.coins.first?.asset.chain, "THOR")
        XCTAssertEqual(message.coins.first?.asset.symbol, "RUNE")
        XCTAssertEqual(message.signer, harness.sender.payload)
    }

    func testAnUnbondCarriesOneZeroCoinAndItsAmountInTheMemo() async throws {
        for (amount, memo) in [(BigUInt(150_000_000), "UNBOND:\(node):150000000"), (0, "UNBOND:\(node):0")] {
            let harness = try await SendHarness()
            let quote = try await harness.kit.unbondQuote(node: Address(node, network: .mainnet), amount: amount)
            XCTAssertEqual(quote.amount, 0)
            XCTAssertEqual(quote.totalDebit, quote.nativeFee)

            let submission = try await harness.kit.send(quote: quote, signer: harness.signer)
            XCTAssertEqual(submission.state, .checkTxAccepted)

            let (_, message, _) = try decode(XCTUnwrap(harness.broadcast.first))
            XCTAssertEqual(message.memo, memo)
            XCTAssertEqual(message.coins.map(\.amount), ["0"])
            XCTAssertEqual(message.coins.first?.asset.symbol, "RUNE")
        }
    }

    func testZeroIsRefusedEverywhereElse() async throws {
        let harness = try await SendHarness()
        let kit = harness.kit
        let address = try Address(node, network: .mainnet)

        await assertThrows(.invalidAmount) { _ = try await kit.bondQuote(node: address, amount: 0) }
        await assertThrows(.invalidAmount) { _ = try await kit.quote(to: address, amount: .exact(0)) }
        await assertThrows(.invalidAmount) { _ = try await kit.depositQuote(asset: .rune, denom: .rune, amount: .exact(0), memo: "UNBOND:\(self.node):0") }
        XCTAssertTrue(harness.broadcast.isEmpty)

        XCTAssertThrowsError(try SendHarness.snapshot(sender: harness.sender, recipient: node, amount: 0, allowsZeroAmount: true))
        XCTAssertThrowsError(try SendHarness.snapshot(sender: harness.sender, recipient: "", amount: 0, allowsZeroAmount: false))
    }

    func testMayaRefusesBondQuotes() async throws {
        let address = try Address("maya10sy79jhw9hw9sqwdgu0k4mw4qawzl7czewzs47", network: .mayaMainnet)
        let kit = makeTestKit(address: address)

        await assertThrows(.operationUnavailable) { _ = try await kit.bondQuote(node: address, amount: 1) }
        await assertThrows(.operationUnavailable) { _ = try await kit.unbondQuote(node: address, amount: 0) }
        XCTAssertTrue(kit.bondsKnown)
        XCTAssertEqual(kit.totalBonded, 0)
    }

    private func decode(_ transaction: SignedTransaction) throws -> (Cosmos_Tx_V1beta1_TxBody, Types_MsgDeposit, UInt64) {
        let raw = try Cosmos_Tx_V1beta1_TxRaw(serializedBytes: transaction.txRaw)
        let body = try Cosmos_Tx_V1beta1_TxBody(serializedBytes: raw.bodyBytes)
        let auth = try Cosmos_Tx_V1beta1_AuthInfo(serializedBytes: raw.authInfoBytes)
        return try (body, Types_MsgDeposit(serializedBytes: body.messages[0].value), auth.fee.gasLimit)
    }

    private func assertThrows(_ expected: SendError, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected)")
        } catch {
            XCTAssertEqual(error as? SendError, expected)
        }
    }
}

/// A kit whose preflight, account read and broadcast are answered locally, with the real
/// quote store, signer pipeline, journal and history.
final class SendHarness: @unchecked Sendable {
    enum Answer: Sendable { case accepted, lost, hang }

    let sender: Address
    let signer: Signer
    let kit: Kit
    let storage: TransactionStorage
    let repository: TransactionRepository
    let manager: TransactionManager
    private let lock = NSLock()
    private var transactions = [SignedTransaction]()
    /// Called when the node has the transaction, before its answer is back.
    var onBroadcast: ((SignedTransaction) -> Void)?

    var broadcast: [SignedTransaction] {
        lock.lock(); defer { lock.unlock() }
        return transactions
    }

    init(answer: Answer = .accepted, bondAmount: @escaping (String) -> BigUInt? = { _ in nil }) async throws {
        let privateKey = Data(repeating: 7, count: 32)
        signer = try Signer.instance(privateKey: privateKey)
        let sender = try Signer.address(privateKey: privateKey)
        self.sender = sender
        storage = try TransactionStorage(path: FileManager.default.temporaryDirectory.appendingPathComponent("bond-\(UUID().uuidString).sqlite").path)

        let namespace = "bond"
        let journal = SendJournal(storage: storage, persistenceNamespace: namespace)
        let barrier = PendingPublicationBarrier()
        let pending = PendingTransactionManager(journal: journal, publicationBarrier: barrier)
        repository = TransactionRepository(storage: storage, persistenceNamespace: namespace)
        manager = TransactionManager(storage: storage, repository: repository, journal: journal, pendingTransactionManager: pending, bondAmount: bondAmount)

        let recorder = Recorder()
        let runtime = TransactionSender(
            address: sender,
            persistenceNamespace: namespace,
            journal: journal,
            reservationStore: SequenceReservationStore(storage: storage),
            broadcastOperation: { _, transaction in
                recorder.record?(transaction)
                switch answer {
                case .accepted: return BroadcastResponse(txHash: transaction.transactionID.hash, code: 0, codespace: nil, sanitizedLog: nil)
                case .lost: throw BroadcastTransportError.transport
                case .hang:
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                    throw BroadcastTransportError.transport
                }
            },
            transactionManager: pending,
            historyTransactionManager: manager,
            publicationBarrier: barrier,
            sendAccountOperation: { _, _ in SendAccountInfo(accountNumber: 1, sequence: 2) }
        )
        await runtime.activate(generation: 1)
        kit = makeTestKit(
            address: sender,
            transactionSender: runtime,
            preflight: SendPreflightCoordinator(runtime: runtime, provider: EchoPreflightProvider(runtime: runtime)),
            pendingTransactionManager: pending
        )
        recorder.record = { [weak self] transaction in
            guard let self else { return }
            lock.lock(); transactions.append(transaction); lock.unlock()
            onBroadcast?(transaction)
        }
    }

    static func snapshot(sender: Address, recipient: String, amount: BigUInt, allowsZeroAmount: Bool) throws -> SendSnapshot {
        try SendSnapshot(
            familyID: "family", chainID: "thorchain-1", height: 12, sender: sender.raw, recipient: recipient,
            accountNumber: 1, sequence: 2, amount: amount, nativeFee: 2_000_000,
            mimir: MimirSnapshot(haltChainGlobal: -1, nodePauseChainGlobal: -1, haltNativeChain: -1, solvencyHaltNativeChain: -1),
            memoMaximumBytes: 256, allowsZeroAmount: allowsZeroAmount
        )
    }

    private final class Recorder: @unchecked Sendable {
        var record: ((SignedTransaction) -> Void)?
    }
}

/// Answers a preflight with what was requested, applying the same policy as the live provider.
private struct EchoPreflightProvider: ISendPreflightProvider {
    let runtime: TransactionSender

    func lease(minimumHeight _: Int64?) async throws -> EndpointLease {
        let family = try EndpointFamilyDescriptor(id: "family", cosmosRestURL: URL(string: "https://rest.example")!, cometBftURL: URL(string: "https://rpc.example")!)
        return EndpointLease(family: family, verifiedChainId: "thorchain-1", cosmosReadHeight: 12, cometReferenceHeight: 12, poolGeneration: 1)
    }

    func estimateFee() async throws -> BigUInt { 2_000_000 }

    func snapshot(request: SendQuoteRequest, lease: EndpointLease, height: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshot {
        try await snapshotResult(request: request, lease: lease, height: height, policy: policy, attempt: attempt).snapshot
    }

    func snapshotResult(request: SendQuoteRequest, lease _: EndpointLease, height _: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshotResult {
        let amount = try policy.resolve(amount: request.amount, allowingZero: request.allowsZeroAmount)
        let snapshot = try SendHarness.snapshot(sender: request.sender, recipient: request.recipient?.raw ?? "", amount: amount, allowsZeroAmount: request.allowsZeroAmount)
        return try await SendSnapshotResult(snapshot: snapshot, attempt: runtime.bindRoute(attempt, routeID: request.recipient == nil ? "mimir" : "recipient-account"))
    }
}
