import FiveQDomain
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct CognitoConfiguration: Equatable, Sendable {
    public let region: String
    public let userPoolID: String
    public let clientID: String

    public init(region: String, userPoolID: String, clientID: String) {
        self.region = region
        self.userPoolID = userPoolID
        self.clientID = clientID
    }

    public static let production = Self(
        region: "us-east-1",
        userPoolID: "us-east-1_bMfkN5mKf",
        clientID: "5kpgbte6orjvs1cbtof82gq0qs"
    )

    public var endpoint: URL {
        URL(string: "https://cognito-idp.\(region).amazonaws.com/")!
    }
}

public enum CognitoAuthError: LocalizedError, Equatable, Sendable {
    case invalidResponse
    case actionFailed(code: String, message: String? = nil)
    case unsupportedChallenge(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            "Cognito returned an unreadable response."
        case .actionFailed(let code, let message):
            message?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                ?? "Cognito request failed with \(code)."
        case .unsupportedChallenge(let challenge):
            "Cognito requested the unsupported \(challenge) challenge."
        }
    }
}

public actor CognitoAuthRepository: AuthRepository {
    private let configuration: CognitoConfiguration
    private let session: URLSession

    public init(
        configuration: CognitoConfiguration,
        session: URLSession = .shared
    ) {
        self.configuration = configuration
        self.session = session
    }

    public func signUp(email: String, password: String) async throws -> SignUpResult {
        let output: SignUpOutput = try await call(
            operation: "SignUp",
            body: SignUpInput(clientID: configuration.clientID, username: email, password: password)
        )
        return SignUpResult(userID: output.userSub, confirmed: output.userConfirmed)
    }

    public func confirmSignUp(email: String, code: String) async throws {
        let _: EmptyCognitoOutput = try await call(
            operation: "ConfirmSignUp",
            body: ConfirmSignUpInput(
                clientID: configuration.clientID,
                username: email,
                confirmationCode: code
            )
        )
    }

    public func resendConfirmationCode(email: String) async throws {
        let _: EmptyCognitoOutput = try await call(
            operation: "ResendConfirmationCode",
            body: UsernameInput(clientID: configuration.clientID, username: email)
        )
    }

    public func signIn(email: String, password: String) async throws -> AuthTokens {
        let output: AuthFlowOutput = try await call(
            operation: "InitiateAuth",
            body: InitiateAuthInput(
                authFlow: "USER_AUTH",
                authParameters: [
                    "USERNAME": email,
                    "PASSWORD": password,
                    "PREFERRED_CHALLENGE": "PASSWORD",
                ],
                clientID: configuration.clientID
            )
        )

        if let result = output.authenticationResult {
            return try tokens(from: result, fallbackRefreshToken: nil)
        }
        guard output.challengeName == "PASSWORD", let challengeSession = output.session else {
            throw CognitoAuthError.unsupportedChallenge(output.challengeName ?? "unknown")
        }
        let challenged: AuthFlowOutput = try await call(
            operation: "RespondToAuthChallenge",
            body: RespondToChallengeInput(
                challengeName: "PASSWORD",
                clientID: configuration.clientID,
                challengeResponses: ["USERNAME": email, "PASSWORD": password],
                session: challengeSession
            )
        )
        guard let result = challenged.authenticationResult else {
            throw CognitoAuthError.invalidResponse
        }
        return try tokens(from: result, fallbackRefreshToken: nil)
    }

    public func refresh(refreshToken: String) async throws -> AuthTokens {
        let output: RefreshOutput = try await call(
            operation: "GetTokensFromRefreshToken",
            body: RefreshInput(
                clientID: configuration.clientID,
                refreshToken: refreshToken
            )
        )
        guard let result = output.authenticationResult else {
            throw CognitoAuthError.invalidResponse
        }
        return try tokens(from: result, fallbackRefreshToken: refreshToken)
    }

    public func beginPasswordReset(email: String) async throws {
        let _: EmptyCognitoOutput = try await call(
            operation: "ForgotPassword",
            body: UsernameInput(clientID: configuration.clientID, username: email)
        )
    }

    public func confirmPasswordReset(
        email: String,
        code: String,
        newPassword: String
    ) async throws {
        let _: EmptyCognitoOutput = try await call(
            operation: "ConfirmForgotPassword",
            body: ConfirmPasswordInput(
                clientID: configuration.clientID,
                username: email,
                confirmationCode: code,
                password: newPassword
            )
        )
    }

    public func revoke(refreshToken: String) async throws {
        let _: EmptyCognitoOutput = try await call(
            operation: "RevokeToken",
            body: RevokeInput(clientID: configuration.clientID, token: refreshToken)
        )
    }

    private func call<Input: Encodable, Output: Decodable>(
        operation: String,
        body: Input
    ) async throws -> Output {
        var request = URLRequest(url: configuration.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(
            "AWSCognitoIdentityProviderService.\(operation)",
            forHTTPHeaderField: "X-Amz-Target"
        )
        request.setValue("application/x-amz-json-1.1", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw CognitoAuthError.actionFailed(
                code: "network_error",
                message: "The network request could not be completed."
            )
        }
        guard let http = response as? HTTPURLResponse else {
            throw CognitoAuthError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let serviceError = try? JSONDecoder().decode(CognitoServiceError.self, from: data)
            let rawCode = serviceError?.type
                ?? http.value(forHTTPHeaderField: "x-amzn-errortype")
            // A proxy or service outage can return an untyped HTTP error.
            // Preserve the session when the request can be retried later.
            let fallback: String = switch http.statusCode {
            case 429: "TooManyRequestsException"
            case 500 ... 599: "ServiceUnavailableException"
            default: "request_failed"
            }
            let code = normalizedCognitoErrorType(rawCode) ?? fallback
            let message = serviceError?.message
                ?? http.value(forHTTPHeaderField: "x-amzn-errormessage")
            throw CognitoAuthError.actionFailed(code: code, message: message)
        }
        if data.isEmpty || data == Data("{}".utf8), Output.self == EmptyCognitoOutput.self {
            return EmptyCognitoOutput() as! Output
        }
        do {
            return try JSONDecoder().decode(Output.self, from: data)
        } catch {
            throw CognitoAuthError.invalidResponse
        }
    }

    private func tokens(
        from result: AuthenticationResult,
        fallbackRefreshToken: String?
    ) throws -> AuthTokens {
        guard let accessToken = result.accessToken,
              let idToken = result.idToken,
              let refreshToken = result.refreshToken ?? fallbackRefreshToken,
              let expiresIn = result.expiresIn
        else {
            throw CognitoAuthError.invalidResponse
        }
        return AuthTokens(
            accessToken: accessToken,
            idToken: idToken,
            refreshToken: refreshToken,
            expiresAt: .now.addingTimeInterval(TimeInterval(expiresIn))
        )
    }
}

private struct SignUpInput: Encodable {
    let clientID: String
    let username: String
    let password: String
    enum CodingKeys: String, CodingKey {
        case clientID = "ClientId"
        case username = "Username"
        case password = "Password"
    }
}

private struct SignUpOutput: Decodable {
    let userConfirmed: Bool
    let userSub: String?
    enum CodingKeys: String, CodingKey {
        case userConfirmed = "UserConfirmed"
        case userSub = "UserSub"
    }
}

private struct ConfirmSignUpInput: Encodable {
    let clientID: String
    let username: String
    let confirmationCode: String
    enum CodingKeys: String, CodingKey {
        case clientID = "ClientId"
        case username = "Username"
        case confirmationCode = "ConfirmationCode"
    }
}

private struct UsernameInput: Encodable {
    let clientID: String
    let username: String
    enum CodingKeys: String, CodingKey {
        case clientID = "ClientId"
        case username = "Username"
    }
}

private struct InitiateAuthInput: Encodable {
    let authFlow: String
    let authParameters: [String: String]
    let clientID: String
    enum CodingKeys: String, CodingKey {
        case authFlow = "AuthFlow"
        case authParameters = "AuthParameters"
        case clientID = "ClientId"
    }
}

private struct RespondToChallengeInput: Encodable {
    let challengeName: String
    let clientID: String
    let challengeResponses: [String: String]
    let session: String
    enum CodingKeys: String, CodingKey {
        case challengeName = "ChallengeName"
        case clientID = "ClientId"
        case challengeResponses = "ChallengeResponses"
        case session = "Session"
    }
}

private struct AuthFlowOutput: Decodable {
    let authenticationResult: AuthenticationResult?
    let challengeName: String?
    let session: String?
    enum CodingKeys: String, CodingKey {
        case authenticationResult = "AuthenticationResult"
        case challengeName = "ChallengeName"
        case session = "Session"
    }
}

private struct RefreshInput: Encodable {
    let clientID: String
    let refreshToken: String
    enum CodingKeys: String, CodingKey {
        case clientID = "ClientId"
        case refreshToken = "RefreshToken"
    }
}

private struct RefreshOutput: Decodable {
    let authenticationResult: AuthenticationResult?
    enum CodingKeys: String, CodingKey { case authenticationResult = "AuthenticationResult" }
}

private struct AuthenticationResult: Decodable {
    let accessToken: String?
    let idToken: String?
    let refreshToken: String?
    let expiresIn: Int?
    enum CodingKeys: String, CodingKey {
        case accessToken = "AccessToken"
        case idToken = "IdToken"
        case refreshToken = "RefreshToken"
        case expiresIn = "ExpiresIn"
    }
}

private struct ConfirmPasswordInput: Encodable {
    let clientID: String
    let username: String
    let confirmationCode: String
    let password: String
    enum CodingKeys: String, CodingKey {
        case clientID = "ClientId"
        case username = "Username"
        case confirmationCode = "ConfirmationCode"
        case password = "Password"
    }
}

private struct RevokeInput: Encodable {
    let clientID: String
    let token: String
    enum CodingKeys: String, CodingKey {
        case clientID = "ClientId"
        case token = "Token"
    }
}

private struct CognitoServiceError: Decodable {
    let type: String?
    let message: String?
    enum CodingKeys: String, CodingKey {
        case type = "__type"
        case message
    }
}

private struct EmptyCognitoOutput: Codable { init() {} }

private func normalizedCognitoErrorType(_ rawValue: String?) -> String? {
    guard let rawValue = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawValue.isEmpty
    else { return nil }

    let unnamespaced = rawValue.split(separator: "#", omittingEmptySubsequences: true).last
        .map(String.init) ?? rawValue
    return unnamespaced.split(separator: ":", omittingEmptySubsequences: true).first
        .map(String.init)
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
