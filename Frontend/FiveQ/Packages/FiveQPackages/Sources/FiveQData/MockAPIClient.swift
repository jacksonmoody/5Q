import Foundation

public struct MockAPIFixture: Sendable {
    public let key: APIRequestKey
    public let responseData: Data

    public init<Response>(
        for request: APIRequest<Response>,
        response: Response,
        encoder: JSONEncoder = JSONEncoder()
    ) throws where Response: Codable & Sendable {
        key = request.key
        responseData = try encoder.encode(response)
    }
}

public enum MockAPIClientError: Error, Equatable, Sendable {
    case missingFixture(APIRequestKey)
}

public struct RecordedQueryItem: Equatable, Sendable {
    public let name: String
    public let value: String?

    public init(name: String, value: String?) {
        self.name = name
        self.value = value
    }
}

public struct RecordedAPIRequest: Equatable, Sendable {
    public let key: APIRequestKey
    public let queryItems: [RecordedQueryItem]
    public let headers: [String: String]
    public let body: Data?

    public init(
        key: APIRequestKey,
        queryItems: [RecordedQueryItem],
        headers: [String: String],
        body: Data?
    ) {
        self.key = key
        self.queryItems = queryItems
        self.headers = headers
        self.body = body
    }
}

public actor MockAPIClient: APIClient {
    private let fixtures: [APIRequestKey: Data]
    private var requestHistory: [RecordedAPIRequest] = []

    public init(fixtures: [MockAPIFixture] = []) {
        var fixtureData: [APIRequestKey: Data] = [:]
        for fixture in fixtures {
            fixtureData[fixture.key] = fixture.responseData
        }
        self.fixtures = fixtureData
    }

    public func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        requestHistory.append(RecordedAPIRequest(
            key: request.key,
            queryItems: request.queryItems.map {
                RecordedQueryItem(name: $0.name, value: $0.value)
            },
            headers: request.headers,
            body: request.body
        ))

        guard let data = fixtures[request.key] else {
            throw MockAPIClientError.missingFixture(request.key)
        }

        return try JSONDecoder().decode(Response.self, from: data)
    }

    public func recordedRequests() -> [APIRequestKey] {
        requestHistory.map(\.key)
    }

    public func recordedRequestDetails() -> [RecordedAPIRequest] {
        requestHistory
    }
}
