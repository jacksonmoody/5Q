import FiveQDomain
import FiveQMedia
import Foundation
import UIKit
import UserNotifications

extension Notification.Name {
    static let fiveQDeepLinkReceived = Notification.Name("FiveQDeepLinkReceived")
}

enum FiveQBackground {
    static let bundleIdentifier = "jacksonmoody.FiveQ"
    static let uploadSessionIdentifier = "\(bundleIdentifier).uploads"
}

/// Each preparation owns its own finite grant. Expiration only releases the
/// grant so an upload already handed to the background URLSession can continue.
@MainActor
final class PublishPreparation {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private let endTask: @MainActor (UIBackgroundTaskIdentifier) -> Void

    init(
        begin: @MainActor (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier = {
            UIApplication.shared.beginBackgroundTask(withName: "Prepare 5Q video", expirationHandler: $0)
        },
        end: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    ) {
        endTask = end
        identifier = begin { [weak self] in self?.endBackgroundTime() }
    }

    func endBackgroundTime() {
        guard identifier != .invalid else { return }
        let task = identifier
        identifier = .invalid
        endTask(task)
    }
}

@MainActor
final class FiveQAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var uploadCoordinator: FiveQMedia.BackgroundUploadCoordinator?
    static var pushController: PushRegistrationController?
    private static var pendingDeepLinkURL: URL?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    static func consumePendingDeepLink() -> URL? {
        defer { pendingDeepLinkURL = nil }
        return pendingDeepLinkURL
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { await Self.pushController?.receiveDeviceToken(deviceToken) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        Self.pushController?.registrationFailed()
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == FiveQBackground.uploadSessionIdentifier else {
            completionHandler()
            return
        }
        guard let uploader = Self.uploadCoordinator else {
            completionHandler()
            return
        }
        Task {
            await uploader.installSystemCompletionHandler {
                completionHandler()
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .badge, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let url = Self.deepLinkURL(from: response.notification.request.content.userInfo) else {
            return
        }
        Self.pendingDeepLinkURL = url
        NotificationCenter.default.post(name: .fiveQDeepLinkReceived, object: url)
    }

    private static func deepLinkURL(from payload: [AnyHashable: Any]) -> URL? {
        for key in ["deepLink", "deeplink", "url"] {
            if let value = payload[key] as? String,
               let url = URL(string: value),
               FiveQRoute(url: url) != nil
            {
                return url
            }
        }
        return nil
    }
}
