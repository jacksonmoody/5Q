import Foundation

public enum RuntimeEnvironment: String, Codable, Sendable {
    case mock
    case production
}

public struct APIConfiguration: Equatable, Sendable {
    public let environment: RuntimeEnvironment
    public let baseURL: URL

    public init(environment: RuntimeEnvironment, baseURL: URL) {
        self.environment = environment
        self.baseURL = baseURL
    }

    public static var mock: Self {
        Self(
            environment: .mock,
            baseURL: URL(string: "https://api.fiveq.invalid/v1")!
        )
    }

    public static let production = Self(
        environment: .production,
        baseURL: URL(string: "https://api.5q.io/v1")!
    )

    public func url(
        forPath path: String,
        queryItems: [URLQueryItem] = []
    ) throws -> URL {
        guard path.hasPrefix("/"), !path.hasPrefix("//") else {
            throw APIConfigurationError.invalidPath(path)
        }

        guard var components = URLComponents(
            url: baseURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw APIConfigurationError.invalidBaseURL
        }

        components.path = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .withLeadingSlash + path
        components.queryItems = queryItems.isEmpty ? nil : queryItems

        guard let url = components.url else {
            throw APIConfigurationError.invalidPath(path)
        }

        return url
    }
}

public enum APIConfigurationError: Error, Equatable, Sendable {
    case invalidBaseURL
    case invalidPath(String)
}

private extension String {
    var withLeadingSlash: String {
        hasPrefix("/") ? self : "/" + self
    }
}
