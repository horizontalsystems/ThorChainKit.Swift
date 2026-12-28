import BigInt
import Foundation
@testable import ThorChainKit
import XCTest

final class BondManagerTests: XCTestCase {
    private let nodeA = BondFixture.nodeA
    private let nodeB = BondFixture.nodeB
    private let clock = Clock()

    func testStoresBondsPerNodeWithTheNodesOwnAmountAndStatus() async throws {
        let storage = FakeBondStorage()
        // Midgard names the nodes; the figures it gives are a moment older than the node's.
        let midgard = FakeBondsProvider { [Bond(nodeAddress: BondFixture.nodeA, amount: 0, status: .whitelisted), Bond(nodeAddress: BondFixture.nodeB, amount: 1, status: .active)] }
        let nodes = FakeNodes([nodeA: BondFixture.node(nodeA, .active, walletBond: 59_573_523), nodeB: BondFixture.node(nodeB, .standby, walletBond: 100_000_000)])
        let manager = manager(midgard, nodes, storage)

        try await manager.sync()

        XCTAssertEqual(manager.bonds, [Bond(nodeAddress: nodeA, amount: 59_573_523, status: .active), Bond(nodeAddress: nodeB, amount: 100_000_000, status: .standby)])
        XCTAssertEqual(manager.totalBonded, 159_573_523)
        XCTAssertEqual(storage.stored, manager.bonds)
    }

    func testTrackKeepsANodeMidgardHasNotNamed() async throws {
        let storage = FakeBondStorage()
        let manager = manager(FakeBondsProvider { [] }, FakeNodes([nodeA: BondFixture.node(nodeA, .whitelisted, walletBond: 100)]), storage)

        manager.track(nodeAddress: nodeA)
        XCTAssertEqual(manager.bonds, [Bond(nodeAddress: nodeA, amount: 0, status: .unknown)])

        try await manager.sync()
        XCTAssertEqual(manager.bonds, [Bond(nodeAddress: nodeA, amount: 100, status: .whitelisted)])
        XCTAssertEqual(storage.stored, manager.bonds)
    }

    func testTrackDoesNotWaitForARunningSync() async throws {
        let gate = Gate()
        let manager = manager(FakeBondsProvider { await gate.pass(); return [] }, FakeNodes([nodeA: BondFixture.node(nodeA, .whitelisted, walletBond: 100)]))

        let running = Task { try await manager.sync() }
        await gate.waitForArrival()
        manager.track(nodeAddress: nodeA)
        XCTAssertTrue(manager.bonds.isEmpty)
        await gate.open()
        try await running.value
        XCTAssertTrue(manager.bonds.isEmpty)

        try await manager.sync()
        XCTAssertEqual(manager.bonds, [Bond(nodeAddress: nodeA, amount: 100, status: .whitelisted)])
    }

    func testTrackSurvivesAStorageFailureAndLeavesAKnownNodeAlone() async throws {
        let storage = FakeBondStorage()
        storage.failing = true
        let manager = manager(FakeBondsProvider { [] }, FakeNodes([nodeA: BondFixture.node(nodeA, .whitelisted, walletBond: 100)]), storage)

        manager.track(nodeAddress: nodeA)
        XCTAssertEqual(manager.bonds, [Bond(nodeAddress: nodeA, amount: 0, status: .unknown)])
        XCTAssertTrue(storage.stored.isEmpty)

        storage.failing = false
        try await manager.sync()
        let synced = manager.bonds
        XCTAssertEqual(synced, [Bond(nodeAddress: nodeA, amount: 100, status: .whitelisted)])

        manager.track(nodeAddress: nodeA)
        XCTAssertEqual(manager.bonds, synced)
    }

    func testTheNodesOwnListDecidesWhateverMidgardSaid() async throws {
        let midgard = FakeBondsProvider { [Bond(nodeAddress: BondFixture.nodeA, amount: 200, status: .whitelisted)] }
        let manager = manager(midgard, FakeNodes([nodeA: BondFixture.node(nodeA, .standby, walletBond: nil)]))

        try await manager.sync()
        XCTAssertTrue(manager.bonds.isEmpty)
    }

    func testStoredNodesThatNoLongerConcernTheAddressAreDropped() async throws {
        let storage = FakeBondStorage([Bond(nodeAddress: nodeA, amount: 10, status: .standby), Bond(nodeAddress: nodeB, amount: 0, status: .unknown)])
        // One node removed the provider, the other address is not a node.
        let manager = manager(FakeBondsProvider { [] }, FakeNodes([nodeA: BondFixture.node(nodeA, .standby, walletBond: nil), nodeB: nil]), storage)

        try await manager.sync()

        XCTAssertTrue(manager.bonds.isEmpty)
        XCTAssertTrue(storage.stored.isEmpty)
        XCTAssertEqual(manager.totalBonded, 0)
    }

    func testMidgardIsAskedEveryFewMinutesButTheNodesEveryTime() async throws {
        let midgard = FakeBondsProvider { [Bond(nodeAddress: BondFixture.nodeA, amount: 10, status: .active)] }
        let nodes = FakeNodes([nodeA: BondFixture.node(nodeA, .active, walletBond: 10)])
        let manager = manager(midgard, nodes)

        try await manager.sync()
        nodes.set(BondFixture.node(nodeA, .active, walletBond: 25), for: nodeA)
        clock.advance(15)
        try await manager.sync()
        XCTAssertEqual(midgard.calls, 1)
        XCTAssertEqual(manager.totalBonded, 25)

        clock.advance(5 * 60)
        try await manager.sync()
        XCTAssertEqual(midgard.calls, 2)

        manager.requestDiscovery()
        try await manager.sync()
        XCTAssertEqual(midgard.calls, 3)

        manager.track(nodeAddress: nodeB)
        try await manager.sync()
        XCTAssertEqual(midgard.calls, 4)
    }

    func testAMidgardFailureIsFollowedByAPause() async throws {
        let midgard = FakeBondsProvider { throw MidgardProviderError.unavailable }
        let manager = manager(midgard, FakeNodes([:]))

        try await manager.sync()
        clock.advance(15)
        try await manager.sync()
        XCTAssertEqual(midgard.calls, 1)

        clock.advance(60)
        try await manager.sync()
        XCTAssertEqual(midgard.calls, 2)
    }

    func testBondsAreUnknownUntilMidgardHasAnswered() async throws {
        let midgard = FakeBondsProvider { throw MidgardProviderError.unavailable }
        let manager = manager(midgard, FakeNodes([:]))
        try await manager.sync()
        XCTAssertFalse(manager.bondsKnown)

        midgard.set { [] }
        clock.advance(60)
        try await manager.sync()
        XCTAssertTrue(manager.bonds.isEmpty)
        XCTAssertTrue(manager.bondsKnown)
    }

    func testBondsBecomeKnownOnlyTogetherWithTheListTheAnswerLedTo() async throws {
        let nodes = FakeNodes([nodeA: BondFixture.node(nodeA, .active, walletBond: 10)])
        let manager = manager(FakeBondsProvider { [Bond(nodeAddress: BondFixture.nodeA, amount: 10, status: .active)] }, nodes)
        let observed = Observed()
        nodes.onFetch = { observed.append(manager.bondsKnown) }
        let cancellable = manager.bondsKnownPublisher.sink { known in
            if known { observed.append(!manager.bonds.isEmpty) }
        }

        try await manager.sync()

        XCTAssertEqual(observed.values, [false, true])
        cancellable.cancel()
    }

    func testAnOutageKeepsWhatIsKnown() async throws {
        let stored = [Bond(nodeAddress: nodeA, amount: 10, status: .active)]
        let down = FakeBondsProvider { throw MidgardProviderError.unavailable }

        let bothDown = FakeBondStorage(stored)
        let first = manager(down, FakeNodes([:]), bothDown)
        XCTAssertTrue(first.bondsKnown)
        try await first.sync()
        XCTAssertEqual(first.bonds, stored)
        XCTAssertEqual(bothDown.saves, 0)

        let midgardDown = manager(down, FakeNodes([nodeA: BondFixture.node(nodeA, .standby, walletBond: 25)]), FakeBondStorage(stored))
        try await midgardDown.sync()
        XCTAssertEqual(midgardDown.bonds, [Bond(nodeAddress: nodeA, amount: 25, status: .standby)])

        let nodeDown = manager(FakeBondsProvider { [Bond(nodeAddress: BondFixture.nodeA, amount: 7, status: .active)] }, FakeNodes([:]))
        try await nodeDown.sync()
        XCTAssertEqual(nodeDown.bonds, [Bond(nodeAddress: nodeA, amount: 7, status: .active)])
    }

    func testCancellationPropagatesAndMidgardIsAskedAgain() async throws {
        let midgard = FakeBondsProvider { throw CancellationError() }
        let manager = manager(midgard, FakeNodes([:]))

        do {
            try await manager.sync()
            XCTFail("a cancelled sync must throw")
        } catch is CancellationError {}

        midgard.set { [] }
        try await manager.sync()
        XCTAssertEqual(midgard.calls, 2)
        XCTAssertTrue(manager.bondsKnown)
    }

    func testMidgardAnswersAreValidated() throws {
        let wallet = BondFixture.wallet
        func parse(_ json: String) throws -> [Bond] {
            try MidgardProvider.parseBonds(Data(json.utf8), expectedAddress: wallet)
        }

        XCTAssertEqual(
            try parse(#"{"address":"\#(wallet)","nodes":[{"address":"\#(nodeA)","bond":"174700000000","status":"Active"}],"totalBonded":"174700000000"}"#),
            [Bond(nodeAddress: nodeA, amount: 174_700_000_000, status: .active)]
        )
        for json in [
            #"{"address":"\#(nodeB)","nodes":[]}"#,
            #"{"address":"\#(wallet)"}"#,
            #"{"address":"\#(wallet)","nodes":[{"bond":"1","status":"Active"}]}"#,
            #"{"address":"\#(wallet)","nodes":[{"address":"\#(nodeA)","status":"Active"}]}"#,
            #"{"address":"\#(wallet)","nodes":[{"address":"\#(nodeA)","bond":"-5","status":"Active"}]}"#,
            #"{"address":"\#(wallet)","nodes":[{"address":"\#(nodeA)","bond":"1"}]}"#,
        ] {
            XCTAssertThrowsError(try parse(json), json)
        }
    }

    private func manager(_ midgard: FakeBondsProvider, _ nodes: FakeNodes, _ storage: FakeBondStorage = FakeBondStorage()) -> BondManager {
        BondManager(address: BondFixture.wallet, network: .mainnet, bondsProvider: midgard, nodeInfoProvider: nodes, storage: storage, now: { [clock] in clock.now })
    }
}

private final class Clock: @unchecked Sendable {
    private(set) var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { now += seconds }
}

private final class Observed: @unchecked Sendable {
    private(set) var values = [Bool]()
    func append(_ value: Bool) { values.append(value) }
}

private final class FakeBondsProvider: IBondsProvider, @unchecked Sendable {
    private(set) var calls = 0
    private var answer: @Sendable () async throws -> [Bond]

    init(_ answer: @escaping @Sendable () async throws -> [Bond]) { self.answer = answer }

    func set(_ answer: @escaping @Sendable () async throws -> [Bond]) { self.answer = answer }

    func fetchBonds(address _: String) async throws -> [Bond] {
        calls += 1
        return try await answer()
    }
}

/// A missing entry is a node that cannot be read, a nil one an address that is not a node.
private final class FakeNodes: INodeInfoProvider, @unchecked Sendable {
    private var nodes: [String: NodeInfo?]
    var onFetch: () -> Void = {}

    init(_ nodes: [String: NodeInfo?]) { self.nodes = nodes }

    func set(_ node: NodeInfo?, for address: String) { nodes.updateValue(node, forKey: address) }

    func fetchNode(address: Address) async throws -> NodeInfo? {
        onFetch()
        guard let node = nodes[address.raw] else { throw ThorNodeReadError.transport(kind: .offline) }
        return node
    }
}

private final class FakeBondStorage: IBondStorage, @unchecked Sendable {
    private(set) var stored: [Bond]
    private(set) var saves = 0
    var failing = false

    init(_ stored: [Bond] = []) { self.stored = stored }

    func bonds() throws -> [Bond] { stored }

    func save(bonds: [Bond]) throws {
        if failing { throw StorageError.invalid }
        saves += 1
        stored = bonds
    }
}

private actor Gate {
    private var arrived = false
    private var opened = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func pass() async {
        arrived = true
        arrival?.resume()
        arrival = nil
        guard !opened else { return }
        await withCheckedContinuation { release = $0 }
    }

    func waitForArrival() async {
        guard !arrived else { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func open() {
        opened = true
        release?.resume()
        release = nil
    }
}
