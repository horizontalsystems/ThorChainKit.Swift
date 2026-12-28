import BigInt
import Foundation

protocol INodeInfoProvider: Sendable {
    /// Nil when the address is not a node.
    func fetchNode(address: Address) async throws -> NodeInfo?
}

/// Reads one node from THORNode, leasing an endpoint and retrying by the same policy as
/// `ReadOperationCoordinator` does for the account.
final class NodeInfoClient: INodeInfoProvider {
    private let network: Network
    private let pool: EndpointPool
    private let client: LiveThorNodeClient
    private let configuration: EndpointConfiguration
    private let clock: any IEndpointClock
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    init(
        network: Network,
        pool: EndpointPool,
        client: LiveThorNodeClient,
        configuration: EndpointConfiguration,
        clock: any IEndpointClock = SystemEndpointClock(),
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    ) {
        self.network = network
        self.pool = pool
        self.client = client
        self.configuration = configuration
        self.clock = clock
        self.sleeper = sleeper
    }

    func fetchNode(address: Address) async throws -> NodeInfo? {
        guard address.network == network else { throw SendError.invalidRecipient }

        let policy = configuration.policy
        let failover = policy.crossFamilyFailover
        let attempts = failover ? configuration.effectiveMaximumAttempts : policy.maximumAttempts ?? ReadFailover.retryDelays.count + 1
        var excluded = Set<String>()
        var lastError: ThorNodeReadError?

        for attempt in 1 ... max(1, attempts) {
            try Task.checkCancellation()

            let lease: EndpointLease
            do {
                lease = try await pool.lease(excludingFamilyIds: excluded)
            } catch let error as ProviderError {
                // Every family has already failed this read: say how, not that none is left.
                // Any other pool error says something the read failure does not.
                if let lastError, error.isPoolExhausted { throw lastError }
                throw error
            }

            do {
                return try await fetchNode(address: address, lease: lease)
            } catch let error as ThorNodeReadError where error.isRetryable(statusCodes: policy.retryableStatusCodes) {
                if failover {
                    lastError = error
                    let failure = ReadFailover.endpointFailure(error, attempt: attempt, now: clock.now)
                    guard await pool.recordFailure(for: lease, failure: failure) else { throw ThorNodeReadError.staleLease }
                    excluded.insert(lease.family.id)
                    guard attempt < attempts else { throw error }
                    continue
                }

                guard attempt < attempts else { throw error }

                let delay = error.retryAfterSeconds.map { TimeInterval(min(max($0, 0), ReadFailover.maximumRetryAfterCooldown)) }
                    ?? ReadFailover.retryDelays[min(attempt - 1, ReadFailover.retryDelays.count - 1)]
                try await sleeper(delay)
            }
        }

        throw ThorNodeReadError.attemptsExhausted
    }

    private func fetchNode(address: Address, lease: EndpointLease) async throws -> NodeInfo? {
        let request = RequestBuilder(
            baseURL: lease.family.cosmosRestURL,
            requestTimeout: configuration.requestTimeout,
            clientId: configuration.clientId
        ).request(path: [network.protocolPath, "node", address.raw])

        let (data, response) = try await client.send(request)
        guard response.statusCode == 200 else {
            throw ThorNodeReadError.httpStatus(
                operation: .node,
                code: response.statusCode,
                retryAfterSeconds: response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            )
        }

        return try Self.parse(data, expectedAddress: address.raw)
    }

    /// THORNode answers 200 with status "Unknown" for an address that is not a node.
    static func parse(_ data: Data, expectedAddress: String) throws -> NodeInfo? {
        let malformed = ThorNodeReadError.malformedResponse(operation: .node)

        guard let node = try? JSONDecoder().decode(NodeResponse.self, from: data),
              node.nodeAddress == expectedAddress,
              let rawStatus = node.status
        else {
            throw malformed
        }

        let status = NodeStatus(rawStatus: rawStatus)
        guard status != .unknown else { return nil }

        guard let bondProviders = node.bondProviders,
              let operatorFee = amount(bondProviders.nodeOperatorFee), operatorFee <= 10000,
              let operatorAddress = node.nodeOperatorAddress, !operatorAddress.isEmpty,
              let totalBond = amount(node.totalBond)
        else {
            throw malformed
        }

        var currentAward = BigUInt(0)
        // Left out by a node that has earned nothing.
        if let raw = node.currentAward {
            guard let value = amount(raw) else { throw malformed }
            currentAward = value
        }

        let providers = try (bondProviders.providers ?? []).map { provider in
            guard let address = provider.bondAddress, !address.isEmpty, let bond = amount(provider.bond) else { throw malformed }
            return BondProvider(address: address, bond: bond)
        }

        return NodeInfo(
            address: expectedAddress,
            status: status,
            operatorAddress: operatorAddress,
            totalBond: totalBond,
            operatorFeeBps: Int(operatorFee),
            providers: providers,
            currentAward: currentAward
        )
    }

    private static func amount(_ value: String?) -> BigUInt? {
        value.flatMap(BigUInt.init(canonicalDecimal:))
    }
}

private struct NodeResponse: Decodable {
    struct BondProviders: Decodable {
        let nodeOperatorFee: String?
        // Null for a node without providers.
        let providers: [Provider]?

        enum CodingKeys: String, CodingKey {
            case nodeOperatorFee = "node_operator_fee"
            case providers
        }
    }

    struct Provider: Decodable {
        let bondAddress: String?
        let bond: String?

        enum CodingKeys: String, CodingKey {
            case bondAddress = "bond_address"
            case bond
        }
    }

    let nodeAddress: String?
    let status: String?
    let nodeOperatorAddress: String?
    let totalBond: String?
    let bondProviders: BondProviders?
    let currentAward: String?

    enum CodingKeys: String, CodingKey {
        case nodeAddress = "node_address"
        case status
        case nodeOperatorAddress = "node_operator_address"
        case totalBond = "total_bond"
        case bondProviders = "bond_providers"
        case currentAward = "current_award"
    }
}
