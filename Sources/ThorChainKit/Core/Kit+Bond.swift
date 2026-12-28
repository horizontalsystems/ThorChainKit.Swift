import BigInt
import Combine
import Foundation

public extension Kit {
    /// RUNE bonded to nodes, per node. Not part of `balances`: it sits in the bond module
    /// until unbonded. Always empty on networks without node bonding.
    var bonds: [Bond] { bondManager?.bonds ?? [] }

    var totalBonded: BigUInt { bondManager?.totalBonded ?? 0 }

    /// False while the nodes that list the address have never been read: an empty `bonds` is
    /// then the lack of an answer, not "nothing bonded". True on networks without bonding.
    var bondsKnown: Bool { bondManager?.bondsKnown ?? true }

    var bondsPublisher: AnyPublisher<[Bond], Never> {
        bondManager?.bondsPublisher ?? Just([]).eraseToAnyPublisher()
    }

    var bondsKnownPublisher: AnyPublisher<Bool, Never> {
        bondManager?.bondsKnownPublisher ?? Just(true).eraseToAnyPublisher()
    }

    /// Nil when the address is not a node.
    func fetchNode(address: Address) async throws -> NodeInfo? {
        guard address.network == network else { throw SendError.invalidRecipient }
        guard let nodeInfoProvider else { throw SendError.operationUnavailable }
        return try await nodeInfoProvider.fetchNode(address: address)
    }

    /// Adds `amount` of the native asset to the node's bond. Only the node's operator and the
    /// bond providers it whitelisted can bond (`NodeInfo.isBondProvider`); a bond from anyone
    /// else fails on-chain.
    func bondQuote(node: Address, amount: BigUInt) async throws -> SendQuote {
        guard amount > 0 else { throw SendError.invalidAmount }
        return try await bondDepositQuote(node: node, amount: amount, memo: BondMemo.bond(node: node), allowsZeroAmount: false)
    }

    /// Returns `amount` of the account's bond on the node; 0 returns all of it. Fails on-chain
    /// while the node is active or ready (`NodeStatus.canUnbond`).
    ///
    /// The amount travels in the memo: THORNode rejects an UNBOND that carries coins, so the
    /// quote's own amount is 0.
    func unbondQuote(node: Address, amount: BigUInt) async throws -> SendQuote {
        try await bondDepositQuote(node: node, amount: 0, memo: BondMemo.unbond(node: node, amount: amount), allowsZeroAmount: true)
    }

    private func bondDepositQuote(node: Address, amount: BigUInt, memo: String, allowsZeroAmount: Bool) async throws -> SendQuote {
        guard network.supportsBonding, let preflight else { throw SendError.operationUnavailable }
        guard node.network == network else { throw SendError.invalidRecipient }

        return try await preflight.prepareQuote(
            request: SendQuoteRequest(
                sender: address,
                recipient: nil,
                amount: .exact(amount),
                memo: memo,
                denom: network.nativeDenom,
                allowsZeroAmount: allowsZeroAmount
            )
        ).quote
    }
}
