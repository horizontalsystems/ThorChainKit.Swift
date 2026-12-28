import BigInt
import Foundation

/// The account's bond on one node.
public struct Bond: Equatable, Sendable {
    public let nodeAddress: String
    public let amount: BigUInt
    public let status: NodeStatus

    public init(nodeAddress: String, amount: BigUInt, status: NodeStatus) {
        self.nodeAddress = nodeAddress
        self.amount = amount
        self.status = status
    }
}
