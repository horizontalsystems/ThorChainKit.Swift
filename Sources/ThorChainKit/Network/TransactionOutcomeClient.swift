import Foundation

enum TransactionOutcome: Equatable, Sendable {
    /// Included in a block. A nil code says nothing about how it went.
    case included(code: UInt32?)
    case notFound
    /// The node could not be read or did not answer the question.
    case undecided
}

/// Asks THORNode what became of a transaction the kit sent. Read-only and separate from
/// `CosmosTransactionLookupClient`, whose strict answer gates a re-broadcast: here a wrong
/// answer only mislabels a history row until Midgard reports the transaction.
struct TransactionOutcomeClient: Sendable {
    let baseURL: URL
    let requestTimeout: TimeInterval
    let clientId: String?
    let transport: any IHttpTransport

    func outcome(transactionID: TransactionID) async -> TransactionOutcome {
        let request = RequestBuilder(baseURL: baseURL, requestTimeout: requestTimeout, clientId: clientId)
            .request(path: ["cosmos", "tx", "v1beta1", "txs", transactionID.hash])

        guard let (data, response) = try? await transport.data(for: request) else { return .undecided }
        return Self.parse(data, statusCode: response.statusCode, transactionID: transactionID)
    }

    static func parse(_ data: Data, statusCode: Int, transactionID: TransactionID) -> TransactionOutcome {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .undecided }

        switch statusCode {
        case 200:
            guard let response = object["tx_response"] as? [String: Any],
                  let hash = response["txhash"] as? String, hash.uppercased() == transactionID.hash
            else { return .undecided }
            return .included(code: (response["code"] as? Int).flatMap(UInt32.init(exactly:)))
        case 404:
            // The message differs between node versions, but always names the hash.
            guard object["code"] as? Int == 5,
                  let message = object["message"] as? String,
                  message.lowercased().contains("not found"), message.uppercased().contains(transactionID.hash)
            else { return .undecided }
            return .notFound
        default:
            return .undecided
        }
    }
}
