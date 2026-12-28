import BigInt
import Foundation

/// MsgDeposit memos of the node bond module: `BOND:<node>[:<provider>[:<fee>]]` and
/// `UNBOND:<node>:<amount>[:<provider>]`.
public enum BondMemo {
    public enum Kind: Sendable {
        case bond
        case unbond
    }

    public struct Parsed: Equatable, Sendable {
        public let kind: Kind
        public let nodeAddress: String
        /// UNBOND only: the requested amount in base units, 0 meaning everything.
        public let amount: BigUInt?
        /// The bond provider the memo names, when it names one. An operator names a provider
        /// to whitelist it (BOND) or to return that provider's bond to it (UNBOND); without
        /// one the sender acts on its own bond.
        public let providerAddress: String?
    }

    public static func bond(node: Address) -> String {
        "BOND:\(node.raw)"
    }

    /// `amount` is in base units; 0 (or more than the provider's bond) unbonds everything.
    public static func unbond(node: Address, amount: BigUInt) -> String {
        "UNBOND:\(node.raw):\(amount)"
    }

    /// Nil for any memo that is not a bond or an unbond.
    public static func parse(_ memo: String?) -> Parsed? {
        guard let memo else { return nil }

        let parts = memo.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard let nodeAddress = field(parts, 1) else { return nil }

        // THORNode matches the memo function case-insensitively.
        switch parts[0].uppercased() {
        case "BOND":
            return Parsed(kind: .bond, nodeAddress: nodeAddress, amount: nil, providerAddress: provider(parts, 2))
        case "UNBOND":
            return Parsed(kind: .unbond, nodeAddress: nodeAddress, amount: field(parts, 2).flatMap(BigUInt.init(canonicalDecimal:)), providerAddress: provider(parts, 3))
        default:
            return nil
        }
    }

    // Lower case, as the chain writes an address: THORNode reads the field in either case.
    private static func provider(_ parts: [String], _ index: Int) -> String? {
        field(parts, index)?.lowercased()
    }

    private static func field(_ parts: [String], _ index: Int) -> String? {
        guard parts.indices.contains(index), !parts[index].isEmpty else { return nil }
        return parts[index]
    }
}

extension BigUInt {
    /// Digits only: `BigUInt.init(_:)` alone also accepts a sign.
    init?(canonicalDecimal value: String) {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48 ... 57).contains($0) }) else { return nil }
        self.init(value, radix: 10)
    }
}
