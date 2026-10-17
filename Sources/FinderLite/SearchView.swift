import FinderLiteCore
import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var state: AppState
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // Say what a pending first pass costs before it is started, not only while it runs.
            if !state.indexing, !state.paused, let e = state.estimate, e.isHeavy {
                VStack(alignment: .leading, spacing: 6) {
                    EstimateBanner(estimate: e)
                    HStack {
                        Button("Index now") { state.startIndexing() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Text("or search what is already indexed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor))
                Divider()
            }
            if state.indexing || state.paused {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        if state.paused {
                            Image(systemName: "pause.circle").foregroundStyle(.orange)
                            Text("Indexing paused at \((state.progress?.filesDone ?? 0).formatted()) of \((state.progress?.filesTotal ?? 0).formatted()) files. Search still works on what is indexed.")
                                .font(.caption)
                        } else {
                            ProgressView().controlSize(.small)
                            Text("Indexing in the background. Search works on what is already indexed.")
                                .font(.caption)
                        }
                        Spacer()
                        if state.paused {
                            Button("Resume") { state.startIndexing() }
                                .buttonStyle(.link)
                                .font(.caption)
                        } else if state.pauseRequested {
                            Text("pausing after this file...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Pause") { state.pauseIndexing() }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                    if let p = state.progress {
                        IndexProgressBar(progress: p)
                    }
                    if let e = state.estimate, e.isHeavy {
                        EstimateBanner(estimate: e)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor))
                Divider()
            }
            results
            Divider()
            footer
        }
        .onAppear { searchFocused = true }
        .alert("Remove this folder from the index?",
               isPresented: Binding(get: { state.pendingRemoval != nil },
                                    set: { if !$0 { state.cancelRemoval() } }),
               presenting: state.pendingRemoval) { _ in
            Button("Remove", role: .destructive) {
                if let path = state.pendingRemoval { state.removeFolder(path) }
            }
            Button("Cancel", role: .cancel) { state.cancelRemoval() }
        } message: { path in
            Text("Finder Lite will forget the files it indexed under \(AppState.abbreviate(path)). Nothing on disk is touched, and you can add the folder again later.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Describe what you are looking for", text: $state.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20))
                    .focused($searchFocused)
                    .onSubmit { state.runSearch() }
                if !state.query.isEmpty {
                    Button {
                        state.query = ""
                        state.hits = []
                        state.hasSearched = false
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 10) {
                Text(state.statusLine)
                if state.searching {
                    Text("searching...")
                } else if state.hasSearched {
                    Text(String(format: "%d results in %.0f ms", state.hits.count, state.searchMilliseconds))
                }
                Spacer()
                Text("all local, nothing leaves this Mac")
                    .foregroundStyle(.tertiary)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var results: some View {
        if state.hits.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: emptyIcon)
                    .font(.system(size: 34))
                    .foregroundStyle(.tertiary)
                Text(emptyHeadline)
                    .foregroundStyle(.secondary)
                Text(emptyHint)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(30)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(state.hits) { hit in
                        ResultRow(hit: hit,
                                  onOpen: { state.open(hit) },
                                  onReveal: { state.reveal(hit) })
                        Divider().padding(.leading, 18)
                    }
                }
            }
        }
    }

    /// With no folders indexed the usual "try describing it" hint is a dead end, so say what to do.
    private var emptyIcon: String {
        if state.folders.isEmpty { return "folder.badge.plus" }
        return state.hasSearched ? "questionmark.circle" : "text.magnifyingglass"
    }

    private var emptyHeadline: String {
        if state.folders.isEmpty { return "No folders are indexed yet." }
        return state.hasSearched ? "Nothing matched that." : "Try something you would never find by file name."
    }

    private var emptyHint: String {
        if state.folders.isEmpty {
            return "Add a folder and press Index now. Finder Lite reads text, Markdown, code and PDFs, and it all stays on this Mac."
        }
        return "\"the clause about pets\", \"retry a failed call with backoff\", \"what we decided about pricing\""
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button {
                state.addFolders()
            } label: {
                Label("Add folder", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.link)

            Button {
                state.startIndexing()
            } label: {
                Label(state.indexing ? "Indexing..." : (state.paused ? "Resume indexing" : "Index now"),
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.link)
            .disabled(state.indexing)

            if state.paused { Text("paused").foregroundStyle(.orange).font(.caption) }
            Spacer()
            if !state.folders.isEmpty {
                Menu {
                    ForEach(state.folders, id: \.self) { path in
                        Menu(AppState.abbreviate(path)) {
                            Button("Reveal in Finder") { state.revealFolder(path) }
                            Divider()
                            Button("Remove from index") { state.askToRemoveFolder(path) }
                        }
                    }
                } label: {
                    Label("\(state.folders.count) folders", systemImage: "folder")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 130)
                .disabled(state.indexing)
                .help(state.indexing ? "Pause indexing before changing folders" : "Manage indexed folders")
            }
        }
        .font(.callout)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}

struct ResultRow: View {
    let hit: SearchHit
    let onOpen: () -> Void
    let onReveal: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(hit.fileName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(String(format: "%.2f", hit.score))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Text(folderPath)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(hit.snippet)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if hovering {
                HStack(spacing: 6) {
                    Button("Open", action: onOpen).buttonStyle(.bordered).controlSize(.small)
                    Button {
                        onReveal()
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Reveal in Finder")
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .background(hovering ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.08) : .clear)
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { onOpen() }
    }

    private var folderPath: String {
        (hit.path as NSString).deletingLastPathComponent.replacingOccurrences(
            of: NSHomeDirectory(), with: "~")
    }

    private var icon: String {
        switch (hit.path as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "md", "markdown", "txt", "rst": return "doc.text"
        case "swift", "py", "js", "ts", "tsx", "jsx", "go", "rs", "rb", "java", "kt", "c", "h", "cpp", "sh", "sql":
            return "chevron.left.forwardslash.chevron.right"
        case "json", "yaml", "yml", "toml", "csv", "tsv", "xml": return "tablecells"
        default: return "doc"
        }
    }
}

extension AppState {
    func revealFolder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
