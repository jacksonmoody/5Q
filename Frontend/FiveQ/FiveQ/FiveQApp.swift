//
//  FiveQApp.swift
//  FiveQ
//
//  Created by Jackson Moody on 7/13/26.
//

import FiveQMedia
import SwiftData
import SwiftUI

@main
struct FiveQApp: App {
    @UIApplicationDelegateAdaptor(FiveQAppDelegate.self) private var appDelegate
    private let dependencies: AppDependencies
    private let configurationError: String?

    init() {
        PlaybackObservationBootstrap.enable()
        do {
            let dependencies = try AppDependencies.production()
            self.dependencies = dependencies
            configurationError = nil
            FiveQAppDelegate.uploadCoordinator = dependencies.uploads
            FiveQAppDelegate.pushController = dependencies.push
        } catch {
            let fallback = try! AppDependencies.mock()
            dependencies = fallback
            configurationError = "Local storage or background services could not be initialized. \(error.localizedDescription)"
            FiveQAppDelegate.uploadCoordinator = fallback.uploads
            FiveQAppDelegate.pushController = fallback.push
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                dependencies: dependencies,
                configurationError: configurationError
            )
            .modelContainer(dependencies.persistence.container)
        }
    }
}
