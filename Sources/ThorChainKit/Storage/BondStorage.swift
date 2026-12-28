import BigInt
import Foundation
import GRDB

protocol IBondStorage {
    func bonds() throws -> [Bond]
    /// Replaces the whole set.
    func save(bonds: [Bond]) throws
}

extension AccountInfoStorage: IBondStorage {
    func bonds() throws -> [Bond] {
        try dbPool.read { db in
            try Row.fetchAll(db, sql: "SELECT node_address, amount_decimal_string, status FROM bonds ORDER BY node_address").map { row in
                guard let amount = BigUInt(canonicalDecimal: row["amount_decimal_string"]) else { throw StorageError.invalid }
                return Bond(nodeAddress: row["node_address"], amount: amount, status: NodeStatus(rawStatus: row["status"]))
            }
        }
    }

    func save(bonds: [Bond]) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM bonds")
            for bond in bonds {
                try db.execute(
                    sql: "INSERT INTO bonds (node_address, amount_decimal_string, status) VALUES (?, ?, ?)",
                    arguments: [bond.nodeAddress, String(bond.amount), bond.status.rawValue]
                )
            }
        }
    }
}
