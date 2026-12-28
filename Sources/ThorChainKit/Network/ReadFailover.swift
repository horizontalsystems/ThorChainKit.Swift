import Foundation

/// What a failed THORNode read costs the family that failed it, shared by
/// `ReadOperationCoordinator` and `NodeInfoClient`.
enum ReadFailover {
    // Pinned mode: the waits between tries on the same family.
    static let retryDelays: [TimeInterval] = [1, 2]

    // How long a family that failed a read is skipped, unless the node sent Retry-After.
    // Doubles with each attempt of the same read, up to this cap.
    private static let maximumCooldown = 8

    // The longest Retry-After honoured as a cooldown, the same bound the live client applies
    // when it parses the header, so a node cannot keep itself out of the pool for longer
    // whatever the client reports.
    static let maximumRetryAfterCooldown = 60

    /// `attempt` counts from 1.
    static func endpointFailure(_ error: ThorNodeReadError, attempt: Int, now: EndpointInstant) -> EndpointFailure {
        let cooldown = TimeInterval(
            error.retryAfterSeconds.map { min(max($0, 0), maximumRetryAfterCooldown) }
                ?? min(1 << (attempt - 1), maximumCooldown)
        )
        let retryNotBefore = now.advanced(seconds: cooldown)

        switch error {
        case let .httpStatus(_, code, _): return .retryableStatus(code: code, retryNotBefore: retryNotBefore)
        default: return .transport(retryNotBefore: retryNotBefore)
        }
    }
}

extension ProviderError {
    /// Every family is excluded or cooling down, as opposed to an error about the pool itself.
    var isPoolExhausted: Bool {
        switch self {
        case .temporarilyUnavailable, .noEligibleFamily: true
        default: false
        }
    }
}
