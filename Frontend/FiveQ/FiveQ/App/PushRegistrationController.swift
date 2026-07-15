import FiveQDomain
import Observation
import UIKit
import UserNotifications

@MainActor
@Observable
final class PushRegistrationController {
    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private(set) var message: String?
    private var deviceToken: String?
    private var isAuthenticated = false

    private let profiles: any ProfileRepository
    private let environment: DeviceInstallationInput.Environment
    let deviceID: String

    init(
        profiles: any ProfileRepository,
        environment: DeviceInstallationInput.Environment
    ) {
        self.profiles = profiles
        self.environment = environment
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "fiveq.device-installation-id") {
            deviceID = existing
        } else {
            let generated = UUID().uuidString.lowercased()
            defaults.set(generated, forKey: "fiveq.device-installation-id")
            deviceID = generated
        }
    }

    func restoreIfAuthorized() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
        if settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
        {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func requestAuthorization() async {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            authorizationStatus = settings.authorizationStatus
            guard granted else {
                message = "Notifications are off. In-app activity remains available."
                return
            }
            UIApplication.shared.registerForRemoteNotifications()
        } catch {
            message = "Notification permission could not be requested."
        }
    }

    func setAuthenticated(_ authenticated: Bool) async {
        isAuthenticated = authenticated
        if authenticated {
            await restoreIfAuthorized()
            await upsertIfPossible()
        } else {
            try? await profiles.removeDevice(deviceID: deviceID)
        }
    }

    func receiveDeviceToken(_ data: Data) async {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
        await upsertIfPossible()
    }

    func registrationFailed() {
        message = "This device could not register for push notifications."
    }

    private func upsertIfPossible() async {
        guard isAuthenticated, let deviceToken else { return }
        do {
            try await profiles.registerDevice(DeviceInstallationInput(
                deviceID: deviceID,
                deviceToken: deviceToken,
                environment: environment
            ))
            message = nil
        } catch {
            message = "Push registration will retry on the next launch."
        }
    }
}
