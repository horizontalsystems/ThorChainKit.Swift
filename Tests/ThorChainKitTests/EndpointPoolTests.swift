import Foundation
@testable import ThorChainKit
import XCTest

final class EndpointPoolTests: XCTestCase {
    func testLeaseSelectsGreatestCometHeightAndBreaksTiesByConfigurationOrder() async throws {
        let families = try [family("first"), family("second"), family("third")]
        let probe = CountingProbe { index, family in
            let heights: [(Int64, Int64)] = [(100, 105), (108, 110), (109, 110)]
            return healthy(index: index, family: family, heights: heights[index])
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: families),
            probe: probe,
            clock: TestEndpointClock()
        )

        let lease = try await pool.lease(excludingFamilyIds: [])

        XCTAssertEqual(lease.family.id, "second")
        XCTAssertEqual(lease.cosmosReadHeight, 108)
        XCTAssertEqual(lease.cometReferenceHeight, 110)
    }

    func testFailoverPolicySelectsConfigurationOrderAmongVerifiedFamilies() async throws {
        let families = try [family("first"), family("second"), family("third")]
        let probe = CountingProbe { index, family in
            let heights: [(Int64, Int64)] = [(100, 105), (108, 110), (109, 110)]
            return healthy(index: index, family: family, heights: heights[index])
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: families,
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: probe,
            clock: TestEndpointClock()
        )

        let lease = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(lease.family.id, "first")
        XCTAssertEqual(lease.cometReferenceHeight, 105)

        let next = try await pool.lease(excludingFamilyIds: ["first"])
        XCTAssertEqual(next.family.id, "second")
    }

    func testFailoverPolicyLeavesOutFamilyReportingHeightFarAboveTheRest() async throws {
        let families = try [family("inflated"), family("first"), family("second"), family("third")]
        let heights: [(Int64, Int64)] = [(10000, 10000), (100, 100), (101, 102), (102, 102)]
        let probe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: heights[index])
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: families,
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: probe,
            clock: TestEndpointClock()
        )

        let lease = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(lease.family.id, "first")
        XCTAssertEqual(lease.cometReferenceHeight, 100)

        // The inflated family is left out the way a lagging one is.
        do {
            _ = try await pool.freshLease(excludingFamilyIds: ["first", "second", "third"])
            XCTFail("the inflated family must not be leased")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .staleEndpoint(height: 10000, bestKnown: 102))
        }
    }

    func testMajorityHeightReferenceNeedsStrictMajorityAndPicksHighestSupportedHeight() {
        let cases: [([Int64], Int64?)] = [
            ([100, 99, 98, 90], 100),
            ([10000, 100, 100, 99], 100),
            ([10000, 10000, 100, 100], nil),
            ([100, 96, 92], 100),
            ([10000, 100], nil),
            ([100, 98], 100),
            ([100], nil),
            ([], nil),
        ]
        for (heights, expected) in cases {
            XCTAssertEqual(EndpointPool.majorityHeightReference(heights, lag: 5), expected, "\(heights)")
        }
    }

    func testFailoverPolicyDropsNobodyForHeightWithoutAStrictMajority() async throws {
        // A 2-2 split and two families with one inflated: no height has a strict majority,
        // so every family stays a candidate and the configuration order alone decides.
        let scenarios: [([String], [Int64], [String])] = [
            (["first", "inflated", "second", "inflated-too"], [100, 10000, 100, 10000], ["first", "inflated", "second", "inflated-too"]),
            (["honest", "inflated"], [100, 10000], ["honest", "inflated"]),
            (["inflated", "honest"], [10000, 100], ["inflated", "honest"]),
        ]
        for (ids, heights, expectedOrder) in scenarios {
            let pool = try failoverPool(ids: ids, cometHeights: heights)
            var excluded = Set<String>()
            for expected in expectedOrder {
                let lease = try await pool.lease(excludingFamilyIds: excluded)
                XCTAssertEqual(lease.family.id, expected, "\(ids)")
                excluded.insert(expected)
            }
        }
    }

    func testFailoverPolicyKeepsOnlyFamiliesWithinLagBelowMajorityReference() async throws {
        let pool = try failoverPool(ids: ["first", "second", "third"], cometHeights: [100, 96, 92])

        let lease = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(lease.family.id, "first")
        let second = try await pool.lease(excludingFamilyIds: ["first"])
        XCTAssertEqual(second.family.id, "second")
        do {
            _ = try await pool.freshLease(excludingFamilyIds: ["first", "second"])
            XCTFail("a family more than the lag below the reference must not be leased")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .staleEndpoint(height: 92, bestKnown: 100))
        }
    }

    func testFailoverPolicyKeepsConfigurationOrderWhenHeightsAreWithinLag() async throws {
        let families = try [family("first"), family("second"), family("third"), family("fourth")]
        let heights: [(Int64, Int64)] = [(100, 100), (103, 103), (104, 105), (102, 102)]
        let probe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: heights[index])
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: families,
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: probe,
            clock: TestEndpointClock()
        )

        for (excluded, expected) in [([String](), "first"), (["first"], "second"), (["first", "second"], "third"), (["first", "second", "third"], "fourth")] {
            let lease = try await pool.lease(excludingFamilyIds: Set(excluded))
            XCTAssertEqual(lease.family.id, expected)
        }
    }

    func testDefaultPolicyStillSelectsHighestFamilyWhenOneReportsHeightFarAboveTheRest() async throws {
        let families = try [family("inflated"), family("first"), family("second"), family("third")]
        let heights: [(Int64, Int64)] = [(10000, 10000), (100, 100), (101, 102), (102, 102)]
        let probe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: heights[index])
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: families),
            probe: probe,
            clock: TestEndpointClock()
        )

        let lease = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(lease.family.id, "inflated")
        XCTAssertEqual(lease.cometReferenceHeight, 10000)

        do {
            _ = try await pool.freshLease(excludingFamilyIds: ["inflated"])
            XCTFail("the families below the highest must stay out as stale")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .staleEndpoint(height: 100, bestKnown: 10000))
        }
    }

    func testFailoverPolicyDropsFamilyFailingIdentityAndLocksOnlyWhenNoneIsLeft() async throws {
        let families = try [family("foreign"), family("healthy"), family("other")]
        let foreignProbe = CountingProbe { index, family in
            if family.id == "foreign" {
                return outcomes(
                    index: index,
                    family: family,
                    node: .success(.init(chainId: "foreign-secret-chain")),
                    block: .success(.init(chainId: "foreign-secret-chain", latestHeight: 100)),
                    comet: .success(.init(chainId: "foreign-secret-chain", latestHeight: 100, catchingUp: false))
                )
            }
            return healthy(index: index, family: family, heights: (100, 100))
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: families,
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: foreignProbe,
            clock: TestEndpointClock()
        )

        let lease = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(lease.family.id, "healthy")
        XCTAssertEqual(lease.verifiedChainId, "thorchain-1")
        let sibling = try await pool.lease(excludingFamilyIds: ["healthy"])
        XCTAssertEqual(sibling.family.id, "other")
        let refreshed = try await pool.freshLease(excludingFamilyIds: [])
        XCTAssertEqual(refreshed.family.id, "healthy")
        let onlyForeign = await leaseError(pool, excluding: ["healthy", "other"])
        XCTAssertEqual(onlyForeign, .noEligibleFamily)
        do {
            _ = try await pool.freshLease(familyID: "foreign")
            XCTFail("a family that failed identity must never be leased")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .noEligibleFamily)
        }

        let allForeign = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: [family("foreign"), family("foreign-too")],
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: CountingProbe { index, family in
                outcomes(
                    index: index,
                    family: family,
                    node: .success(.init(chainId: "foreign-secret-chain")),
                    block: .success(.init(chainId: "foreign-secret-chain", latestHeight: 100)),
                    comet: .success(.init(chainId: "foreign-secret-chain", latestHeight: 100, catchingUp: false))
                )
            },
            clock: TestEndpointClock()
        )
        let expected = ProviderError.identityFailure(
            expected: "thorchain-1",
            familyId: "foreign",
            role: .cosmosRest,
            request: .cosmosNodeInfo,
            code: .foreign
        )
        let firstError = await leaseError(allForeign)
        XCTAssertEqual(firstError, expected)
        let secondError = await leaseError(allForeign)
        XCTAssertEqual(secondError, expected)

        // With one family out for identity and the other in a brief outage, the outage is
        // the reason reported, not the identity failure, and the pool is not locked.
        let foreignAndDown = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: [family("foreign"), family("down")],
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: CountingProbe { index, family in
                let chainId = family.id == "foreign" ? "foreign-secret-chain" : "thorchain-1"
                if family.id == "down" {
                    return outcomes(
                        index: index,
                        family: family,
                        node: .failure(.transport(kind: .connection)),
                        block: .failure(.transport(kind: .connection)),
                        comet: .failure(.transport(kind: .connection))
                    )
                }
                return outcomes(
                    index: index,
                    family: family,
                    node: .success(.init(chainId: chainId)),
                    block: .success(.init(chainId: chainId, latestHeight: 100)),
                    comet: .success(.init(chainId: chainId, latestHeight: 100, catchingUp: false))
                )
            },
            clock: TestEndpointClock()
        )
        let outageError = await leaseError(foreignAndDown)
        XCTAssertEqual(outageError, .temporarilyUnavailable)
        let laterOutageError = await leaseError(foreignAndDown)
        XCTAssertEqual(laterOutageError, .temporarilyUnavailable)
    }

    func testFailoverPolicyStopsProbingFamilyThatFailedIdentityButStillCountsIt() async throws {
        let turnsForeign = LockedFlag()
        let probe = CountingProbe { index, family in
            let foreign = family.id == "foreign" || turnsForeign.value
            let chainId = foreign ? "foreign-secret-chain" : "thorchain-1"
            return outcomes(
                index: index,
                family: family,
                node: .success(.init(chainId: chainId)),
                block: .success(.init(chainId: chainId, latestHeight: 100)),
                comet: .success(.init(chainId: chainId, latestHeight: 100, catchingUp: false))
            )
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: [family("foreign"), family("healthy")],
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: probe,
            clock: TestEndpointClock()
        )

        let lease = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(lease.family.id, "healthy")
        let refreshed = try await pool.freshLease(excludingFamilyIds: [])
        XCTAssertEqual(refreshed.family.id, "healthy")
        let afterRefresh = await probe.countsByFamily
        XCTAssertEqual(afterRefresh, ["foreign": 1, "healthy": 2])

        // The unprobed family still counts as failed: once the last one fails identity too,
        // the pool locks with the identity error of the first family in configuration order.
        turnsForeign.set()
        _ = try? await pool.freshLease(excludingFamilyIds: [])
        let locked = await leaseError(pool)
        XCTAssertEqual(locked, .identityFailure(
            expected: "thorchain-1",
            familyId: "foreign",
            role: .cosmosRest,
            request: .cosmosNodeInfo,
            code: .foreign
        ))
        let final = await probe.countsByFamily
        XCTAssertEqual(final, ["foreign": 1, "healthy": 3])
    }

    func testCosmosAndCometRoleHeightSkewIsAcceptedInBothDirections() async throws {
        for heights: (Int64, Int64) in [(100, 101), (101, 100)] {
            let family = try family("skew-\(heights.0)-\(heights.1)")
            let pool = try EndpointPool(
                network: .mainnet,
                configuration: EndpointConfiguration(families: [family]),
                probe: CountingProbe { index, family in healthy(index: index, family: family, heights: heights) },
                clock: TestEndpointClock()
            )
            let lease = try await pool.lease(excludingFamilyIds: [])
            XCTAssertEqual(lease.commonReadHeight, min(heights.0, heights.1))
        }
    }

    func testExactFamilyRefreshBypassesCacheAndNeverFallsBackToAnotherFamily() async throws {
        let first = try family("first-refresh")
        let second = try family("second-refresh")
        let refreshProbe = FamilyRefreshProbe()
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [first, second]),
            probe: refreshProbe,
            clock: TestEndpointClock()
        )
        _ = try await pool.lease(excludingFamilyIds: [])
        let refreshed = try await pool.freshLease(familyID: first.id)
        XCTAssertEqual(refreshed.family.id, first.id)
        let probedFamilies = await refreshProbe.familyIDs
        XCTAssertEqual(probedFamilies.count, 4)
        XCTAssertEqual(probedFamilies.filter { $0 == first.id }.count, 2)
        XCTAssertEqual(probedFamilies.filter { $0 == second.id }.count, 2)

        let targetOnly = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [first, second]),
            probe: CountingProbe { index, family in
                index == 0
                    ? outcomes(index: index, family: family, node: .failure(.transport(kind: .connection)), block: .failure(.transport(kind: .connection)), comet: .failure(.transport(kind: .connection)))
                    : healthy(index: index, family: family, heights: (110, 110))
            },
            clock: TestEndpointClock()
        )
        do {
            _ = try await targetOnly.freshLease(familyID: first.id)
            XCTFail("exact-family refresh must not fall back")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .temporarilyUnavailable)
        }
    }

    func testTransientEmptyProbeIsNotCachedBeforeImmediateRecovery() async throws {
        let family = try family("primary")
        let probe = TransientThenHealthyProbe()
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family]),
            probe: probe,
            clock: TestEndpointClock()
        )

        let firstError = await leaseError(pool)
        XCTAssertEqual(firstError, .temporarilyUnavailable)
        let lease = try await pool.lease(excludingFamilyIds: [])

        XCTAssertEqual(lease.family.id, "primary")
        let probeCount = await probe.count
        XCTAssertEqual(probeCount, 2)
    }

    func testForeignObservationLocksPoolEvenWhenSiblingIsHealthyAndAnotherRequestFails() async throws {
        let families = try [family("foreign"), family("healthy")]
        let probe = CountingProbe { index, family in
            if index == 1 {
                return healthy(index: index, family: family, heights: (100, 100))
            }
            return outcomes(
                index: index,
                family: family,
                node: .success(.init(chainId: "foreign-secret-chain")),
                block: .failure(.transport(kind: .timeout)),
                comet: .success(.init(chainId: "thorchain-1", latestHeight: 100, catchingUp: false))
            )
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: families),
            probe: probe,
            clock: TestEndpointClock()
        )

        let firstError = await leaseError(pool)
        let secondError = await leaseError(pool)

        guard case let .identityFailure(expected, familyId, role, request, code) = firstError else {
            return XCTFail("expected identity failure, got \(String(describing: firstError))")
        }
        XCTAssertEqual(expected, "thorchain-1")
        XCTAssertEqual(familyId, "foreign")
        XCTAssertEqual(role, .cosmosRest)
        XCTAssertEqual(request, .cosmosNodeInfo)
        XCTAssertEqual(code, .mixed)
        XCTAssertEqual(secondError, firstError)
        let probeCount = await probe.count
        XCTAssertEqual(probeCount, 2)
    }

    func testMixedIdentityTakesPrecedenceOverEarlierForeignFamily() async throws {
        let configurations = try [
            [family("foreign"), family("mixed")],
            [family("mixed"), family("foreign")],
        ]

        for families in configurations {
            let probe = CountingProbe { index, family in
                if family.id == "foreign" {
                    return outcomes(
                        index: index,
                        family: family,
                        node: .success(.init(chainId: "foreign-secret-chain")),
                        block: .success(.init(chainId: "foreign-secret-chain", latestHeight: 100)),
                        comet: .success(.init(chainId: "foreign-secret-chain", latestHeight: 100, catchingUp: false))
                    )
                }
                return outcomes(
                    index: index,
                    family: family,
                    node: .success(.init(chainId: "foreign-secret-chain")),
                    block: .success(.init(chainId: "thorchain-1", latestHeight: 100)),
                    comet: .success(.init(chainId: "thorchain-1", latestHeight: 100, catchingUp: false))
                )
            }
            let pool = try EndpointPool(
                network: .mainnet,
                configuration: EndpointConfiguration(families: families),
                probe: probe,
                clock: TestEndpointClock()
            )

            let firstError = await leaseError(pool)
            XCTAssertEqual(
                firstError,
                .identityFailure(
                    expected: "thorchain-1",
                    familyId: "mixed",
                    role: .cosmosRest,
                    request: .cosmosNodeInfo,
                    code: .mixed
                )
            )
            let lockedError = await leaseError(pool)
            XCTAssertEqual(lockedError, firstError)
        }
    }

    func testCatchingUpFamilyFallsBackAndReturnsDistinctErrorWhenAlone() async throws {
        let stale = try family("stale")
        let healthyFamily = try family("healthy")
        let probe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: (100, 100), catchingUp: family.id == "stale")
        }

        let fallbackPool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [stale, healthyFamily]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let fallbackLease = try await fallbackPool.lease(excludingFamilyIds: [])
        XCTAssertEqual(fallbackLease.family.id, "healthy")

        let stalePool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [stale]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let staleError = await leaseError(stalePool)
        XCTAssertEqual(staleError, .catchingUp)
    }

    func testConcurrentWaitersShareProbeAndCancellingOneDoesNotCancelOther() async throws {
        let family = try family("shared")
        let probe = BlockingProbe()
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let first = Task { try await pool.lease(excludingFamilyIds: []) }
        await probe.waitUntilStarted()
        let second = Task { try await pool.lease(excludingFamilyIds: []) }
        await pool.waiterCountForTesting(2)

        first.cancel()
        do {
            _ = try await first.value
            XCTFail("cancelled waiter received a lease")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected cancellation error: \(error)")
        }

        await probe.release()
        let secondLease = try await second.value
        XCTAssertEqual(secondLease.family.id, "shared")
        let probeCount = await probe.count
        XCTAssertEqual(probeCount, 1)
    }

    func testResetInvalidatesOldLeaseAndTimedHealthUsesMonotonicClock() async throws {
        let clock = TestEndpointClock()
        let family = try family("primary")
        let probe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: (100, 100))
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family]),
            probe: probe,
            clock: clock
        )
        let oldLease = try await pool.lease(excludingFamilyIds: [])

        await pool.reset()
        let acceptedOldFailure = await pool.recordFailure(
            for: oldLease,
            failure: .transport(retryNotBefore: clock.now.advanced(seconds: 20))
        )
        XCTAssertFalse(acceptedOldFailure)

        let currentLease = try await pool.lease(excludingFamilyIds: [])
        let acceptedCurrentFailure = await pool.recordFailure(
            for: currentLease,
            failure: .retryableStatus(code: 429, retryNotBefore: clock.now.advanced(seconds: 10))
        )
        XCTAssertTrue(acceptedCurrentFailure)
        let unavailableError = await leaseError(pool)
        XCTAssertEqual(unavailableError, .temporarilyUnavailable)

        clock.advance(seconds: 10)
        let recoveredLease = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(recoveredLease.family.id, "primary")
    }

    func testMalformedOutcomeSetIsInvalidButCannotMaskForeignIdentity() async throws {
        let family = try family("malformed")
        let probe = CountingProbe { index, family in
            var values = healthy(index: index, family: family, heights: (100, 100))
            values.append(values[0])
            return values
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family]),
            probe: probe,
            clock: TestEndpointClock()
        )

        let malformedError = await leaseError(pool)
        XCTAssertEqual(
            malformedError,
            .invalidResponse(familyId: "malformed", role: .cosmosRest, field: .httpEnvelope)
        )
    }

    func testFreshCometWithStaleCosmosFallsBackAndReportsStaleWhenAlone() async throws {
        let stale = try family("stale")
        let healthyFamily = try family("healthy")
        let probe = CountingProbe { index, family in
            healthy(
                index: index,
                family: family,
                heights: family.id == "stale" ? (80, 100) : (100, 102)
            )
        }
        let fallbackPool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [stale, healthyFamily]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let fallbackLease = try await fallbackPool.lease(excludingFamilyIds: [])
        XCTAssertEqual(fallbackLease.family.id, "healthy")

        let stalePool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [stale]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let staleError = await leaseError(stalePool)
        XCTAssertEqual(staleError, .staleEndpoint(height: 80, bestKnown: 100))
    }

    func testPreCancelledLeaseDoesNotStartProbe() async throws {
        let probe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: (100, 100))
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family("primary")]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let task = Task { try await pool.lease(excludingFamilyIds: []) }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("pre-cancelled lease succeeded")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected cancellation error: \(error)")
        }
        let probeCount = await probe.count
        XCTAssertEqual(probeCount, 0)
    }

    func testCancellingAllWaitersInstallsNoResult() async throws {
        let probe = SequencedBlockingProbe()
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family("primary")]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let first = Task { try await pool.lease(excludingFamilyIds: []) }
        await probe.waitForCount(1)
        first.cancel()
        do {
            _ = try await first.value
            XCTFail("cancelled lease succeeded")
        } catch is CancellationError {}
        await probe.release(1)

        let second = Task { try await pool.lease(excludingFamilyIds: []) }
        await probe.waitForCount(2)
        await probe.release(2)
        let secondLease = try await second.value
        let finalProbeCount = await probe.count
        XCTAssertEqual(secondLease.family.id, "primary")
        XCTAssertEqual(finalProbeCount, 2)
    }

    func testResetDuringProbeRejectsStaleCompletion() async throws {
        let probe = SequencedBlockingProbe()
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family("primary")]),
            probe: probe,
            clock: TestEndpointClock()
        )
        let stale = Task { try await pool.lease(excludingFamilyIds: []) }
        await probe.waitForCount(1)
        await pool.reset()
        do {
            _ = try await stale.value
            XCTFail("reset waiter succeeded")
        } catch is CancellationError {}
        await probe.release(1)

        let current = Task { try await pool.lease(excludingFamilyIds: []) }
        await probe.waitForCount(2)
        await probe.release(2)
        let lease = try await current.value
        XCTAssertEqual(lease.poolGeneration, 1)
        let probeCount = await probe.count
        XCTAssertEqual(probeCount, 2)
    }

    func testTTLExpiryCoalescesOneRevalidation() async throws {
        let clock = TestEndpointClock()
        let probe = SequencedBlockingProbe()
        let policy = try EndpointPolicy(identityRevalidationInterval: 5)
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [family("primary")], policy: policy),
            probe: probe,
            clock: clock
        )
        let initial = Task { try await pool.lease(excludingFamilyIds: []) }
        await probe.waitForCount(1)
        await probe.release(1)
        _ = try await initial.value

        clock.advance(seconds: 5)
        let first = Task { try await pool.lease(excludingFamilyIds: []) }
        let second = Task { try await pool.lease(excludingFamilyIds: []) }
        await pool.waiterCountForTesting(2)
        await probe.waitForCount(2)
        await probe.release(2)
        _ = try await (first.value, second.value)
        let probeCount = await probe.count
        XCTAssertEqual(probeCount, 2)
    }

    func testCooldownExtensionSelectsSiblingUntilLatestDeadline() async throws {
        let clock = TestEndpointClock()
        let families = try [family("primary"), family("sibling")]
        let probe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: index == 0 ? (105, 105) : (103, 103))
        }
        let pool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: families),
            probe: probe,
            clock: clock
        )
        let primary = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(primary.family.id, "primary")
        let acceptedLongCooldown = await pool.recordFailure(
            for: primary,
            failure: .transport(retryNotBefore: clock.now.advanced(seconds: 20))
        )
        let acceptedShortCooldown = await pool.recordFailure(
            for: primary,
            failure: .transport(retryNotBefore: clock.now.advanced(seconds: 10))
        )
        XCTAssertTrue(acceptedLongCooldown)
        XCTAssertTrue(acceptedShortCooldown)
        let firstSibling = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(firstSibling.family.id, "sibling")
        clock.advance(seconds: 19)
        let secondSibling = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(secondSibling.family.id, "sibling")
        clock.advance(seconds: 1)
        let recovered = try await pool.lease(excludingFamilyIds: [])
        XCTAssertEqual(recovered.family.id, "primary")
    }

    func testFixedFallbackPrecedenceAndExclusion() async throws {
        let first = try family("first")
        let second = try family("second")
        let catchingAndInvalid = CountingProbe { index, family in
            index == 0
                ? healthy(index: index, family: family, heights: (100, 100), catchingUp: true)
                : outcomes(
                    index: index,
                    family: family,
                    node: .failure(.invalidResponse(field: .nodeInfoNetwork)),
                    block: .failure(.transport(kind: .timeout)),
                    comet: .failure(.transport(kind: .connection))
                )
        }
        let failurePool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [first, second]),
            probe: catchingAndInvalid,
            clock: TestEndpointClock()
        )
        let precedenceError = await leaseError(failurePool)
        XCTAssertEqual(
            precedenceError,
            .invalidResponse(familyId: "second", role: .cosmosRest, field: .nodeInfoNetwork)
        )

        let healthyProbe = CountingProbe { index, family in
            healthy(index: index, family: family, heights: (100, 100))
        }
        let exclusionPool = try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(families: [first]),
            probe: healthyProbe,
            clock: TestEndpointClock()
        )
        let exclusionError = await leaseError(exclusionPool, excluding: ["first"])
        XCTAssertEqual(exclusionError, .noEligibleFamily)
    }

    func testHTTPFailuresFollowTerminalAndRetryableMatrix() async throws {
        let first = try family("first")
        for status in [400, 401, 403, 404] {
            let probe = CountingProbe { index, family in
                outcomes(
                    index: index,
                    family: family,
                    node: .failure(.httpStatus(code: status, retryAfterSeconds: nil)),
                    block: .failure(.transport(kind: .timeout)),
                    comet: .failure(.transport(kind: .connection))
                )
            }
            let pool = try EndpointPool(
                network: .mainnet,
                configuration: EndpointConfiguration(families: [first]),
                probe: probe,
                clock: TestEndpointClock()
            )

            let error = await leaseError(pool)
            XCTAssertEqual(
                error,
                .invalidResponse(familyId: "first", role: .cosmosRest, field: .httpEnvelope)
            )
        }
        for status in [408, 429, 502, 503, 504] {
            let probe = CountingProbe { index, family in
                outcomes(
                    index: index,
                    family: family,
                    node: .failure(.httpStatus(code: status, retryAfterSeconds: nil)),
                    block: .failure(.transport(kind: .timeout)),
                    comet: .failure(.transport(kind: .connection))
                )
            }
            let pool = try EndpointPool(
                network: .mainnet,
                configuration: EndpointConfiguration(families: [first]),
                probe: probe,
                clock: TestEndpointClock()
            )

            let error = await leaseError(pool)
            XCTAssertEqual(error, .temporarilyUnavailable)
        }
    }

    func testExtremeNonpositiveHeightsFailClosedWithoutOverflow() async throws {
        let first = try family("first")
        for heights in [(Int64.min, Int64.max), (Int64.max, Int64.min)] {
            let probe = CountingProbe { index, family in
                healthy(index: index, family: family, heights: heights)
            }
            let pool = try EndpointPool(
                network: .mainnet,
                configuration: EndpointConfiguration(families: [first]),
                probe: probe,
                clock: TestEndpointClock()
            )

            let error = await leaseError(pool)
            XCTAssertEqual(error, .staleEndpoint(height: heights.0, bestKnown: heights.1))
        }
    }

    private func leaseError(
        _ pool: EndpointPool,
        excluding: Set<String> = []
    ) async -> ProviderError? {
        do {
            _ = try await pool.lease(excludingFamilyIds: excluding)
            XCTFail("lease unexpectedly succeeded")
            return nil
        } catch let error as ProviderError {
            return error
        } catch {
            XCTFail("unexpected error: \(error)")
            return nil
        }
    }

    private func failoverPool(ids: [String], cometHeights: [Int64]) throws -> EndpointPool {
        let families = try ids.map { try family($0) }
        return try EndpointPool(
            network: .mainnet,
            configuration: EndpointConfiguration(
                families: families,
                policy: EndpointPolicy(crossFamilyFailover: true)
            ),
            probe: CountingProbe { index, family in
                healthy(index: index, family: family, heights: (cometHeights[index], cometHeights[index]))
            },
            clock: TestEndpointClock()
        )
    }

    private func family(_ id: String) throws -> EndpointFamilyDescriptor {
        try EndpointFamilyDescriptor(
            id: id,
            cosmosRestURL: URL(string: "https://\(id).cosmos.example")!,
            cometBftURL: URL(string: "https://\(id).comet.example")!
        )
    }
}

private actor CountingProbe: INodeProber {
    private let handler: @Sendable (Int, EndpointFamilyDescriptor) -> [IndexedProbeOutcome]
    private(set) var count = 0
    private(set) var countsByFamily = [String: Int]()

    init(handler: @escaping @Sendable (Int, EndpointFamilyDescriptor) -> [IndexedProbeOutcome]) {
        self.handler = handler
    }

    func probe(index: Int, family: EndpointFamilyDescriptor) async -> [IndexedProbeOutcome] {
        count += 1
        countsByFamily[family.id, default: 0] += 1
        return handler(index, family)
    }
}

private actor FamilyRefreshProbe: INodeProber {
    private(set) var familyIDs = [String]()

    func probe(index: Int, family: EndpointFamilyDescriptor) async -> [IndexedProbeOutcome] {
        familyIDs.append(family.id)
        let priorProbe = familyIDs.dropLast().contains(family.id)
        let height: Int64 = family.id == "first-refresh" && priorProbe ? 120 : index == 0 ? 100 : 110
        return healthy(index: index, family: family, heights: (height, height))
    }
}

private actor TransientThenHealthyProbe: INodeProber {
    private(set) var count = 0

    func probe(index: Int, family: EndpointFamilyDescriptor) async -> [IndexedProbeOutcome] {
        count += 1
        guard count > 1 else {
            return outcomes(
                index: index,
                family: family,
                node: .failure(.transport(kind: .connection)),
                block: .failure(.transport(kind: .connection)),
                comet: .failure(.transport(kind: .connection))
            )
        }
        return healthy(index: index, family: family, heights: (100, 100))
    }
}

private actor BlockingProbe: INodeProber {
    private(set) var count = 0
    private var started = false
    private var startWaiters = [CheckedContinuation<Void, Never>]()
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func probe(index: Int, family: EndpointFamilyDescriptor) async -> [IndexedProbeOutcome] {
        count += 1
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        await withCheckedContinuation { releaseContinuation = $0 }
        return healthy(index: index, family: family, heights: (100, 100))
    }
}

private actor SequencedBlockingProbe: INodeProber {
    private(set) var count = 0
    private var countWaiters = [(Int, CheckedContinuation<Void, Never>)]()
    private var releases = [Int: CheckedContinuation<Void, Never>]()
    private var released = Set<Int>()

    func waitForCount(_ expected: Int) async {
        if count >= expected { return }
        await withCheckedContinuation { countWaiters.append((expected, $0)) }
    }

    func release(_ call: Int) {
        if let continuation = releases.removeValue(forKey: call) {
            continuation.resume()
        } else {
            released.insert(call)
        }
    }

    func probe(index: Int, family: EndpointFamilyDescriptor) async -> [IndexedProbeOutcome] {
        count += 1
        let call = count
        let ready = countWaiters.filter { count >= $0.0 }
        countWaiters.removeAll { count >= $0.0 }
        ready.forEach { $0.1.resume() }
        if released.remove(call) == nil {
            await withCheckedContinuation { releases[call] = $0 }
        }
        return healthy(index: index, family: family, heights: (100, 100))
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.withLock { flag }
    }

    func set() {
        lock.withLock { flag = true }
    }
}

private final class TestEndpointClock: IEndpointClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = EndpointInstant(nanoseconds: 0)

    var now: EndpointInstant {
        lock.withLock { instant }
    }

    func advance(seconds: Int64) {
        lock.withLock { instant = instant.advanced(seconds: TimeInterval(seconds)) }
    }
}

private func healthy(
    index: Int,
    family: EndpointFamilyDescriptor,
    heights: (Int64, Int64),
    catchingUp: Bool = false
) -> [IndexedProbeOutcome] {
    outcomes(
        index: index,
        family: family,
        node: .success(.init(chainId: "thorchain-1")),
        block: .success(.init(chainId: "thorchain-1", latestHeight: heights.0)),
        comet: .success(.init(chainId: "thorchain-1", latestHeight: heights.1, catchingUp: catchingUp))
    )
}

private func outcomes(
    index: Int,
    family: EndpointFamilyDescriptor,
    node: Result<CosmosNodeInfoObservation, RoleProbeFailure>,
    block: Result<CosmosLatestBlockObservation, RoleProbeFailure>,
    comet: Result<CometObservation, RoleProbeFailure>
) -> [IndexedProbeOutcome] {
    let cosmosOrigin = EndpointOrigin(url: family.cosmosRestURL)!
    let cometOrigin = EndpointOrigin(url: family.cometBftURL)!
    return [
        IndexedProbeOutcome(
            index: .init(familyIndex: index, familyId: family.id, role: .cosmosRest, request: .cosmosNodeInfo),
            cosmosOrigin: cosmosOrigin,
            cometOrigin: cometOrigin,
            result: .cosmosNodeInfo(node)
        ),
        IndexedProbeOutcome(
            index: .init(familyIndex: index, familyId: family.id, role: .cosmosRest, request: .cosmosLatestBlock),
            cosmosOrigin: cosmosOrigin,
            cometOrigin: cometOrigin,
            result: .cosmosLatestBlock(block)
        ),
        IndexedProbeOutcome(
            index: .init(familyIndex: index, familyId: family.id, role: .cometBft, request: .cometStatus),
            cosmosOrigin: cosmosOrigin,
            cometOrigin: cometOrigin,
            result: .cometStatus(comet)
        ),
    ]
}
