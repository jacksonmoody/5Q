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

@MainActor
final class ContinuedProcessingRegistry {
    static let shared = ContinuedProcessingRegistry()

    private var progressByJob: [UUID: Progress] = [:]
    private var taskByJob: [UUID: BGContinuedProcessingTask] = [:]
    private var cancellationByJob: [UUID: @MainActor () -> Void] = [:]

    @discardableResult
    func submit(jobID: UUID, progress: Progress, onCancel: @escaping @MainActor () -> Void) -> Bool {
        progressByJob[jobID] = progress
        cancellationByJob[jobID] = onCancel
        let identifier = FiveQBackground.continuedPrefix + UUID().uuidString.lowercased()
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: nil
        ) { task in
            Task { @MainActor in
                guard let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                Self.shared.attach(continued, jobID: jobID)
            }
        }
        guard registered else {
            progressByJob.removeValue(forKey: jobID)
            cancellationByJob.removeValue(forKey: jobID)
            return false
        }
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
            progressByJob.removeValue(forKey: jobID)
            cancellationByJob.removeValue(forKey: jobID)
            return false
        }
    }

    func complete(jobID: UUID, success: Bool) {
        taskByJob.removeValue(forKey: jobID)?.setTaskCompleted(success: success)
        progressByJob.removeValue(forKey: jobID)
        cancellationByJob.removeValue(forKey: jobID)
    }

    private func attach(_ task: BGContinuedProcessingTask, jobID: UUID) {
        guard let progress = progressByJob[jobID] else {
            task.setTaskCompleted(success: false)
            return
        }
        taskByJob[jobID] = task
        task.progress.addChild(progress, withPendingUnitCount: 100)
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.cancellationByJob[jobID]?()
                self?.complete(jobID: jobID, success: false)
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
