import AppKit
import FinderLiteCore
import SwiftUI

enum AppMain {
    static func run() {
        FinderLiteApp.main()
    }
}

/// Brings the one window forward from outside a view, which is what the global shortcut needs.
/// A SwiftUI `Window` scene keeps a single instance, so the usual case is finding it and making it
/// key. If the user closed it, the menu bar's Open item is what recreates it.
func showMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    let windows = NSApp.windows.filter { $0.canBecomeMain && !($0 is NSPanel) }
    if let window = windows.first(where: { $0.identifier?.rawValue.contains("main") == true }) ?? windows.first {
        window.makeKeyAndOrderFront(nil)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A menu bar app should not disappear because its window was closed. Quit is in the menu bar
    /// item and in the app menu.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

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

        MenuBarExtra(isInserted: Binding(
            get: { state.settings.showInMenuBar },
            // On macOS 27 the MenuBarExtra controller re-sets this binding inside its own KVO
            // notification, even when the value did not change. Writing straight back into
            // `settings` here re-invalidates the view graph from within the graph update, which
            // re-sets the binding: an infinite loop that spins the main thread at full CPU and
            // starves the startup task. Deferring the write breaks the cycle, and the equality
            // guard in `update` makes the repeated write a no-op.
            set: { on in
                DispatchQueue.main.async { state.update { $0.showInMenuBar = on } }
            }
        )) {
            MenuBarMenu().environmentObject(state)
        } label: {
            Image(systemName: "magnifyingglass")
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView().environmentObject(state)
        }
    }
}

/// The menu bar item: what is indexed, the shortcut, and the three actions worth having there.
struct MenuBarMenu: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(state.menuBarSummary)
        Text("\(state.activeModel.displayName)")
        if state.settings.hotkeyEnabled, let spec = HotKeySpec.parse(state.settings.hotkey) {
            Text("Shortcut: \(spec.symbols)")
        }
        Divider()
        Button("Open Finder Lite") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        if state.indexing {
            Button("Pause indexing") { state.pauseIndexing() }
        } else {
            Button(state.paused ? "Resume indexing" : "Index now") { state.startIndexing() }
        }
        if let e = state.estimate, e.pending > 0 {
            Text("\(e.pending.formatted()) files waiting")
        }
        Divider()
        SettingsLink { Text("AppSettings...") }
        Divider()
        Button("Quit Finder Lite") { NSApp.terminate(nil) }
    }
}

/// Says, on the first screen, that the previous run died and where. A user who cannot find a crash
/// report in a folder can still read this line and pass it on, which is the whole point of it.
struct CrashBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text("The last run stopped unexpectedly")
                    .font(.callout)
                    .fontWeight(.medium)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.12)))
    }
}

/// The one screen. It shows onboarding until there is a model and at least one folder, then it is
/// just a search box that also reports what the indexer is doing.
struct RootView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            if let crash = state.previousCrash {
                CrashBanner(text: crash)
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
            }
            Group {
                switch state.phase {
                case .needsModel, .downloading, .needsFolders:
                    OnboardingView()
                case .ready:
                    SearchView()
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            CrashTrace.step("window: the main view appeared")
            // The shortcut's job is to bring this window forward, and only a live view can be
            // handed that job.
            state.onHotKey = { showMainWindow() }
        }
    }
}
