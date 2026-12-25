import BackgroundTasks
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
    static let continuedPrefix = "\(bundleIdentifier).publish."
    static let uploadSessionIdentifier = "\(bundleIdentifier).uploads"
}

/// A retry keeps the local job ID, but only its own launch may report progress.
@MainActor
final class PublishProgress {
    let identifier = FiveQBackground.continuedPrefix + UUID().uuidString.lowercased()
    private var systemProgress: Progress?
    var completedUnitCount: Int64 = 0 {
        didSet { systemProgress?.completedUnitCount = completedUnitCount }
    }

    func attach(_ progress: Progress, identifier: String) -> Bool {
        guard identifier == self.identifier, systemProgress == nil else { return false }
        systemProgress = progress
        progress.totalUnitCount = 100
        progress.completedUnitCount = completedUnitCount
        return true
    }
}

@MainActor
final class ContinuedProcessingRegistry {
    static let shared = ContinuedProcessingRegistry()

    private struct Registration {
        let progress: PublishProgress
        let onCancel: @MainActor () -> Void
        var task: BGContinuedProcessingTask?
    }

    private var registrations: [UUID: Registration] = [:]

    @discardableResult
    func submit(jobID: UUID, progress: PublishProgress, onCancel: @escaping @MainActor () -> Void) -> Bool {
        guard registrations[jobID] == nil else { return false }
        let identifier = progress.identifier
        // The launch handler inherits MainActor isolation. A nil queue would
        // invoke it on a background queue before the body can hop to MainActor.
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: .main
        ) { task in
            Task { @MainActor in
                guard let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                Self.shared.attach(continued, jobID: jobID)
            }
        }
        guard registered else { return false }
        registrations[jobID] = Registration(progress: progress, onCancel: onCancel)
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: "Publishing 5Q Video",
            subtitle: "Exporting and preparing your video"
        )
        request.strategy = .queue
        request.requiredResources = []
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            // Continued processing is an enhancement. A rejected submission
            // must not prevent an otherwise valid foreground export/upload.
            registrations.removeValue(forKey: jobID)
            return false
        }
    }

    func complete(jobID: UUID, success: Bool) {
        guard let registration = registrations.removeValue(forKey: jobID) else { return }
        if let task = registration.task {
            task.expirationHandler = nil
            task.setTaskCompleted(success: success)
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: registration.progress.identifier)
        }
    }

    private func attach(_ task: BGContinuedProcessingTask, jobID: UUID) {
        let identifier = task.identifier
        guard registrations[jobID]?.progress.attach(task.progress, identifier: identifier) == true else {
            task.setTaskCompleted(success: false)
            return
        }
        registrations[jobID]?.task = task
        task.expirationHandler = { @Sendable [weak self] in
            Task { @MainActor in
                guard let self, let current = self.registrations[jobID],
                      current.progress.identifier == identifier else { return }
                current.onCancel()
                self.complete(jobID: jobID, success: false)
            }
        }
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
