import FiveQData
import Foundation

@MainActor
enum EngagementRetry {
    static func once<Value: Sendable>(
        operation: @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard shouldRetry(error), !Task.isCancelled else { throw error }
            try await Task.sleep(for: .milliseconds(350))
            try Task.checkCancellation()
            return try await operation()
        }
    }

    static func shouldRetry(_ error: Error) -> Bool {
        guard let transport = error as? APITransportError else { return false }
        switch transport {
        case .transport, .invalidResponse, .decoding:
            return true
        case let .api(statusCode, detail):
            return detail.retryable
                || statusCode == 408
                || statusCode == 429
                || statusCode >= 500
        case .authenticationRequired:
            return false
        }
    }
}
