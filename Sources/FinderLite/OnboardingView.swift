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
                Text(state.activeModel.displayName)
                    .font(.headline)
                HStack(spacing: 16) {
                    Label(state.activeModel.humanSize, systemImage: "arrow.down.circle")
                    Label(state.activeModel.licence, systemImage: "checkmark.seal")
                    Label("text, markdown, code, PDFs", systemImage: "doc.text")
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                Text("Text and code only. No OCR, no audio, no video, so the download is a third of the size of the multimodal build. It is fetched once, from Hugging Face, and verified against a checksum. Other models are available in Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                switch state.phase {
                case .needsModel:
                    Button("Download \(state.activeModel.humanSize) model") { state.downloadModel() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                case .downloading:
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: state.downloadProgress)
                            .frame(maxWidth: 360)
                        Text("\(Int(state.downloadProgress * 100))% of \(state.activeModel.humanSize)")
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
                        Button(state.paused ? "Resume indexing" : "Start indexing") { state.startIndexing() }
                            .buttonStyle(.borderedProminent)
                            .disabled(state.indexing)
                    }
                }

                if let e = state.estimate {
                    EstimateBanner(estimate: e)
                }

                if state.indexing, let p = state.progress {
                    IndexProgressBar(progress: p,
                                     onPause: state.pauseRequested ? nil : { state.pauseIndexing() })
                    if state.pauseRequested {
                        Text("Pausing after the current file...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if state.paused {
                    Text("Paused at \((state.progress?.filesDone ?? 0).formatted()) of \((state.progress?.filesTotal ?? 0).formatted()) files. Press Resume to carry on.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var modelReady: Bool {
        state.modelState.isInstalled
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
                    Text("about \(Duration.short(eta)) left")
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

/// Says how much work a first pass is before the user commits to it. A silent hour long index is
/// the fastest way to make someone think the app has hung.
struct EstimateBanner: View {
    let estimate: AppState.IndexEstimate

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: estimate.isHeavy ? "exclamationmark.triangle.fill" : "clock")
                .foregroundStyle(estimate.isHeavy ? .orange : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(headline)
                    .font(.callout)
                    .fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill((estimate.isHeavy ? Color.orange : Color.secondary).opacity(0.12))
        )
    }

    private var headline: String {
        if estimate.files == 0 { return "No readable files found in those folders" }
        if estimate.isUpToDate { return "All \(estimate.files.formatted()) files are indexed" }
        let n = estimate.pending.formatted()
        if estimate.isHeavy {
            return "\(n) files to index. On this Mac that is roughly \(Duration.human(estimate.seconds)) for the first pass."
        }
        return "\(n) files to index, well under a minute."
    }

    private var detail: String {
        if estimate.files == 0 {
            return "Finder Lite reads text, Markdown, code and PDFs. Images, audio and video are out of scope."
        }
        if estimate.isUpToDate {
            return "Nothing to do right now. New and changed files are picked up when you press Index now."
        }
        var parts: [String] = []
        parts.append("Search works while it runs, and you can pause any time.")
        if estimate.isHeavy {
            parts.append("After the first pass only changed files are re-indexed.")
        }
        if !estimate.measured {
            parts.append("A rough estimate until this Mac has completed one pass.")
        }
        return parts.joined(separator: " ")
    }
}
