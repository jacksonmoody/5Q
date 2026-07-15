import FiveQDomain
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public actor URLSessionAPIClient: APIClient {
    private let configuration: APIConfiguration
    private let credentials: CredentialVault
    private let session: URLSession

    public init(
        configuration: APIConfiguration,
        credentials: CredentialVault,
        session: URLSession = .shared
    ) {
        self.configuration = configuration
        self.credentials = credentials
        self.session = session
    }

    public func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        let url = try configuration.url(
            forPath: request.key.path,
            queryItems: request.queryItems
        )
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.key.method.rawValue
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if request.body != nil {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let token = await credentials.accessToken() {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APITransportError.transport(String(describing: error))
        }

        guard let http = response as? HTTPURLResponse else {
            throw APITransportError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            if let envelope = try? FiveQJSON.decoder().decode(APIErrorEnvelope.self, from: data) {
                throw APITransportError.api(statusCode: http.statusCode, detail: envelope.error)
            }
            if http.statusCode == 401 { throw APITransportError.authenticationRequired }
            let detail = APIErrorDetail(
                code: "http_\(http.statusCode)",
                message: "The server could not complete the request.",
                retryable: http.statusCode >= 500,
                fieldErrors: [:],
                requestID: http.value(forHTTPHeaderField: "x-request-id") ?? "unknown"
            )
            throw APITransportError.api(statusCode: http.statusCode, detail: detail)
        }

        let responseData = data.isEmpty ? Data("{}".utf8) : data
        do {
            return try FiveQJSON.decoder().decode(Response.self, from: responseData)
        } catch {
            throw APITransportError.decoding(String(describing: error))
        }
    }
}
