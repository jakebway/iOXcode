import SwiftUI

/// Watches one real GitHub Actions run, the way GitHub's own run page shows it: overall status, then each job
/// with its steps and their status - polled every few seconds while the run is in progress. A link at the bottom
/// opens the same run on github.com for full logs, re-run or cancel beyond what's shown here.
struct WorkflowRunView: View {
    let origin: GitHubOrigin
    let workflow: GHWorkflow
    @State var run: GHRun
    @State private var jobs: [GHJob] = []
    @State private var error: String?
    @State private var cancelling = false
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    overallIcon
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusText).font(.headline)
                        Text("\(workflow.name) · #\(run.runNumber) · \(run.headBranch ?? "")").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            if let error {
                Section("Error") { Text(error).font(.footnote).foregroundColor(.red) }
            }
            if jobs.isEmpty && !run.finished {
                HStack { Spacer(); ProgressView("Waiting for GitHub to start it…"); Spacer() }.listRowSeparator(.hidden)
            }
            ForEach(jobs) { job in
                Section(job.name) {
                    ForEach(job.steps) { step in
                        HStack(spacing: 10) { icon(step.status, step.conclusion); Text(step.name).font(.subheadline).lineLimit(2) }
                    }
                    if let url = job.htmlURL {
                        Link(destination: url) { Label("View full log for this job", systemImage: "doc.text") }.font(.caption)
                    }
                }
            }
            Section {
                Link(destination: run.htmlURL) { Label("Open on GitHub", systemImage: "safari") }
                if !run.finished {
                    Button(role: .destructive) { Task { await cancel() } } label: {
                        HStack { if cancelling { ProgressView() } else { Text("Cancel run") } }
                    }.disabled(cancelling)
                }
            }
        }
        .navigationTitle("Run #\(run.runNumber)")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh(); startPolling() }
        .onDisappear { pollTask?.cancel() }
    }

    private var statusText: String {
        switch (run.status, run.conclusion) {
        case ("completed", "success"): return "Success"
        case ("completed", "failure"): return "Failed"
        case ("completed", let c?): return c.capitalized
        case ("completed", nil): return "Completed"
        case ("queued", _): return "Queued"
        default: return "Running…"
        }
    }

    @ViewBuilder private var overallIcon: some View {
        switch (run.status, run.conclusion) {
        case ("completed", "success"): Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundColor(.green)
        case ("completed", "failure"): Image(systemName: "xmark.circle.fill").font(.largeTitle).foregroundColor(.red)
        case ("completed", _): Image(systemName: "minus.circle.fill").font(.largeTitle).foregroundColor(.secondary)
        default: ProgressView().controlSize(.large)
        }
    }

    @ViewBuilder private func icon(_ status: String, _ conclusion: String?) -> some View {
        switch (status, conclusion) {
        case ("completed", "success"): Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case ("completed", "failure"): Image(systemName: "xmark.circle.fill").foregroundColor(.red)
        case ("completed", "skipped"): Image(systemName: "arrow.uturn.forward.circle").foregroundColor(.secondary)
        case ("completed", _): Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
        case ("in_progress", _): ProgressView().controlSize(.small)
        default: Image(systemName: "circle.dashed").foregroundColor(.secondary)
        }
    }

    private func refresh() async {
        do {
            // The run object itself can go stale (status/conclusion); re-fetch it alongside its jobs.
            if let fresh = try await GitHubActions.runs(origin, workflow: workflow, perPage: 10).first(where: { $0.id == run.id }) { run = fresh }
            jobs = try await GitHubActions.jobs(origin, runId: run.id)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        guard !run.finished else { return }
        pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { return }
                await refresh()
                if run.finished { return }
            }
        }
    }

    private func cancel() async {
        cancelling = true
        defer { cancelling = false }
        do { try await GitHubActions.cancel(origin, runId: run.id); await refresh() }
        catch { self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
    }
}
