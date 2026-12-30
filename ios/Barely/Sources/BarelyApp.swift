import SwiftUI
import UIKit

final class BarelyAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Register BGProcessingTask & BGAppRefreshTask during didFinishLaunching per Apple BGTaskScheduler requirements.
        BackgroundSyncScheduler.register()
        CloudSettings.migrateKeychainAccessibilityIfNeeded()
        return true
    }
}

@main
struct BarelyApp: App {
    @UIApplicationDelegateAdaptor(BarelyAppDelegate.self) private var appDelegate

    init() {
        // Prevent CFNetwork from duplicating downloaded blobs in an unbounded HTTP disk cache.
        let clearedKey = "barely_urlcache_cleared_v1"
        if !UserDefaults.standard.bool(forKey: clearedKey) {
            URLCache.shared.removeAllCachedResponses()
            UserDefaults.standard.set(true, forKey: clearedKey)
        }
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)

        Task.detached(priority: .background) {
            // Clean any abandoned temporary share or video transfer files from prior sessions.
            let tmp = FileManager.default.temporaryDirectory
            if let urls = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                for url in urls {
                    let name = url.lastPathComponent
                    if name.hasPrefix("barely-share-") || name.hasPrefix("barely-video-") {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            let isBackgroundLaunch = await MainActor.run {
                UIApplication.shared.applicationState == .background
            }
            if !isBackgroundLaunch {
                await BlobCache.shared.enforceLimits()
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            TimelineView()
                .preferredColorScheme(.dark)
        }
    }
}
