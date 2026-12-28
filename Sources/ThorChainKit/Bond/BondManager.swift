import BigInt
import Combine
import Foundation

/// Bonded RUNE sits in the bond module, not in the bank balance, so it is tracked apart from
/// the account state, per node. Two sources, each for what only it can answer:
/// - Midgard names WHICH nodes list this address as a bond provider: THORNode has no
///   per-address query. The call is costly for the provider, so it is made on the first sync,
///   when the wallet sends a bond or asks for a refresh, and otherwise every few minutes.
/// - THORNode says HOW MUCH is bonded on a known node, and the node's status, on every sync.
final class BondManager: @unchecked Sendable {
    // How long a reading of the node list stands; the amounts are read on every sync.
    private static let discoveryInterval: TimeInterval = 5 * 60
    // How soon Midgard is asked again after it failed to answer.
    private static let discoveryRetry: TimeInterval = 60

    private let address: String
    private let network: Network
    private let bondsProvider: any IBondsProvider
    private let nodeInfoProvider: any INodeInfoProvider
    private let storage: any IBondStorage
    private let now: @Sendable () -> Date

    private let bondsSubject: CurrentValueSubject<[Bond], Never>
    // Whether the list is an answer or only the lack of one: a wallet whose nodes have never
    // been read has an empty list too, and must not be shown as "nothing bonded".
    private let bondsKnownSubject: CurrentValueSubject<Bool, Never>

    // One write at a time, each of the list as it is then, so an older list never lands last.
    // Taken before `lock`, never while holding it.
    private let storageLock = NSLock()
    // Guards everything below. Never held across a network call, a write or a publication.
    private let lock = NSLock()
    private var currentBonds: [Bond]
    private var syncing = false
    // Nodes a bond was just sent to, until a sync has taken them into the list.
    private var tracked = Set<String>()
    private var discoveryRequested = true
    private var nextDiscoveryAt = Date.distantPast

    init(
        address: String,
        network: Network,
        bondsProvider: any IBondsProvider,
        nodeInfoProvider: any INodeInfoProvider,
        storage: any IBondStorage,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.address = address
        self.network = network
        self.bondsProvider = bondsProvider
        self.nodeInfoProvider = nodeInfoProvider
        self.storage = storage
        self.now = now

        let stored = (try? storage.bonds()) ?? []
        currentBonds = stored
        bondsSubject = CurrentValueSubject(stored)
        bondsKnownSubject = CurrentValueSubject(!stored.isEmpty)
    }

    var bonds: [Bond] { locked { currentBonds } }
    var totalBonded: BigUInt { bonds.reduce(BigUInt(0)) { $0 + $1.amount } }
    var bondsKnown: Bool { bondsKnownSubject.value }
    var bondsPublisher: AnyPublisher<[Bond], Never> { bondsSubject.eraseToAnyPublisher() }
    var bondsKnownPublisher: AnyPublisher<Bool, Never> { bondsKnownSubject.removeDuplicates().eraseToAnyPublisher() }

    /// Has the list of nodes read from Midgard on the next sync, however recently it was.
    func requestDiscovery() {
        locked { discoveryRequested = true }
    }

    /// A failure of either source keeps what is known and is not reported: a stale amount is
    /// better than dropping it to zero. Only cancellation throws. A call made while another
    /// sync runs does nothing.
    func sync() async throws {
        guard let start = beginSync() else { return }
        defer { locked { syncing = false } }

        let stored = start.bonds
        // Nil: Midgard was not asked this time or could not be reached, so it neither names
        // new nodes nor rules out any.
        let listed = start.discover ? try await discover() : nil

        var nodeAddresses = [String]()
        for nodeAddress in ((listed ?? []) + stored).map(\.nodeAddress) where !nodeAddresses.contains(nodeAddress) {
            nodeAddresses.append(nodeAddress)
        }

        var updated = [Bond]()
        do {
            for nodeAddress in nodeAddresses {
                let bond = try await current(
                    nodeAddress: nodeAddress,
                    listed: listed?.first { $0.nodeAddress == nodeAddress },
                    stored: stored.first { $0.nodeAddress == nodeAddress }
                )
                if let bond { updated.append(bond) }
            }
            try Task.checkCancellation()
        } catch {
            // Midgard's answer is lost with this sync, so it has to be asked for again.
            if listed != nil { requestDiscovery() }
            throw error
        }

        if updated != bonds {
            // A list that could not be stored is still the current one, and is read again on
            // the next launch.
            locked { currentBonds = updated }
            store()
            bondsSubject.send(bonds)
        }
        // Only now, with the list that Midgard's answer led to already out: earlier, "known"
        // would stand beside the empty list from before it.
        if listed != nil { bondsKnownSubject.send(true) }
        // Kept or dropped, each has had its sync; one tracked meanwhile waits for the next.
        locked { tracked.subtract(start.tracked) }
    }

    /// Makes a node known without waiting for the next reading of Midgard. Called when a bond
    /// to it was sent, so it never waits for a running sync and never fails: with one running
    /// the node is taken up by the next, otherwise it is stored at once and survives the app
    /// being closed before that sync.
    func track(nodeAddress: String) {
        lock.lock()
        guard !currentBonds.contains(where: { $0.nodeAddress == nodeAddress }) else {
            lock.unlock()
            return
        }
        discoveryRequested = true
        tracked.insert(nodeAddress)
        guard !syncing else {
            lock.unlock()
            return
        }
        currentBonds.append(Bond(nodeAddress: nodeAddress, amount: 0, status: .unknown))
        lock.unlock()
        store()
        bondsSubject.send(bonds)
    }

    private func store() {
        storageLock.lock()
        defer { storageLock.unlock() }
        try? storage.save(bonds: bonds)
    }

    private func beginSync() -> (bonds: [Bond], tracked: Set<String>, discover: Bool)? {
        locked {
            guard !syncing else { return nil }
            syncing = true

            let known = Set(currentBonds.map(\.nodeAddress))
            // A tracked node counts as known with nothing bonded yet, as `track` would store it.
            let added = tracked.subtracting(known).sorted().map { Bond(nodeAddress: $0, amount: 0, status: .unknown) }
            let discover = discoveryRequested || now() >= nextDiscoveryAt
            discoveryRequested = false
            return (currentBonds + added, tracked, discover)
        }
    }

    private func discover() async throws -> [Bond]? {
        let time = now()
        do {
            let bonds = try await bondsProvider.fetchBonds(address: address)
            locked { nextDiscoveryAt = time.addingTimeInterval(Self.discoveryInterval) }
            return bonds
        } catch {
            if error is CancellationError || Task.isCancelled {
                requestDiscovery()
                throw CancellationError()
            }
            // An outage or a spent quota: not asked again on every sync.
            locked { nextDiscoveryAt = time.addingTimeInterval(Self.discoveryRetry) }
            return nil
        }
    }

    /// The bond on one node as of now, or nil when the node no longer concerns this address.
    private func current(nodeAddress: String, listed: Bond?, stored: Bond?) async throws -> Bond? {
        let node: NodeInfo?
        do {
            node = try await nodeInfoProvider.fetchNode(address: Address(nodeAddress, network: network))
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // The node could not be read: nothing newer than what Midgard or the last sync said.
            return listed ?? stored
        }

        // Not a node (any more): only Midgard still knows it.
        guard let node else { return listed }

        // The node's own list decides. An address it does not list has nothing bonded there.
        guard node.providers.contains(where: { $0.address == address }) else { return nil }
        return Bond(nodeAddress: nodeAddress, amount: node.bondOf(address), status: node.status)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
