import FinderLiteCore
import SwiftUI

/// First run: consent to the model download, then choose folders. Three steps, nothing else.
struct OnboardingView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Finder Lite")
                    .font(.system(size: 30, weight: .semibold))
                Text("Search your Mac by what is in the file, not what it is called. Everything stays on this machine.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            modelCard
            folderCard

            if let error = state.errorMessage {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: 720, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var modelCard: some View {
        Card(title: "1. The search model", done: modelReady) {
            VStack(alignment: .leading, spacing: 10) {
                Text(ModelSpec.displayName)
                    .font(.headline)
                HStack(spacing: 16) {
                    Label(ModelSpec.humanSize, systemImage: "arrow.down.circle")
                    Label("Apache 2.0", systemImage: "checkmark.seal")
                    Label("text, markdown, code, PDFs", systemImage: "doc.text")
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                Text("Text and code only. No OCR, no audio, no video, so the download is a third of the size of the multimodal build. It is fetched once, from Hugging Face, and verified against a checksum.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                switch state.phase {
                case .needsModel:
                    Button("Download \(ModelSpec.humanSize) model") { state.downloadModel() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                case .downloading:
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: state.downloadProgress)
                            .frame(maxWidth: 360)
                        Text("\(Int(state.downloadProgress * 100))% of \(ModelSpec.humanSize)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                default:
                    Label("Installed and checksum verified", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout)
                }
            }
        }
    }

    private var folderCard: some View {
        Card(title: "2. Folders to index", done: !state.folders.isEmpty) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Pick folders. Nothing outside them is ever read. You can add or drop folders later.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if state.folders.isEmpty {
                    Text("No folders yet")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(state.folders, id: \.self) { path in
                        HStack {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text(path)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                state.removeFolder(path)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                HStack {
                    Button("Add folders") { state.addFolders() }
                        .disabled(state.phase == .needsModel || state.phase == .downloading)
                    if !state.folders.isEmpty, modelReady {
                        Button("Start indexing") { state.startIndexing() }
                            .buttonStyle(.borderedProminent)
                            .disabled(state.indexing)
                    }
                }

                if state.indexing, let p = state.progress {
                    IndexProgressBar(progress: p, onPause: { state.pauseIndexing() })
                }
            }
        }
    }

    private var modelReady: Bool {
        if case .installed = ModelDownloader.state() { return true }
        return false
    }
}

struct Card<Content: View>: View {
    let title: String
    let done: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor)))
    }
}

struct IndexProgressBar: View {
    let progress: IndexProgress
    var onPause: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ProgressView(value: progress.fraction)
            HStack(spacing: 12) {
                Text("\(progress.filesDone.formatted())/\(progress.filesTotal.formatted()) files")
                Text("\(progress.chunksDone.formatted()) chunks")
                Text(String(format: "%.1f chunks/s", progress.chunksPerSecond))
                if let eta = progress.etaSeconds {
                    Text("about \(eta < 90 ? "\(Int(eta))s" : "\(Int(eta / 60))m") left")
                }
                Spacer()
                if let onPause {
                    Button("Pause", action: onPause)
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !progress.currentPath.isEmpty {
                Text(progress.currentPath)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.top, 4)
    }
}
