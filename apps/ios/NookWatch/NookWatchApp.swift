import SwiftUI

/// Nook on the Apple Watch: what needs you, at a glance, and your answer by voice (docs/COMPANION.md › Apple Watch).
@main
struct NookWatchApp: App {
    @StateObject private var client = WatchClient.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        WatchClient.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if UserDefaults.standard.string(forKey: "NookDemoShow") == "complications" {
                    WatchComplicationsDemo()
                } else {
                    WatchHomeView()
                }
                #else
                WatchHomeView()
                #endif
            }
            .environmentObject(client)
            .tint(Theme.iris)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await client.refresh() } }
        }
    }
}

/// Where a tap on the watch goes.
enum WatchRoute: Hashable {
    case session(String)
    case conversations
    case conversation(String)
    case inbox
    case chat(String)
}
