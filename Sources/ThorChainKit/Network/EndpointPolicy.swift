import Foundation

public struct EndpointPolicy: Hashable, Sendable {
    public let maximumHeightLag: Int64
    public let identityRevalidationInterval: TimeInterval
    public let retryableStatusCodes: Set<Int>
    public let maximumAttempts: Int?
    public let maximumBalancePageCount: Int
    /// When true, a read that fails on one family with a transport error or a retryable
    /// status moves to the next family at once, and the failing family is skipped for a
    /// cooldown. Families are then chosen in configuration order among the verified ones
    /// instead of by the greatest height. When false, retries stay on the same family.
    public let crossFamilyFailover: Bool
    /// Timeout for the identity and height probes. Nil uses the configuration's
    /// `requestTimeout`.
    public let probeTimeout: TimeInterval?

    public init(
        maximumHeightLag: Int64 = 5,
        identityRevalidationInterval: TimeInterval = 300,
        retryableStatusCodes: Set<Int> = [408, 429, 502, 503, 504],
        maximumAttempts: Int? = nil,
        maximumBalancePageCount: Int = 100,
        crossFamilyFailover: Bool = false,
        probeTimeout: TimeInterval? = nil
    ) throws {
        guard maximumHeightLag >= 0 else {
            throw EndpointConfigurationError.invalidPolicyField("maximumHeightLag")
        }
        guard identityRevalidationInterval.isFinite, identityRevalidationInterval > 0 else {
            throw EndpointConfigurationError.invalidPolicyField("identityRevalidationInterval")
        }
        guard retryableStatusCodes.isSubset(of: [408, 429, 502, 503, 504]) else {
            throw EndpointConfigurationError.invalidPolicyField("retryableStatusCodes")
        }
        guard maximumAttempts.map({ $0 >= 1 }) ?? true else {
            throw EndpointConfigurationError.invalidPolicyField("maximumAttempts")
        }
        guard (1 ... 1000).contains(maximumBalancePageCount) else {
            throw EndpointConfigurationError.invalidPolicyField("maximumBalancePageCount")
        }
        guard probeTimeout.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw EndpointConfigurationError.invalidPolicyField("probeTimeout")
        }
        self.maximumHeightLag = maximumHeightLag
        self.identityRevalidationInterval = identityRevalidationInterval
        self.retryableStatusCodes = retryableStatusCodes
        self.maximumAttempts = maximumAttempts
        self.maximumBalancePageCount = maximumBalancePageCount
        self.crossFamilyFailover = crossFamilyFailover
        self.probeTimeout = probeTimeout
    }

    public static let `default` = try! EndpointPolicy()
}
