import Foundation
@testable import ThorChainKit
import XCTest

final class ReadOperationCoordinatorS1_04Tests: XCTestCase {
    func testCancellationDuringSuccessLinearizationDoesNotReturnSuccess() async throws {
        let first = try family(id: "first")
        let configuration = try EndpointConfiguration(
            families: [first],
            policy: EndpointPolicy(maximumAttempts: 1, maximumBalancePageCount: 4)
        )
        let client = ScriptedReadClient()
        await client.setOutcome(for: "first", outcome: .success)
        let pool = EndpointPool(
            network: .mainnet,
            configuration: configuration,
            probe: HealthyS1_04Probe()
        )
        let cancellation = CoordinatorCancellationBox()
        let coordinator = ReadOperationCoordinator(
            pool: pool,
            client: client,
            configuration: configuration,
            wallClock: CancellingAccountReadWallClock(cancellation: cancellation)
        )
        let testAddress = try address()
        let operation = Task {
            try await coordinator.read(address: testAddress)
        }
        cancellation.set { operation.cancel() }

        do {
            _ = try await operation.value
            XCTFail("Expected cancellation to win over success")
        } catch is CancellationError {
            // expected
        }
    }

    func testAFailingProviderIsRetriedInPlaceAndNeverSwappedForAnother() async throws {
        let first = try family(id: "first")
        let second = try family(id: "second")
        let configuration = try EndpointConfiguration(
            families: [first, second],
            policy: EndpointPolicy(maximumBalancePageCount: 4)
        )
        let client = ScriptedReadClient()
        await client.setOutcome(for: "first", outcome: .retryable)
        await client.setOutcome(for: "second", outcome: .success)
        let pool = EndpointPool(
            network: .mainnet,
            configuration: configuration,
            probe: HealthyS1_04Probe()
        )
        let delays = DelayRecorder()
        let coordinator = ReadOperationCoordinator(
            pool: pool,
            client: client,
            configuration: configuration,
            sleeper: { await delays.append($0) }
        )

        // The provider is picked in settings. A second family answering is not a reason
        // to move there behind the user's back, so all three tries go to the same one
        // and the failure is then reported as it came.
        do {
            _ = try await coordinator.read(address: address())
            XCTFail("a provider that keeps failing must surface its error")
        } catch let error as ThorNodeReadError {
            guard case let .httpStatus(_, code, _) = error else { return XCTFail("unexpected \(error)") }
            XCTAssertEqual(code, 503)
        }

        let familyCalls = await client.familyCalls
        XCTAssertEqual(Set(familyCalls), ["first"])
        // Three attempts, each reading the account and the balances.
        XCTAssertEqual(familyCalls.count, 6)
        let recordedDelays = await delays.values
        XCTAssertEqual(recordedDelays, [1, 2])
    }

    func testFailoverMovesToNextFamilyOnRetryableFailure() async throws {
        let fixture = try failoverFixture(outcomes: ["first": .retryable, "second": .success])

        let result = try await fixture.coordinator.read(address: address())

        XCTAssertEqual(result.familyId, "second")
        XCTAssertEqual(result.account?.accountNumber, 1)
        let familyCalls = await fixture.client.familyCalls
        XCTAssertEqual(familyCalls.first, "first")
        XCTAssertEqual(familyCalls.last, "second")
        XCTAssertEqual(Set(familyCalls), ["first", "second"])
        XCTAssertFalse(familyCalls.drop(while: { $0 == "first" }).contains("first"))
        let recordedDelays = await fixture.delays.values
        XCTAssertEqual(recordedDelays, [])
    }

    func testFailoverThrowsLastReadFailureWhenEveryFamilyFails() async throws {
        let fixture = try failoverFixture(outcomes: ["first": .retryable, "second": .retryable])

        do {
            _ = try await fixture.coordinator.read(address: address())
            XCTFail("every family failing must surface the last read failure")
        } catch let error as ThorNodeReadError {
            guard case let .httpStatus(_, code, _) = error else { return XCTFail("unexpected \(error)") }
            XCTAssertEqual(code, 503)
        }

        let familyCalls = await fixture.client.familyCalls
        XCTAssertEqual(Set(familyCalls), ["first", "second"])
        let recordedDelays = await fixture.delays.values
        XCTAssertEqual(recordedDelays, [])


        let cooling = try failoverFixture(outcomes: ["first": .retryable, "second": .success])
        // Puts the first family on its cooldown.
        _ = try await cooling.coordinator.read(address: address())
        await cooling.client.setOutcome(for: "second", outcome: .retryable)

        // The second family fails and the only one left is cooling down: the read failure,
        // which names the node, is what comes out, not the pool having no family left.
        do {
            _ = try await cooling.coordinator.read(address: address())
            XCTFail("a read with no family left must fail")
        } catch let error as ThorNodeReadError {
            guard case let .httpStatus(_, code, _) = error else { return XCTFail("unexpected \(error)") }
            XCTAssertEqual(code, 503)
        }

        // Only "nothing left to offer" is replaced by the read failure. Here the failed read
        // outlives the identity cache, the second family is catching up when the pool probes
        // again, and that is what comes out.
        let catchingUp = try failoverFixture(catchingUp: ["second"], outcomes: ["first": .retryable])
        await catchingUp.client.advanceOnFailure(catchingUp.clock, seconds: 301)
        do {
            _ = try await catchingUp.coordinator.read(address: address())
            XCTFail("a read with no family left must fail")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .catchingUp)
        }
    }

    func testFailoverDoesNotLeaveFamilyOnDefinitiveAnswer() async throws {
        let fixture = try failoverFixture(outcomes: ["first": .definitive, "second": .success])

        do {
            _ = try await fixture.coordinator.read(address: address())
            XCTFail("a definitive answer must be thrown at once")
        } catch let error as ThorNodeReadError {
            guard case let .httpStatus(_, code, _) = error else { return XCTFail("unexpected \(error)") }
            XCTAssertEqual(code, 400)
        }

        let familyCalls = await fixture.client.familyCalls
        XCTAssertEqual(Set(familyCalls), ["first"])
    }

    func testFailoverCooldownKeepsNextReadOffFailedFamily() async throws {
        let fixture = try failoverFixture(outcomes: ["first": .retryable, "second": .success])

        _ = try await fixture.coordinator.read(address: address())
        await fixture.client.setOutcome(for: "first", outcome: .success)
        await fixture.client.resetCalls()

        let result = try await fixture.coordinator.read(address: address())

        XCTAssertEqual(result.familyId, "second")
        let familyCalls = await fixture.client.familyCalls
        XCTAssertEqual(Set(familyCalls), ["second"])

        // A Retry-After of an hour is capped at sixty seconds of cooldown.
        let capped = try failoverFixture(outcomes: ["first": .retryAfter(3600), "second": .success])
        _ = try await capped.coordinator.read(address: address())
        await capped.client.setOutcome(for: "first", outcome: .success)
        capped.clock.advance(seconds: 61)
        let afterCap = try await capped.coordinator.read(address: address())
        XCTAssertEqual(afterCap.familyId, "first")
    }

    private func failoverFixture(
        familyIds: [String] = ["first", "second"],
        catchingUp: Set<String> = [],
        outcomes: [String: ScriptedReadClient.Outcome]
    ) throws -> FailoverFixture {
        let configuration = try EndpointConfiguration(
            families: familyIds.map { try family(id: $0) },
            policy: EndpointPolicy(maximumBalancePageCount: 4, crossFamilyFailover: true)
        )
        let client = ScriptedReadClient(outcomes: outcomes)
        let clock = FixedEndpointClock()
        let pool = EndpointPool(
            network: .mainnet,
            configuration: configuration,
            probe: HealthyS1_04Probe(catchingUp: catchingUp),
            clock: clock
        )
        let delays = DelayRecorder()
        let coordinator = ReadOperationCoordinator(
            pool: pool,
            client: client,
            configuration: configuration,
            sleeper: { await delays.append($0) },
            endpointClock: clock
        )
        return FailoverFixture(coordinator: coordinator, client: client, delays: delays, clock: clock)
    }

    private func family(id: String) throws -> EndpointFamilyDescriptor {
        try EndpointFamilyDescriptor(
            id: id,
            cosmosRestURL: URL(string: "https://\(id).example")!,
            cometBftURL: URL(string: "https://\(id)-rpc.example")!
        )
    }

    private func address() throws -> Address {
        try Address("thor166aczv0jatlnyzz8zsczdzk9xxxgppfpu530jl", network: .mainnet)
    }
}

private final class CoordinatorCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelOperation: (@Sendable () -> Void)?

    func set(_ cancelOperation: @escaping @Sendable () -> Void) {
        lock.lock()
        self.cancelOperation = cancelOperation
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let cancelOperation = self.cancelOperation
        lock.unlock()
        cancelOperation?()
    }
}

private struct CancellingAccountReadWallClock: IAccountReadWallClock {
    let cancellation: CoordinatorCancellationBox

    var now: Date {
        cancellation.cancel()
        return Date()
    }
}

private struct FailoverFixture {
    let coordinator: ReadOperationCoordinator
    let client: ScriptedReadClient
    let delays: DelayRecorder
    let clock: FixedEndpointClock
}

// Time stands still unless a test advances it, so a family that failed stays in its
// cooldown for the whole test.
private final class FixedEndpointClock: IEndpointClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = EndpointInstant(nanoseconds: 1_000_000_000)

    var now: EndpointInstant {
        lock.withLock { instant }
    }

    func advance(seconds: TimeInterval) {
        lock.withLock { instant = instant.advanced(seconds: seconds) }
    }
}

private actor DelayRecorder {
    private(set) var values = [TimeInterval]()

    func append(_ value: TimeInterval) { values.append(value) }
}

private actor ScriptedReadClient: INodeApiProvider {
    enum Outcome: Equatable, Sendable { case success, retryable, retryAfter(Int), definitive }

    private var outcomes: [String: Outcome]
    private(set) var familyCalls = [String]()

    init(outcomes: [String: Outcome] = [:]) {
        self.outcomes = outcomes
    }

    func setOutcome(for family: String, outcome: Outcome) { outcomes[family] = outcome }

    func resetCalls() { familyCalls.removeAll() }

    private var clockAdvance: (FixedEndpointClock, TimeInterval)?

    func advanceOnFailure(_ clock: FixedEndpointClock, seconds: TimeInterval) { clockAdvance = (clock, seconds) }

    func account(address _: Address, using lease: EndpointLease, timeout _: TimeInterval?) async throws -> AccountTransport? {
        familyCalls.append(lease.family.id)
        switch outcomes[lease.family.id] {
        case .retryable:
            clockAdvance.map { $0.0.advance(seconds: $0.1) }
            throw ThorNodeReadError.httpStatus(operation: .account, code: 503, retryAfterSeconds: nil)
        case let .retryAfter(seconds):
            throw ThorNodeReadError.httpStatus(operation: .account, code: 503, retryAfterSeconds: seconds)
        case .definitive:
            throw ThorNodeReadError.httpStatus(operation: .account, code: 400, retryAfterSeconds: nil)
        default:
            return AccountTransport(accountNumber: 1, sequence: 2)
        }
    }

    func balances(address _: Address, using lease: EndpointLease, timeout _: TimeInterval?) async throws -> [BalanceTransport] {
        familyCalls.append(lease.family.id)
        if outcomes[lease.family.id] != .success, outcomes[lease.family.id] != nil {
            return []
        }
        return [BalanceTransport(denom: .rune, amountDecimal: "1")]
    }
}

private struct HealthyS1_04Probe: INodeProber {
    var catchingUp: Set<String> = []

    func probe(index: Int, family: EndpointFamilyDescriptor) async -> [IndexedProbeOutcome] {
        let cosmos = EndpointOrigin(url: family.cosmosRestURL)!
        let comet = EndpointOrigin(url: family.cometBftURL)!
        return [
            IndexedProbeOutcome(
                index: ProbeRequestIndex(familyIndex: index, familyId: family.id, role: .cosmosRest, request: .cosmosNodeInfo),
                cosmosOrigin: cosmos, cometOrigin: comet,
                result: .cosmosNodeInfo(.success(.init(chainId: "thorchain-1")))
            ),
            IndexedProbeOutcome(
                index: ProbeRequestIndex(familyIndex: index, familyId: family.id, role: .cosmosRest, request: .cosmosLatestBlock),
                cosmosOrigin: cosmos, cometOrigin: comet,
                result: .cosmosLatestBlock(.success(.init(chainId: "thorchain-1", latestHeight: 100)))
            ),
            IndexedProbeOutcome(
                index: ProbeRequestIndex(familyIndex: index, familyId: family.id, role: .cometBft, request: .cometStatus),
                cosmosOrigin: cosmos, cometOrigin: comet,
                result: .cometStatus(.success(.init(
                    chainId: "thorchain-1",
                    latestHeight: 100,
                    catchingUp: catchingUp.contains(family.id)
                )))
            ),
        ]
    }
}
