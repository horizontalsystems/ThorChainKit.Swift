import BigInt
@testable import ThorChainKit
import XCTest

final class NodeInfoParsingTests: XCTestCase {
    private let node = BondFixture.nodeA
    private let wallet = BondFixture.wallet

    func testReadsAnActiveNode() throws {
        let info = try XCTUnwrap(NodeInfoClient.parse(payload(), expectedAddress: node))

        XCTAssertEqual(info.status, .active)
        XCTAssertEqual(info.operatorAddress, BondFixture.operatorAddress)
        XCTAssertEqual(info.totalBond, 70_558_815_523_299)
        XCTAssertEqual(info.operatorFeeBps, 2000)
        XCTAssertEqual(info.currentAward, 492_544_293_977)
        XCTAssertEqual(info.bondOf(wallet), 59_573_523)
        XCTAssertTrue(info.isBondProvider(wallet))
        XCTAssertTrue(info.isBondProvider(BondFixture.operatorAddress))
        XCTAssertFalse(info.isBondProvider(BondFixture.nodeB))
    }

    func testStatusRules() {
        XCTAssertEqual(NodeStatus(rawStatus: "Standby"), .standby)
        XCTAssertEqual(NodeStatus(rawStatus: "something new"), .unknown)
        XCTAssertTrue(NodeStatus.active.canBond)
        XCTAssertFalse(NodeStatus.active.canUnbond)
        XCTAssertFalse(NodeStatus.ready.canBond)
        XCTAssertFalse(NodeStatus.ready.canUnbond)
        XCTAssertTrue(NodeStatus.standby.canBond)
        XCTAssertTrue(NodeStatus.standby.canUnbond)
    }

    func testUnknownStatusMeansNotANode() throws {
        let data = Data(#"{"node_address":"\#(node)","status":"Unknown","node_operator_address":"","total_bond":"0","bond_providers":{"node_operator_fee":"0","providers":null}}"#.utf8)
        XCTAssertNil(try NodeInfoClient.parse(data, expectedAddress: node))
    }

    func testNullProvidersAndAMissingAwardAreEmpty() throws {
        let data = Data(#"{"node_address":"\#(node)","status":"Whitelisted","node_operator_address":"\#(wallet)","total_bond":"0","bond_providers":{"node_operator_fee":"0","providers":null}}"#.utf8)
        let info = try XCTUnwrap(NodeInfoClient.parse(data, expectedAddress: node))

        XCTAssertTrue(info.providers.isEmpty)
        XCTAssertEqual(info.currentAward, 0)
    }

    func testMalformedAnswersThrow() {
        XCTAssertThrowsError(try NodeInfoClient.parse(payload(), expectedAddress: BondFixture.nodeB))
        for data in [payload(fee: "abc"), payload(fee: "10001"), payload(fee: "-1"), payload(bond: "-5"), payload(provider: ""), payload(award: "x")] {
            XCTAssertThrowsError(try NodeInfoClient.parse(data, expectedAddress: node))
        }
        XCTAssertThrowsError(try NodeInfoClient.parse(Data("{}".utf8), expectedAddress: node))
    }

    private func payload(fee: String = "2000", bond: String = "59573523", provider: String = BondFixture.wallet, award: String = "492544293977") -> Data {
        Data(#"{"node_address":"\#(node)","status":"Active","node_operator_address":"\#(BondFixture.operatorAddress)","total_bond":"70558815523299","bond_providers":{"node_operator_fee":"\#(fee)","providers":[{"bond_address":"\#(BondFixture.operatorAddress)","bond":"293064120"},{"bond_address":"\#(provider)","bond":"\#(bond)"}]},"current_award":"\#(award)"}"#.utf8)
    }
}
