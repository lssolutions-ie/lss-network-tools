import AppKit
import SwiftUI
import LSSCore

/// "Did it work as intended?" for the oldest finished task without an answer.
/// It never holds the run up: the engine carries on with the next task while
/// the question waits, and unanswered questions stay until the run is dismissed.
struct VerdictCard: View {
    let diagnostics: RunDiagnostics

    var body: some View {
        if let item = diagnostics.pending.first {
            VerdictQuestion(diagnostics: diagnostics, item: item, remaining: diagnostics.pending.count - 1)
                .id(item.task)
        } else if let problem = diagnostics.saveProblem {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}

private struct VerdictQuestion: View {
    let diagnostics: RunDiagnostics
    let item: RunDiagnostics.Pending
    let remaining: Int

    @State private var explaining = false
    @State private var note = ""
    @FocusState private var noteFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: item.task.symbolName)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("Did \(item.task.rawValue). \(item.task.title) work as intended?")
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if remaining > 0 {
                    Text("\(remaining) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if explaining {
                TextField("What went wrong? (optional)", text: $note, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .focused($noteFocused)
                    .onSubmit(save)
                HStack(spacing: 8) {
                    Button("Save", action: save)
                        .keyboardShortcut(.defaultAction)
                    Button("Back") { explaining = false }
                }
            } else {
                HStack(spacing: 8) {
                    Button {
                        diagnostics.record(.worked, note: "", for: item)
                    } label: {
                        Label("Worked", systemImage: "hand.thumbsup")
                    }
                    Button {
                        explaining = true
                        noteFocused = true
                    } label: {
                        Label("Didn’t Work…", systemImage: "hand.thumbsdown")
                    }
                    Button("Skip") { diagnostics.skip(item) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("No answer for this task")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        .help("Saved with the run’s diagnostics, next to the recording of this task")
    }

    private func save() {
        diagnostics.record(.didNotWork, note: note, for: item)
    }
}

/// Header button while a run is active: asks the recorder for a detailed
/// snapshot of what the command-line tool is doing at this moment.
struct LooksStuckButton: View {
    let diagnostics: RunDiagnostics
    let task: TaskID?

    var body: some View {
        Button {
            diagnostics.requestSnapshot(task: task)
        } label: {
            switch diagnostics.snapshot {
            case .requesting:
                Label("Saving Snapshot…", systemImage: "camera.viewfinder")
            case .saved:
                Label("Snapshot Saved", systemImage: "checkmark.circle")
            case .idle, .unavailable:
                Label("Looks Stuck", systemImage: "camera.viewfinder")
            }
        }
        .disabled(diagnostics.snapshot == .requesting)
        .help("Saves what the tool is doing right now (processes, open connections, the script line it is on) with the run’s diagnostics")
    }
}

/// One short line under the header for a snapshot that could not be taken.
struct SnapshotNote: View {
    let diagnostics: RunDiagnostics

    var body: some View {
        if case .unavailable(let message) = diagnostics.snapshot {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}

/// Zips the run directory, diagnostics included, onto the Desktop and reveals it.
struct ExportDiagnosticsButton: View {
    let runDirectory: URL
    var iconOnly = false

    @State private var exporting = false
    @State private var failure: String?

    var body: some View {
        Button {
            exporting = true
            Task {
                do {
                    let zip = try await DiagnosticsExporter.export(runDirectory: runDirectory)
                    NSWorkspace.shared.activateFileViewerSelecting([zip])
                } catch {
                    failure = error.localizedDescription
                }
                exporting = false
            }
        } label: {
            if exporting {
                Label("Exporting…", systemImage: "archivebox")
            } else {
                Label("Export Diagnostics", systemImage: "archivebox")
            }
        }
        .disabled(exporting)
        .help(DiagnosticsExporter.hasRecording(runDirectory)
              ? "Export Diagnostics — zip this run with its recording onto the Desktop"
              : "Export Diagnostics — zip this run onto the Desktop (it has no recording: it ran before v1.2.253)")
        .alert("The diagnostics could not be exported", isPresented: Binding(
            get: { failure != nil },
            set: { if !$0 { failure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }
}

/// "Running… 2 min 05 s" on the running task's row, and a plain note once the
/// task is past its usual duration (`TaskID.expectedDuration`).
struct RunningTaskElapsed: View {
    let progress: TaskProgress

    var body: some View {
        if let started = progress.startedAt {
            TimelineView(.periodic(from: started, by: 1)) { context in
                let elapsed = context.date.timeIntervalSince(started)
                HStack(spacing: 6) {
                    Text(RunProgressBar.elapsedText(from: started, to: context.date))
                        .monospacedDigit()
                    if elapsed > progress.task.expectedDuration {
                        Text("longer than usual")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}
