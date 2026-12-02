import SwiftUI
import UserNotifications

@main
struct NookCompanionApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var client = CompanionClient.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(client)
                // A tap on a Live Activity opens its session; the Mac's QR code, scanned with the Camera app, opens the
                // app with the pairing link; a prompt link (nook://prompt?text=…) opens a new session with its text
                // filled in, never sent.
                .onOpenURL { url in
                    if let session = ActivityLink.session(from: url) {
                        client.openSession = session
                    } else if url.scheme == "nook", url.host == "usage" || url.host == "agents" {
                        // The usage and agent activity widgets: opening the app is all they ask.
                    } else if let prompt = PromptLink.parse(url: url) {
                        client.pendingPrompt = prompt
                    } else {
                        client.pair(link: url.absoluteString)
                    }
                }
                #if DEBUG
                .modifier(DemoCompactWindow())
                #endif
        }
        // A hardware keyboard's shortcuts (⌘N, ⌘[, ⌘], ⌘F, ⌘K, ⌘1…), listed when you hold ⌘ on an iPad.
        .commands { CompanionMenuCommands() }
    }
}

#if DEBUG
/// `-NookDemoCompact YES`: the app in a 375 pt wide column at a compact width, as an iPad shows it in Slide Over or a
/// narrow Split View, so the fallback to the phone's layout can be looked at in the Simulator.
private struct DemoCompactWindow: ViewModifier {
    func body(content: Content) -> some View {
        if UserDefaults.standard.bool(forKey: "NookDemoCompact") {
            content
                .environment(\.horizontalSizeClass, .compact)
                .frame(width: 375)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .background(Theme.smoke.ignoresSafeArea())
        } else {
            content
        }
    }
}
#endif

/// Receives the push token and what happens with notifications: a tap opens the session, the buttons answer an approval.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        Notifications.registerCategories()
        // A phone paired before relay pushes existed gets its push key for the notification extension now.
        PushKeyStore.sync(pairingKeys: PairingStore.load().macs.compactMap { $0.link?.key })
        Theme.applyBarAppearance()
        Task { @MainActor in LiveActivities.shared.start() }
        // Nook on the Apple Watch asks through this iPhone (`WatchBridge`).
        Task { @MainActor in WatchBridge.shared.start() }
        return true
    }

    /// The window's scene gets a delegate of its own, for the quick actions on the app's icon (`AppShortcut`).
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = ShortcutSceneDelegate.self
        return configuration
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in await CompanionClient.shared.registerPush(token: deviceToken) }
    }

    /// A push with content-available: look at the Mac again, so the list is current when you open the app.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await CompanionClient.shared.refresh()
        return .newData
    }

    /// No banner or sound for the session you are looking at: its screen already shows what changed.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let nook = notification.request.content.userInfo["nook"] as? [String: Any]
        let session = nook?["session"] as? String
        let visible = await MainActor.run { CompanionClient.shared.visibleSession }
        if let session, session == visible { return [.badge] }
        return [.banner, .sound, .badge]
    }

    /// A button goes to the Mac that sent the notification (`mac`, the pairing id), also when another Mac is active, from
    /// a cold start, and away from home (`CompanionClient.notificationAction`).
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let nook = response.notification.request.content.userInfo["nook"] as? [String: Any]
        let session = nook?["session"] as? String
        let item = nook?["item"] as? String
        let mac = nook?["mac"] as? String
        switch response.actionIdentifier {
        case PushCategory.actionAllow, PushCategory.actionDeny:
            guard let session, let item else { return }
            let request = CompanionRequest(op: .decide, session: session, item: item,
                                           allow: response.actionIdentifier == PushCategory.actionAllow)
            await CompanionClient.shared.notificationAction(request, mac: mac)
        case PushCategory.actionReply:
            // Your words to the agent, typed in the notification; nothing goes out empty.
            let text = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let session, !text.isEmpty else { return }
            await CompanionClient.shared.notificationAction(CompanionRequest(op: .send, session: session, text: text), mac: mac)
        default:
            // "Couldn't reach your Mac": a tap tries again what could not go.
            if nook?["retry"] as? Bool == true { await CompanionClient.shared.retryNotificationActions(mac: mac, quiet: false) }
            if let session { await MainActor.run { CompanionClient.shared.open(session: session, mac: mac) } }
        }
    }
}
