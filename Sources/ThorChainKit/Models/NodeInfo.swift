import BigInt
import Foundation

public enum NodeStatus: String, Sendable {
    case active
    case ready
    case standby
    case whitelisted
    case disabled
    case unknown

    /// Case-insensitive; anything unrecognised is `.unknown`.
    public init(rawStatus: String?) {
        self = rawStatus.flatMap { NodeStatus(rawValue: $0.lowercased()) } ?? .unknown
    }

    /// THORNode rejects a BOND only while the node is ready to churn in.
    public var canBond: Bool { self != .ready }

    /// A bond is locked while the node secures the vaults, or is about to.
    public var canUnbond: Bool { self != .active && self != .ready }
}

public struct BondProvider: Equatable, Sendable {
    public let address: String
    public let bond: BigUInt

    public init(address: String, bond: BigUInt) {
        self.address = address
        self.bond = bond
    }
}

public struct NodeInfo: Equatable, Sendable {
    public let address: String
    public let status: NodeStatus
    public let operatorAddress: String
    public let totalBond: BigUInt
    /// The operator's share of the providers' rewards, in basis points.
    public let operatorFeeBps: Int
    public let providers: [BondProvider]
    /// What the node would be paid if the churn came now, shared out among its providers at
    /// the next one. It is the node's share of the whole reward pool, not "earned since the
    /// last churn", so no rate can be read from it.
    public let currentAward: BigUInt

    public init(address: String, status: NodeStatus, operatorAddress: String, totalBond: BigUInt, operatorFeeBps: Int, providers: [BondProvider], currentAward: BigUInt = 0) {
        self.address = address
        self.status = status
        self.operatorAddress = operatorAddress
        self.totalBond = totalBond
        self.operatorFeeBps = operatorFeeBps
        self.providers = providers
        self.currentAward = currentAward
    }

    /// Only the operator and the providers it whitelisted may bond to the node; a BOND from
    /// anyone else fails on-chain.
    public func isBondProvider(_ address: String) -> Bool {
        address == operatorAddress || providers.contains { $0.address == address }
    }

    public func bondOf(_ address: String) -> BigUInt {
        providers.first { $0.address == address }?.bond ?? 0
    }

    /// The part of `currentAward` that `address` is due at the next churn, as THORNode shares
    /// it out: the operator's fee comes off the whole award first, the rest is split by bond.
    /// An estimate until the churn happens.
    public func pendingReward(of address: String) -> BigUInt {
        let bonded = providers.reduce(BigUInt(0)) { $0 + $1.bond }
        // A node bonded before provider lists existed: its bond is the operator's alone, and
        // THORNode gives the whole award to the operator.
        guard bonded > 0 else { return address == operatorAddress ? currentAward : 0 }

        let fee = currentAward * BigUInt(operatorFeeBps) / 10000
        let share = (currentAward - fee) * bondOf(address) / bonded

        return address == operatorAddress ? share + fee : share
    }
}
