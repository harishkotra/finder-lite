import AppKit
import FinderLiteCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            ModelSettings()
                .tabItem { Label("Model", systemImage: "brain") }
            IndexSettings()
                .tabItem { Label("Indexing", systemImage: "folder") }
            ShortcutSettings()
                .tabItem { Label("Shortcut", systemImage: "command") }
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 580, height: 460)
    }
}

// MARK: - Model

struct ModelSettings: View {
    @EnvironmentObject private var state: AppState

    private var isCustom: Bool { state.settings.modelID == EmbeddingModel.customID }

    var body: some View {
        Form {
            Section("Embedding model") {
                Picker("Model", selection: Binding(
                    get: { state.settings.modelID },
                    set: { id in
                        state.update { s in
                            s.modelID = id
                            // Switching to a model with a different native width would otherwise
                            // keep the old dimension and quietly truncate every vector.
                            if let m = ModelRegistry.model(id: id) { s.dim = m.recommendedDim }
                        }
                    })) {
                    ForEach(ModelRegistry.builtIn) { model in
                        Text(model.displayName).tag(model.id)
                    }
                    Text("Custom GGUF file...").tag(EmbeddingModel.customID)
                }

                if isCustom {
                    HStack {
                        Text(state.settings.customModelPath.isEmpty
                             ? "No file chosen"
                             : AppState.abbreviate(state.settings.customModelPath))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(state.settings.customModelPath.isEmpty ? .secondary : .primary)
                        Spacer()
                        Button("Choose...") { chooseCustomModel() }
                    }
                }
            }

            Section("This model") {
                let model = state.activeModel
                LabeledContent("Download size", value: model.humanSize)
                LabeledContent("Dimensions", value: model.nativeDim > 0
                               ? "\(model.nativeDim)d native, storing \(state.settings.dim)d"
                               : "read from the file at load time")
                LabeledContent("Licence", value: model.licence)
                Text(model.verification)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Each model keeps its own index, so switching back does not mean indexing again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Weights") {
                switch state.modelState {
                case .installed(let url):
                    LabeledContent("Installed", value: AppState.abbreviate(url.path))
                    Button("Download again") { state.downloadModel() }
                case .missing:
                    Button("Download \(state.activeModel.humanSize)") { state.downloadModel() }
                case .corrupt(let why):
                    Text("The file on disk is not usable: \(why)")
                        .foregroundStyle(.orange)
                    Button("Download again") { state.downloadModel() }
                }
                if state.phase == .downloading {
                    ProgressView(value: state.downloadProgress) {
                        Text("Downloading, \(Int(state.downloadProgress * 100))%")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func chooseCustomModel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedFileTypes = ["gguf"]
        panel.message = "Pick an embedding GGUF file. Its dimension is read when it loads."
        if panel.runModal() == .OK, let url = panel.url {
            state.update { s in
                s.modelID = EmbeddingModel.customID
                s.customModelPath = url.path
            }
        }
    }
}

// MARK: - Indexing

struct IndexSettings: View {
    @EnvironmentObject private var state: AppState

    private var patterns: Binding<String> {
        Binding(get: { state.settings.excludePatterns.joined(separator: "\n") },
                set: { text in
                    state.update { s in
                        s.excludePatterns = text.split(separator: "\n").map(String.init)
                    }
                })
    }

    var body: some View {
        Form {
            Section("What gets indexed") {
                Toggle("Skip hidden files and folders", isOn: Binding(
                    get: { state.settings.skipHiddenFiles },
                    set: { v in state.update { $0.skipHiddenFiles = v } }))
                Stepper(value: Binding(
                    get: { state.settings.maxFileSizeMB },
                    set: { v in state.update { $0.maxFileSizeMB = v } }), in: 1...200) {
                    Text("Skip files larger than \(state.settings.maxFileSizeMB) MB")
                }
                Text("Text, Markdown, code and PDFs only. Images, audio and video are out of scope, which is what keeps this a small download.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Never index these folder names") {
                TextEditor(text: patterns)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 90)
                Button("Reset to defaults") {
                    state.update { $0.excludePatterns = AppSettings.defaultExcludes }
                }
            }

            Section("Index") {
                Stepper(value: Binding(
                    get: { state.settings.dim },
                    set: { v in state.update { $0.dim = v } }), in: 128...768, step: 128) {
                    Text("Store \(state.settings.dim) dimensions")
                }
                Text("Smaller is a smaller index and the same ranking on these models. Changing it rebuilds the index.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Status", value: state.statusLine)
                HStack {
                    Button(state.paused ? "Resume indexing" : "Index now") { state.startIndexing() }
                        .disabled(state.indexing || state.folders.isEmpty)
                    Button("Clear index") { state.clearIndex() }
                        .disabled(state.indexing)
                }
                if let e = state.estimate, e.pending > 0 {
                    Text("\(e.pending.formatted()) of \(e.files.formatted()) files are waiting to be indexed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Shortcut

struct ShortcutSettings: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        Form {
            Section("Global shortcut") {
                Toggle("Turn the shortcut on", isOn: Binding(
                    get: { state.settings.hotkeyEnabled },
                    set: { v in state.update { $0.hotkeyEnabled = v } }))
                HotKeyRecorder()
                    .disabled(!state.settings.hotkeyEnabled)
                if let problem = state.hotKeyProblem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("Press the shortcut anywhere to bring Finder Lite forward. It uses no special permission, so nothing to grant.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Search") {
                Stepper(value: Binding(
                    get: { state.settings.resultsPerSearch },
                    set: { v in state.update { $0.resultsPerSearch = v } }), in: 1...100) {
                    Text("Show \(state.settings.resultsPerSearch) results")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Click, press the keys, done. A local monitor is enough because the AppSettings window is frontmost
/// while recording, and it needs no Accessibility permission.
struct HotKeyRecorder: View {
    @EnvironmentObject private var state: AppState
    @State private var recording = false
    @State private var monitor: Any?

    private var shown: String {
        HotKeySpec.parse(state.settings.hotkey)?.symbols ?? state.settings.hotkey
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(recording ? "Press keys now" : shown) {
                recording ? stop() : start()
            }
            .frame(minWidth: 130)
            Button("Reset") {
                state.update { $0.hotkey = "cmd+shift+space" }
            }
            if recording {
                Text("esc to cancel")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stop(); return nil }        // escape cancels
            if let spec = HotKeySpec.from(keyCode: event.keyCode, modifierFlags: event.modifierFlags) {
                state.update { $0.hotkey = spec.display }
                stop()
            }
            return nil                                           // swallow while recording
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }
}

// MARK: - General

struct GeneralSettings: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Open at login", isOn: Binding(
                    get: { state.settings.launchAtLogin },
                    set: { v in state.update { $0.launchAtLogin = v } }))
                Text("Needs Finder Lite to live in /Applications. If macOS refuses, the switch goes back off and says why.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("How it shows up") {
                Toggle("Show the menu bar icon", isOn: Binding(
                    get: { state.settings.showInMenuBar },
                    set: { v in
                        state.update { s in
                            s.showInMenuBar = v
                            // Turning off both leaves no way back to the app, so the dock icon stays.
                            if !v { s.showDockIcon = true }
                        }
                    }))
                Toggle("Show the Dock icon", isOn: Binding(
                    get: { state.settings.showDockIcon },
                    set: { v in state.update { $0.showDockIcon = v } }))
                .disabled(!state.settings.showInMenuBar)
                Text("With the Dock icon off, Finder Lite runs from the menu bar alone, the way a search app should.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Folders") {
                if state.folders.isEmpty {
                    Text("No folders indexed yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.folders, id: \.self) { path in
                        HStack {
                            Text(AppState.abbreviate(path))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Remove") { state.askToRemoveFolder(path) }
                                .disabled(state.indexing)
                        }
                    }
                }
                Button("Add folders...") { state.addFolders() }
            }
        }
        .formStyle(.grouped)
    }
}
