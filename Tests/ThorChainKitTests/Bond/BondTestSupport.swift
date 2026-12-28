import BigInt
import Foundation
@testable import ThorChainKit

enum BondFixture {
    static let wallet = "thor1gldel9ltf7tlmfrtuual8f05z20ds00kwpmr7a"
    static let operatorAddress = "thor1tfm4q8u57qzsznpvh02s8j483aga63cl02k6jt"
    static let nodeA = "thor10czf2s89h79fsjmqqck85cdqeq536hw5ngz4lt"
    static let nodeB = "thor1wd59r6pn0fdaxpu2vcgjypfzr9qh34rhml07ns"

    static func node(_ address: String, _ status: NodeStatus, walletBond: BigUInt?) -> NodeInfo {
        NodeInfo(
            address: address,
            status: status,
            operatorAddress: operatorAddress,
            totalBond: 70_558_815_523_299,
            operatorFeeBps: 2000,
            providers: [BondProvider(address: operatorAddress, bond: 293_064_120)] + (walletBond.map { [BondProvider(address: wallet, bond: $0)] } ?? [])
        )
    }
}
