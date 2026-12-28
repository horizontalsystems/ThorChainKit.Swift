import BigInt
@testable import ThorChainKit
import XCTest

final class BondMemoTests: XCTestCase {
    private let node = "thor10czf2s89h79fsjmqqck85cdqeq536hw5ngz4lt"
    private let provider = "thor1gldel9ltf7tlmfrtuual8f05z20ds00kwpmr7a"

    func testBuildsAndReadsBackBondAndUnbond() throws {
        let address = try Address(node, network: .mainnet)

        XCTAssertEqual(BondMemo.bond(node: address), "BOND:\(node)")
        XCTAssertEqual(BondMemo.unbond(node: address, amount: 150_000_000), "UNBOND:\(node):150000000")
        XCTAssertEqual(BondMemo.unbond(node: address, amount: 0), "UNBOND:\(node):0")

        XCTAssertEqual(BondMemo.parse(BondMemo.bond(node: address)), .init(kind: .bond, nodeAddress: node, amount: nil, providerAddress: nil))
        XCTAssertEqual(BondMemo.parse(BondMemo.unbond(node: address, amount: 5)), .init(kind: .unbond, nodeAddress: node, amount: 5, providerAddress: nil))
        XCTAssertEqual(BondMemo.parse("bond:\(node)")?.kind, .bond)
    }

    func testReadsTheProviderAnOperatorNames() {
        XCTAssertEqual(BondMemo.parse("UNBOND:\(node):0:\(provider.uppercased())"), .init(kind: .unbond, nodeAddress: node, amount: 0, providerAddress: provider))
        XCTAssertEqual(BondMemo.parse("BOND:\(node):\(provider):500")?.providerAddress, provider)
        XCTAssertNil(BondMemo.parse("UNBOND:\(node):0:")?.providerAddress)
        XCTAssertNil(BondMemo.parse("BOND:\(node)::500")?.providerAddress)
    }

    func testOtherMemosAreNotBondMemos() {
        for memo in [nil, "", "hello", "BOND", "BOND:", "=:BTC.BTC:bc1q", "LEAVE:\(node)", "REBOND:\(node)"] {
            XCTAssertNil(BondMemo.parse(memo), memo ?? "nil")
        }
        XCTAssertNil(BondMemo.parse("UNBOND:\(node):-5")?.amount)
        XCTAssertNil(BondMemo.parse("UNBOND:\(node):+5")?.amount)
    }
}
