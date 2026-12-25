import FiveQData
import FiveQDomain
import Foundation
import Testing
import UserNotifications
@testable import FiveQ

@MainActor
@Test("Returning to 5Q retries failed registration with the same token without duplicating a success")
func unavailablePushRegistrationRetries() async {
    let api = InstallationProbe(rejectFirstRegistration: true)
    let push = PushRegistrationController(
        profiles: RESTRepository(api: api), environment: .sandbox,
        notificationStatus: { .authorized }, requestDeviceToken: {}
    )
    let device = Data(repeating: 1, count: 32)
    await push.setAuthenticated(true)
    await push.receiveDeviceToken(device)
    #expect(push.message != nil)
    await push.refreshOnForeground()
    #expect(push.message == nil)
    await push.receiveDeviceToken(device)
    await push.refreshOnForeground()
    #expect(await api.completed == [.put, .put])
}

@MainActor
@Test("Foreground permission changes remove and restore a production installation only while signed in")
func foregroundPushPermissionChanges() async {
    let api = InstallationProbe()
    @MainActor final class Settings {
        var status: UNAuthorizationStatus = .authorized
        var tokenRequests = 0
    }
    let settings = Settings()
    let push = PushRegistrationController(
        profiles: RESTRepository(api: api), environment: .production,
        notificationStatus: { settings.status }, requestDeviceToken: { settings.tokenRequests += 1 }
    )
    await push.refreshOnForeground()
    await push.setAuthenticated(true)
    await push.receiveDeviceToken(Data(repeating: 4, count: 32))
    settings.status = .denied
    await push.refreshOnForeground()
    await push.refreshOnForeground()
    #expect(push.authorizationStatus == .denied)
    #expect(await api.completed == [.put, .delete])
    settings.status = .authorized
    await push.refreshOnForeground()
    #expect(await api.completed == [.put, .delete, .put])
    await push.setAuthenticated(false)
    await push.refreshOnForeground()
    #expect(settings.tokenRequests == 2)
    #expect(await api.completed == [.put, .delete, .put, .delete])
}

@MainActor
@Test("A slow permission check cannot undo a newer denial after returning from Settings")
func foregroundPushRejectsStalePermission() async throws {
    let api = InstallationProbe()
    let settings = DelayedNotificationSettings()
    let push = PushRegistrationController(
        profiles: RESTRepository(api: api), environment: .production,
        notificationStatus: { await settings.status() },
        requestDeviceToken: { Issue.record("Stale permission triggered APNs registration") }
    )
    await push.receiveDeviceToken(Data(repeating: 3, count: 32))
    let firstCheck = Task { await push.setAuthenticated(true) }
    let deadline = Date.now.addingTimeInterval(3)
    while settings.pending == nil, Date.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    let pending = try #require(settings.pending)
    await push.refreshOnForeground()
    pending.resume(returning: .authorized)
    await firstCheck.value
    #expect(push.authorizationStatus == .denied)
    #expect(await api.completed == [.delete])
}

@MainActor
@Test("Signing out drains an in-flight push registration before removing the device once")
func signOutDrainsPushRegistration() async throws {
    let api = InstallationProbe(suspendFirstRegistration: true)
    let push = PushRegistrationController(
        profiles: RESTRepository(api: api), environment: .sandbox,
        notificationStatus: { .authorized }, requestDeviceToken: {}
    )
    let device = Data(repeating: 1, count: 32)
    await push.setAuthenticated(true)
    let registration = Task { await push.receiveDeviceToken(device) }
    let deadline = Date.now.addingTimeInterval(3)
    while !(await api.isSuspended), Date.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    let suspended = await api.isSuspended
    try #require(suspended)

    // On the main actor this will run when setAuthenticated first suspends.
    let finish = Task { @MainActor in await api.finishRegistration() }
    await push.setAuthenticated(false)
    await finish.value
    await registration.value
    await push.setAuthenticated(false)
    await push.receiveDeviceToken(device)
    let signedOut = await api.completed
    #expect(signedOut == [.put, .delete])

    // A new account on this device must get its own registration. A duplicate
    // APNs callback for the same token should leave the registration alone.
    await push.setAuthenticated(true)
    await push.receiveDeviceToken(device)
    let switched = await api.completed
    #expect(switched == [.put, .delete, .put])
}

@MainActor
@Test("An old permission result cannot register a cached device after the next account denies access")
func stalePushPermissionAfterSignOut() async throws {
    let api = InstallationProbe()
    let settings = DelayedNotificationSettings()
    let push = PushRegistrationController(
        profiles: RESTRepository(api: api), environment: .sandbox,
        notificationStatus: { await settings.status() },
        requestDeviceToken: { Issue.record("Unexpected APNs registration") }
    )
    await push.receiveDeviceToken(Data(repeating: 2, count: 32))
    let oldSignIn = Task { await push.setAuthenticated(true) }
    let deadline = Date.now.addingTimeInterval(3)
    while settings.pending == nil, Date.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    let oldRequest = try #require(settings.pending)
    await push.setAuthenticated(false)
    await push.setAuthenticated(true)
    oldRequest.resume(returning: .authorized)
    await oldSignIn.value
    await push.receiveDeviceToken(Data(repeating: 3, count: 32))
    await push.setAuthenticated(false)
    let calls = await api.completed
    #expect(push.authorizationStatus == .denied)
    #expect(calls == [.delete, .delete])
}

@MainActor
private final class DelayedNotificationSettings {
    var pending: CheckedContinuation<UNAuthorizationStatus, Never>?

    func status() async -> UNAuthorizationStatus {
        if pending != nil { return .denied }
        return await withCheckedContinuation { pending = $0 }
    }
}

private actor InstallationProbe: APIClient {
    private var suspendFirstRegistration: Bool
    private var rejectFirstRegistration: Bool
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var completed: [HTTPMethod] = []
    var isSuspended: Bool { pending != nil }

    init(suspendFirstRegistration: Bool = false, rejectFirstRegistration: Bool = false) {
        self.suspendFirstRegistration = suspendFirstRegistration
        self.rejectFirstRegistration = rejectFirstRegistration
    }

    func send<Response>(_ request: APIRequest<Response>) async throws -> Response
        where Response: Decodable & Sendable
    {
        if request.key.method == .put, suspendFirstRegistration {
            suspendFirstRegistration = false
            await withCheckedContinuation { pending = $0 }
        }
        completed.append(request.key.method)
        if request.key.method == .put {
            let input = try JSONDecoder().decode(DeviceInstallationInput.self, from: #require(request.body))
            let data = try JSONSerialization.data(withJSONObject: [
                "deviceId": input.deviceID,
                "registered": !rejectFirstRegistration,
            ])
            rejectFirstRegistration = false
            return try JSONDecoder().decode(Response.self, from: data)
        }
        guard let response = EmptyResponse() as? Response else { throw APITransportError.invalidResponse }
        return response
    }

    func finishRegistration() {
        pending?.resume()
        pending = nil
    }
}
