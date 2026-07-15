import Foundation

public enum HTTPMethod: String, Codable, Hashable, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
}

public struct APIRequestKey: Codable, Hashable, Sendable {
    public let method: HTTPMethod
    public let path: String

    public init(method: HTTPMethod, path: String) {
        self.method = method
        self.path = path
    }
}

public struct APIRequest<Response>: Sendable where Response: Decodable & Sendable {
    public let key: APIRequestKey
    public let queryItems: [URLQueryItem]
    public let headers: [String: String]
    public let body: Data?

    public init(
        method: HTTPMethod,
        path: String,
        queryItems: [URLQueryItem] = [],
        headers: [String: String] = [:],
        body: Data? = nil
    ) {
        self.key = APIRequestKey(method: method, path: path)
        self.queryItems = queryItems
        self.headers = headers
        self.body = body
    }

    public init<Body: Encodable & Sendable>(
        method: HTTPMethod,
        path: String,
        queryItems: [URLQueryItem] = [],
        headers: [String: String] = [:],
        body: Body
    ) throws {
        key = APIRequestKey(method: method, path: path)
        self.queryItems = queryItems
        self.headers = headers
        self.body = try FiveQJSON.encoder().encode(body)
    }
}

public protocol APIClient: Sendable {
    func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
}

public struct APIErrorDetail: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let retryable: Bool
    public let fieldErrors: [String: [String]]
    public let requestID: String

    enum CodingKeys: String, CodingKey {
        case code, message, retryable, fieldErrors
        case requestID = "requestId"
    }
}

public struct APIErrorEnvelope: Codable, Equatable, Sendable {
    public let error: APIErrorDetail
}

public enum APITransportError: Error, Equatable, Sendable {
    case invalidResponse
    case authenticationRequired
    case api(statusCode: Int, detail: APIErrorDetail)
    case decoding(String)
    case transport(String)
}

public enum FiveQJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: value) { return date }
            let standard = ISO8601DateFormatter()
            standard.formatOptions = [.withInternetDateTime]
            if let date = standard.date(from: value) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected an RFC 3339 timestamp."
            )
        }
        return decoder
    }
}
