import BigInt
import Foundation
import GRDB
@testable import ThorChainKit
import XCTest

final class BondStorageMigrationTests: XCTestCase {
    func testADatabaseAtThePreviousSchemaGainsBondsAndKeepsTheAccount() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let account = try AccountInfoRecord(
            address: BondFixture.wallet, networkChainId: "thorchain-1", accountExists: true, accountNumber: 1, sequence: 2,
            acceptedHeight: 3, fetchedAt: Date(timeIntervalSince1970: 100), providerFamilyId: "family",
            balances: [StoredBalance(denom: "rune", amountDecimalString: "42")]
        )
        do {
            let storage = try AccountInfoStorage(databaseDirectoryUrl: directory, databaseFileName: "account")
            try storage.save(accountInfo: account)
            // Back to the schema before bonding.
            try storage.dbPool.write { db in
                try db.execute(sql: "DROP TABLE bonds")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'createBonds'")
            }
        }

        let storage = try AccountInfoStorage(databaseDirectoryUrl: directory, databaseFileName: "account")
        XCTAssertEqual(try storage.accountInfo(), account)
        XCTAssertEqual(try storage.bonds(), [])

        let bond = Bond(nodeAddress: BondFixture.nodeA, amount: 174_700_000_000, status: .active)
        try storage.save(bonds: [Bond(nodeAddress: BondFixture.nodeB, amount: 1, status: .standby)])
        try storage.save(bonds: [bond])
        XCTAssertEqual(try storage.bonds(), [bond])
    }

    func testClearKeepsOnlyTheGivenWallets() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func names(_ walletId: String, _ network: Network) -> [String] {
            let namespace = Kit.persistenceNamespace(walletId: walletId, network: network)
            return ["syncer-state-storage-", "account-info-storage-", "transactions-"].flatMap { prefix in
                ["", "-wal", "-shm"].map { "\(prefix)\(namespace).sqlite\($0)" }
            }
        }
        let kept = names("kept", .mainnet) + names("kept", .mayaMainnet) + ["unrelated.sqlite"]
        for name in kept + names("removed", .mainnet) + names("removed", .mayaMainnet) {
            try Data().write(to: directory.appendingPathComponent(name))
        }

        let idsCollectedAt = Date()
        // Added after the ids were collected, so it is not among them.
        let added = names("added", .mainnet)
        for name in added {
            let url = directory.appendingPathComponent(name)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.creationDate: idsCollectedAt.addingTimeInterval(1)], ofItemAtPath: url.path)
        }

        try Kit.clear(exceptWalletIds: ["kept"], createdBefore: idsCollectedAt, directory: directory)

        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)), Set(kept + added))
    }
}
