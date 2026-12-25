import FiveQDomain
import Observation
import UIKit
import UserNotifications

@MainActor
@Observable
final class PushRegistrationController {
    private enum Installation: Equatable {
        case registered(String)
        case removed
    }

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private(set) var message: String?
    private var deviceToken: String?
    private var isAuthenticated = false
    private var sessionID = UUID()
    private var permissionCheckID = UUID()
    private var desiredInstallation: Installation?
    private var installationTask: Task<Void, Never>?

    private let profiles: any ProfileRepository
    private let environment: DeviceInstallationInput.Environment
    private let notificationStatus: @MainActor () async -> UNAuthorizationStatus
    private let requestDeviceToken: @MainActor () -> Void
    let deviceID: String

    init(
        profiles: any ProfileRepository,
        environment: DeviceInstallationInput.Environment,
        notificationStatus: @escaping @MainActor () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        },
        requestDeviceToken: @escaping @MainActor () -> Void = {
            UIApplication.shared.registerForRemoteNotifications()
        }
    ) {
        self.profiles = profiles
        self.environment = environment
        self.notificationStatus = notificationStatus
        self.requestDeviceToken = requestDeviceToken
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "fiveq.device-installation-id") {
            deviceID = existing
        } else {
            let generated = UUID().uuidString.lowercased()
            defaults.set(generated, forKey: "fiveq.device-installation-id")
            deviceID = generated
        }
    }

    func refreshOnForeground() async {
        // Returning from Settings can change permission. Never restart a
        // registration while Sign Out is still removing the installation.
        guard isAuthenticated else { return }
        await restoreIfAuthorized()
    }

    func restoreIfAuthorized() async {
        let id = sessionID
        let wasAuthenticated = isAuthenticated
        let checkID = UUID()
        permissionCheckID = checkID
        let status = await notificationStatus()
        guard permissionCheckID == checkID, sessionID == id,
              isAuthenticated == wasAuthenticated, !Task.isCancelled else { return }
        authorizationStatus = status
        if canRegister {
            requestDeviceToken()
            await upsertIfPossible()
        } else if status == .denied, isAuthenticated {
            await reconcile(.removed)
        }
    }

    func requestAuthorization() async {
        let id = sessionID
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
            guard sessionID == id else { return }
            message = granted ? nil : "Notifications are off."
            await restoreIfAuthorized()
        } catch {
            guard sessionID == id else { return }
            message = "Notification permission could not be requested."
        }
    }

    func setAuthenticated(_ authenticated: Bool) async {
        if authenticated {
            if !isAuthenticated {
                sessionID = UUID()
                desiredInstallation = nil
                authorizationStatus = .notDetermined
                isAuthenticated = true
            }
            await restoreIfAuthorized()
        } else if isAuthenticated {
            isAuthenticated = false
            message = nil
            await reconcile(.removed)
        } else {
            // Sign Out and the change in session state can both request detachment.
            await installationTask?.value
        }
    }

    func receiveDeviceToken(_ data: Data) async {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
        await upsertIfPossible()
    }

    func registrationFailed() {
        message = "This device could not register for push notifications."
    }

    private var canRegister: Bool {
        authorizationStatus == .authorized || authorizationStatus == .provisional
            || authorizationStatus == .ephemeral
    }

    private func upsertIfPossible() async {
        guard isAuthenticated, canRegister, let deviceToken else { return }
        await reconcile(.registered(deviceToken))
    }

    private func reconcile(_ desired: Installation) async {
        guard desired != desiredInstallation else {
            await installationTask?.value
            return
        }
        desiredInstallation = desired
        let id = sessionID
        let preceding = installationTask
        // A registration already sent to the server can finish after cancellation.
        // Let it settle before removing the device or registering another account.
        let operation = Task {
            await preceding?.value
            guard sessionID == id, desiredInstallation == desired else { return }
            do {
                switch desired {
                case .registered(let token):
                    try await profiles.registerDevice(DeviceInstallationInput(
                        deviceID: deviceID, deviceToken: token, environment: environment
                    ))
                case .removed:
                    try await profiles.removeDevice(deviceID: deviceID)
                }
                if sessionID == id, desiredInstallation == desired { message = nil }
            } catch {
                guard sessionID == id, desiredInstallation == desired else { return }
                desiredInstallation = nil
                if case .registered = desired {
                    message = "We’ll retry notifications when you return to 5Q."
                }
            }
        }
        installationTask = operation
        await operation.value
    }
}
