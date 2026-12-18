import SwiftUI

/// A workflow's recent runs, the way GitHub's own workflow page lists them under "Run workflow".
struct WorkflowRunsListView: View {
    let origin: GitHubOrigin
    let workflow: GHWorkflow
    @State private var runs: [GHRun] = []
    @State private var loading = true
    @State private var error: String?
    @State private var dispatching = false
    @State private var freshRun: GHRun?

    var body: some View {
        List {
            Section {
                Button {
                    Task { await dispatch() }
                } label: {
                    HStack { if dispatching { ProgressView() } else { Image(systemName: "play.fill") }; Text("Run workflow") }
                }
                .disabled(dispatching)
            }
            if loading {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden)
            } else if let error {
                Text(error).font(.footnote).foregroundColor(.red)
            } else if runs.isEmpty {
                Text("No runs yet.").font(.footnote).foregroundColor(.secondary)
            } else {
                Section("Runs") {
                    ForEach(runs) { run in
                        NavigationLink(destination: WorkflowRunView(origin: origin, workflow: workflow, run: run)) { row(run) }
                    }
                }
            }
        }
        .navigationTitle(workflow.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .background(
            NavigationLink(isActive: Binding(get: { freshRun != nil }, set: { if !$0 { freshRun = nil } })) {
                if let freshRun { WorkflowRunView(origin: origin, workflow: workflow, run: freshRun) }
            } label: { EmptyView() }
        )
    }

    private func load() async {
        loading = runs.isEmpty
        do { runs = try await GitHubActions.runs(origin, workflow: workflow) }
        catch { self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
        loading = false
    }

    private func dispatch() async {
        dispatching = true
        defer { dispatching = false }
        do {
            let before = Set(runs.map(\.id))
            let ref = origin.branch ?? (await RepoInfo.fetch(origin))?.branch ?? "main"
            try await GitHubActions.dispatch(origin, workflow: workflow, ref: ref)
            freshRun = try await GitHubActions.waitForNewRun(origin, workflow: workflow, before: before)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    private func row(_ run: GHRun) -> some View {
        HStack {
            icon(run)
            VStack(alignment: .leading, spacing: 2) {
                Text("#\(run.runNumber) · \(run.headBranch ?? "")").font(.subheadline)
                Text(run.createdAt, style: .relative).font(.caption).foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder private func icon(_ run: GHRun) -> some View {
        switch (run.status, run.conclusion) {
        case ("completed", "success"): Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case ("completed", "failure"): Image(systemName: "xmark.circle.fill").foregroundColor(.red)
        case ("completed", _): Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
        default: Image(systemName: "circle.dotted").foregroundColor(.orange)
        }
    }
}
