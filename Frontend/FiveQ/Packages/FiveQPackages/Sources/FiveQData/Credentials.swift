import FiveQDomain
import Foundation
import Security

public struct KeychainRefreshTokenStore: Sendable {
    private let service: String
    private let account: String

    public init(
        service: String = "jacksonmoody.FiveQ.authentication",
        account: String = "cognito-refresh-token"
    ) {
        self.service = service
        self.account = account
    }

    public func load() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)
        else {
            throw KeychainError(status)
        }
        return token
    }

    public func save(_ token: String) throws {
        try delete()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(token.utf8),
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status) }
    }

    public func delete() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status)
        }
    }
}

public struct KeychainError: Error, Equatable, Sendable {
    public let status: OSStatus
    public init(_ status: OSStatus) { self.status = status }
}

public actor CredentialVault {
    private let keychain: KeychainRefreshTokenStore?
    private var currentTokens: AuthTokens?

    public init(keychain: KeychainRefreshTokenStore? = KeychainRefreshTokenStore()) {
        self.keychain = keychain
    }

    public static func ephemeral() -> CredentialVault {
        CredentialVault(keychain: nil)
    }

    public func install(_ tokens: AuthTokens) throws {
        try keychain?.save(tokens.refreshToken)
        currentTokens = tokens
    }

    public func accessToken() -> String? {
        guard let currentTokens,
              currentTokens.expiresAt > .now.addingTimeInterval(60)
        else { return nil }
        return currentTokens.accessToken
    }

    public func tokens() -> AuthTokens? { currentTokens }

    public func storedRefreshToken() throws -> String? {
        try keychain?.load() ?? currentTokens?.refreshToken
    }

    public func clear() throws {
        currentTokens = nil
        try keychain?.delete()
    }
}
