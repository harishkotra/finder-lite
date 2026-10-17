import AppKit
import SwiftUI

enum AppMain {
    static func run() {
        FinderLiteApp.main()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        // Release the model first, or ggml's Metal device assert fires during process teardown.
        Engine.shared.shutdown()
    }
}

struct FinderLiteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var state = AppState()

    var body: some Scene {
        Window("Finder Lite", id: "main") {
            RootView()
                .environmentObject(state)
                .frame(minWidth: 760, minHeight: 520)
                .task { await state.bootstrap() }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

/// The one screen. It shows onboarding until there is a model and at least one folder, then it is
/// just a search box that also reports what the indexer is doing.
struct RootView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        Group {
            switch state.phase {
            case .needsModel, .downloading, .needsFolders:
                OnboardingView()
            case .ready:
                SearchView()
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
