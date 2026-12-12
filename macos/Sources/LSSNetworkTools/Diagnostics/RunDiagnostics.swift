import AppKit
import Foundation
import Observation
import LSSCore

/// The app's side of the engine's run recorder (engine v1.2.253+).
///
/// The engine records every task into `<run>/diagnostics/` (see the "Run
/// diagnostics" block in `lss-network-tools.sh`): process samples, a script
/// trace, console output, network state and snapshots taken while a task is
/// over budget, silent, cancelled or reported stuck. The run directory is
/// root-owned; `diagnostics/requests` and `diagnostics/feedback` are sticky and
/// world-writable so this app, running as the logged-in user, can
///
/// * ask "did it work as intended?" after every task and store the answer as
///   `feedback/task-NN-<epoch>.json` (or, when the run has no writable feedback
///   folder — an older engine — under Application Support, exported with it);
/// * request a snapshot ("Looks Stuck") by creating `requests/stuck-<epoch>-<task>`,
///   which the recorder answers by writing the snapshot and deleting the file;
/// * export the whole run directory, diagnostics included, as one zip.
///
/// Nothing here goes through the privileged helper.
@MainActor
@Observable
final class RunDiagnostics {
    enum Verdict: String {
        case worked
        case didNotWork = "did_not_work"
    }

    /// A finished task still waiting for its answer.
    struct Pending: Identifiable, Equatable {
        let task: TaskID
        /// `success`, `completed_with_warnings`, `failed`, `cancelled`, …
        let outcome: String
        var id: TaskID { task }
    }

    enum SnapshotState: Equatable {
        case idle
        case requesting
        case saved
        case unavailable(String)
    }

    private(set) var runDirectory: URL?
    private(set) var pending: [Pending] = []
    private(set) var answered: [TaskID: Verdict] = [:]
    private(set) var snapshot: SnapshotState = .idle
    /// The task whose answer was saved last (drives the short "Saved" note).
    private(set) var lastSaved: TaskID?
    private(set) var saveProblem: String?

    /// Real runs and fixture replays ask; report rebuilds and deletions do not.
    @ObservationIgnored private var recordsAnswers = false
    /// Only real runs write answers to disk (a replay points at fixtures).
    @ObservationIgnored private var writesFiles = false
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?

    // MARK: Lifecycle (driven by RunCoordinator)

    func reset(recordsAnswers: Bool, writesFiles: Bool) {
        snapshotTask?.cancel()
        snapshotTask = nil
        self.recordsAnswers = recordsAnswers
        self.writesFiles = writesFiles
        runDirectory = nil
        pending = []
        answered = [:]
        snapshot = .idle
        lastSaved = nil
        saveProblem = nil
    }

    func setRunDirectory(_ directory: URL) {
        runDirectory = directory
    }

    /// A task ended (done, failed, skipped by the engine, cancelled or
    /// interrupted): queue its question unless it was already answered.
    func taskFinished(_ task: TaskID, outcome: String) {
        guard recordsAnswers, answered[task] == nil, !pending.contains(where: { $0.task == task }) else { return }
        pending.append(Pending(task: task, outcome: outcome))
    }

    func record(_ verdict: Verdict, note: String, for item: Pending) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if writesFiles {
            do {
                try write(verdict: verdict, note: trimmed, item: item)
                saveProblem = nil
            } catch {
                saveProblem = "The answer could not be saved: \(error.localizedDescription)"
            }
        }
        answered[item.task] = verdict
        pending.removeAll { $0.task == item.task }
        lastSaved = item.task
    }

    func skip(_ item: Pending) {
        pending.removeAll { $0.task == item.task }
    }

    // MARK: Files

    var diagnosticsDirectory: URL? {
        runDirectory?.appending(path: "diagnostics", directoryHint: .isDirectory)
    }

    /// Where answers go: the run's own `diagnostics/feedback` when the engine
    /// created it, else Application Support (exported together with the run).
    private func feedbackDirectory() throws -> URL {
        let fileManager = FileManager.default
        if let shared = diagnosticsDirectory?.appending(path: "feedback", directoryHint: .isDirectory),
           fileManager.isWritableFile(atPath: shared.path(percentEncoded: false)) {
            return shared
        }
        guard let runDirectory else { throw CocoaError(.fileNoSuchFile) }
        let fallback = Self.fallbackFeedbackDirectory(for: runDirectory)
        try fileManager.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    nonisolated static func fallbackFeedbackDirectory(for runDirectory: URL) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appending(path: "LSS Network Tools/feedback", directoryHint: .isDirectory)
            .appending(path: runDirectory.lastPathComponent, directoryHint: .isDirectory)
    }

    private func write(verdict: Verdict, note: String, item: Pending) throws {
        let directory = try feedbackDirectory()
        let now = Date()
        var record: [String: Any] = [
            "task": item.task.rawValue,
            "title": item.task.title,
            "verdict": verdict.rawValue,
            "note": note,
            "outcome": item.outcome,
            "at": Self.timestampFormatter.string(from: now),
            "source": "macos-app",
            "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        ]
        // The recording session this answer belongs to (the newest one: the
        // run that just ran), so a continued run's summary does not pick up
        // answers about an earlier session's tasks.
        if let sessions = diagnosticsDirectory?.appending(path: "sessions", directoryHint: .isDirectory),
           let names = try? FileManager.default.contentsOfDirectory(atPath: sessions.path(percentEncoded: false)),
           let latest = names.filter({ !$0.hasPrefix(".") }).sorted().last {
            record["session"] = latest
        }
        let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
        let name = String(format: "task-%02d-%d.json", item.task.rawValue, Int(now.timeIntervalSince1970))
        try data.write(to: directory.appending(path: name), options: .atomic)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    // MARK: Looks Stuck

    /// Asks the recorder for a snapshot of what the engine is doing right now.
    func requestSnapshot(task: TaskID?) {
        guard snapshot != .requesting else { return }
        guard let requests = diagnosticsDirectory?.appending(path: "requests", directoryHint: .isDirectory),
              FileManager.default.isWritableFile(atPath: requests.path(percentEncoded: false)) else {
            showSnapshot(.unavailable("The installed command-line tool does not record runs yet (needs v1.2.253 or newer)."))
            return
        }
        let name = "stuck-\(Int(Date().timeIntervalSince1970))" + (task.map { "-\($0.rawValue)" } ?? "")
        let file = requests.appending(path: name)
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil) else {
            showSnapshot(.unavailable("The snapshot request could not be written."))
            return
        }
        snapshot = .requesting
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            let path = file.path(percentEncoded: false)
            // The recorder checks every 0.5 s and deletes the request once the
            // snapshot is written (a few seconds with lsof on many processes).
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return }
                if !FileManager.default.fileExists(atPath: path) {
                    self?.showSnapshot(.saved)
                    return
                }
            }
            try? FileManager.default.removeItem(atPath: path)
            self?.showSnapshot(.unavailable("The recorder did not answer; the run may have ended."))
        }
    }

    private func showSnapshot(_ state: SnapshotState) {
        snapshot = state
        snapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(state == .saved ? 4 : 8))
            if Task.isCancelled { return }
            self?.snapshot = .idle
        }
    }
}

/// Zips a run directory — results, reports, raw captures and `diagnostics/`,
/// plus answers the app had to keep under Application Support — onto the
/// Desktop, so the whole recording can be handed over in one file.
enum DiagnosticsExporter {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func hasRecording(_ runDirectory: URL) -> Bool {
        FileManager.default.fileExists(atPath: runDirectory.appending(path: "diagnostics/sessions").path(percentEncoded: false))
    }

    static func export(runDirectory: URL) async throws -> URL {
        let fallback = RunDiagnostics.fallbackFeedbackDirectory(for: runDirectory)
        return try await Task.detached(priority: .userInitiated) {
            try exportSync(runDirectory: runDirectory, fallbackFeedback: fallback)
        }.value
    }

    private static func exportSync(runDirectory: URL, fallbackFeedback: URL) throws -> URL {
        let fileManager = FileManager.default
        waitForRecorder(runDirectory)
        let desktop = fileManager.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let name = runDirectory.lastPathComponent
        let zip = desktop.appending(path: "lss-diagnostics-\(name)-\(formatter.string(from: Date())).zip")
        try? fileManager.removeItem(at: zip)

        let staging = fileManager.temporaryDirectory.appending(path: "lss-diagnostics-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }
        let copy = staging.appending(path: name, directoryHint: .isDirectory)
        // A copy first: unreadable stray files are skipped instead of failing
        // the whole archive, and app-side answers can be added.
        _ = try runDitto(["--norsrc", runDirectory.path(percentEncoded: false), copy.path(percentEncoded: false)])
        guard fileManager.fileExists(atPath: copy.path(percentEncoded: false)) else {
            throw Failure(message: "The run directory could not be read.")
        }
        if fileManager.fileExists(atPath: fallbackFeedback.path(percentEncoded: false)) {
            let target = copy.appending(path: "diagnostics/feedback-app", directoryHint: .isDirectory)
            try? fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try? runDitto([fallbackFeedback.path(percentEncoded: false), target.path(percentEncoded: false)])
        }
        let status = try runDitto(["-c", "-k", "--norsrc", "--keepParent", copy.path(percentEncoded: false), zip.path(percentEncoded: false)])
        guard status == 0, fileManager.fileExists(atPath: zip.path(percentEncoded: false)) else {
            throw Failure(message: "The archive could not be written to the Desktop (ditto exit \(status)).")
        }
        return zip
    }

    /// A run that has only just ended may still be writing its summary.
    private static func waitForRecorder(_ runDirectory: URL) {
        let sessions = runDirectory.appending(path: "diagnostics/sessions", directoryHint: .isDirectory)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: sessions.path(percentEncoded: false)),
              let latest = names.filter({ !$0.hasPrefix(".") }).sorted().last else { return }
        let done = sessions.appending(path: latest).appending(path: "recorder.done").path(percentEncoded: false)
        for _ in 0..<20 where !FileManager.default.fileExists(atPath: done) {
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    private static func runDitto(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
