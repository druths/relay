import SwiftUI
import UIKit

/// Home-screen quick actions (long-press the app icon): the first few
/// starred sessions, each opening that session.
@MainActor
@Observable
final class QuickActions {
    static let shared = QuickActions()

    /// iOS shows at most four app-defined shortcuts.
    static let maxItems = 4
    static let openSessionType = "io.titanforge.relay.open-session"
    private static let sessionIdKey = "session_id"

    /// A session a shortcut asked to open. RelayView opens it once the
    /// connection is up, then clears it — a cold launch from a shortcut
    /// arrives before the app has connected.
    var pendingSessionId: String?

    private init() {}

    /// Rebuild the shortcuts from the starred list (first four, in order).
    static func update(starred: [Session]) {
        UIApplication.shared.shortcutItems = starred.prefix(maxItems).map { session in
            let title = session.name?.isEmpty == false ? session.name! : "Untitled session"
            return UIApplicationShortcutItem(
                type: openSessionType,
                localizedTitle: title,
                localizedSubtitle: session.agentName,
                icon: UIApplicationShortcutIcon(systemImageName: "star.fill"),
                userInfo: [sessionIdKey: session.sessionId as NSString],
            )
        }
    }

    /// Returns true if the shortcut was one of ours.
    @discardableResult
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard item.type == Self.openSessionType,
              let id = item.userInfo?[Self.sessionIdKey] as? String
        else { return false }
        ActivityLog.shared.add("quick_action", context: ["session_id": id])
        pendingSessionId = id
        return true
    }
}

/// Routes shortcut launches to `QuickActions`. SwiftUI has no hook for
/// them, so the app delegate installs a scene delegate that does.
final class RelayAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions,
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(
            name: nil, sessionRole: connectingSceneSession.role,
        )
        config.delegateClass = RelaySceneDelegate.self
        return config
    }
}

final class RelaySceneDelegate: NSObject, UIWindowSceneDelegate {
    /// Cold launch from a shortcut.
    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions,
    ) {
        if let item = connectionOptions.shortcutItem {
            MainActor.assumeIsolated { _ = QuickActions.shared.handle(item) }
        }
    }

    /// Shortcut while the app is already running (or suspended).
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void,
    ) {
        let handled = MainActor.assumeIsolated { QuickActions.shared.handle(shortcutItem) }
        completionHandler(handled)
    }
}
