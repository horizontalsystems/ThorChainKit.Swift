import BigInt
@testable import ThorChainKit
import XCTest

final class BondRewardTests: XCTestCase {
    func testMainnetVector() {
        let node = node(award: 492_544_293_977, fee: 2000, bonds: [("operator", 93_071_568_320_539), ("provider", 19_138_060_453_659)])

        XCTAssertEqual(node.pendingReward(of: "provider"), 67_205_230_618)
    }

    func testOperatorShareIncludesTheFee() {
        let node = node(award: 1000, fee: 1000, bonds: [("operator", 300), ("provider", 700)])

        XCTAssertEqual(node.pendingReward(of: "provider"), 630)
        XCTAssertEqual(node.pendingReward(of: "operator"), 370)
    }

    func testWithoutProviderBondsTheOperatorGetsTheWholeAward() {
        let node = node(award: 1000, fee: 1000, bonds: [])

        XCTAssertEqual(node.pendingReward(of: "operator"), 1000)
        XCTAssertEqual(node.pendingReward(of: "provider"), 0)
    }

    func testNothingWithoutABondOrAnAward() {
        XCTAssertEqual(node(award: 1000, fee: 0, bonds: [("operator", 1), ("provider", 0)]).pendingReward(of: "provider"), 0)
        XCTAssertEqual(node(award: 0, fee: 1000, bonds: [("provider", 1)]).pendingReward(of: "provider"), 0)
    }

    private func node(award: BigUInt, fee: Int, bonds: [(String, BigUInt)]) -> NodeInfo {
        NodeInfo(
            address: "node", status: .active, operatorAddress: "operator", totalBond: 0, operatorFeeBps: fee,
            providers: bonds.map { BondProvider(address: $0.0, bond: $0.1) }, currentAward: award
        )
    }
}
