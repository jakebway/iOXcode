import SwiftUI

/// Entry point for a project's Workflows tile: works out the GitHub repo the same way ReleasesEntry does, then
/// shows its real GitHub Actions workflows.
struct WorkflowsEntry: View {
    let projectName: String
    @State private var origin: GitHubOrigin?
    @State private var searching = true
    @State private var text = ""
    @State private var bad = false

    var body: some View {
        Group {
            if let origin { WorkflowsView(origin: origin) }
            else if searching {
                VStack(spacing: 12) { ProgressView(); Text("Finding this project on GitHub…").foregroundColor(.secondary) }
            } else {
                Form {
                    Section {
                        TextField("github.com/owner/repo", text: $text).autocapitalization(.none).disableAutocorrection(true)
                        Button("Show workflows") {
                            if let o = GitHubOrigin.parse(text) { Origins.save(o, for: projectName); origin = o }
                            else { bad = true }
                        }
                    } header: { Text("Which GitHub repo is this?") } footer: {
                        Text(bad ? "That doesn't look like owner/repo or a GitHub link." : "iOXcode couldn't tell where this project came from. It is remembered after this.")
                    }
                }
            }
        }
        .navigationTitle("Workflows")
        .task {
            if let o = Origins.load(projectName) { origin = o; searching = false; return }
            let root = Paths.projects.appendingPathComponent(projectName, isDirectory: true)
            if let o = await GitHubOrigin.infer(from: root) { Origins.save(o, for: projectName); origin = o }
            searching = false
        }
    }
}

/// A repo's real GitHub Actions tab: every workflow GitHub itself knows about, each with its latest run's status.
/// Running one here dispatches it on GitHub's own runners and watches the real run - nothing is emulated on-device.
struct WorkflowsView: View {
    let origin: GitHubOrigin
    @State private var workflows: [GHWorkflow] = []
    @State private var latest: [Int: GHRun] = [:]
    @State private var loading = true
    @State private var error: String?
    @State private var dispatching: Int?
    @State private var freshRun: GHRun?
    @State private var freshWorkflow: GHWorkflow?

    var body: some View {
        List {
            if GitHubCredentials.load() == nil {
                Section {
                    Text("Add a GitHub personal access token in Setup to run workflows from here. Without one you can still open any workflow on github.com.")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            if loading {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden)
            } else if let error {
                Text(error).font(.footnote).foregroundColor(.red)
            } else if workflows.isEmpty {
                Text("This repo has no GitHub Actions workflows.").font(.footnote).foregroundColor(.secondary)
            } else {
                ForEach(workflows) { wf in
                    NavigationLink(destination: WorkflowRunsListView(origin: origin, workflow: wf)) { row(wf) }
                }
            }
        }
        .navigationTitle("Workflows")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .background(
            NavigationLink(isActive: Binding(get: { freshRun != nil }, set: { if !$0 { freshRun = nil } })) {
                if let freshRun, let freshWorkflow { WorkflowRunView(origin: origin, workflow: freshWorkflow, run: freshRun) }
            } label: { EmptyView() }
        )
    }

    private func load() async {
        loading = workflows.isEmpty
        do {
            workflows = try await GitHubActions.workflows(origin).filter { $0.state == "active" }
            await withTaskGroup(of: (Int, GHRun?).self) { group in
                for wf in workflows {
                    group.addTask { (wf.id, try? await GitHubActions.runs(origin, workflow: wf, perPage: 1).first) }
                }
                for await (id, run) in group { if let run { latest[id] = run } }
            }
        } catch { self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
        loading = false
    }

    private func row(_ wf: GHWorkflow) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(wf.name).font(.body.weight(.semibold))
                if let run = latest[wf.id] {
                    HStack(spacing: 5) {
                        badge(run)
                        Text("#\(run.runNumber) · \(run.headBranch ?? "")").font(.caption).foregroundColor(.secondary)
                    }
                } else {
                    Text("No runs yet").font(.caption).foregroundColor(.secondary)
                }
            }
            Spacer()
            if dispatching == wf.id {
                ProgressView()
            } else {
                Button { Task { await run(wf) } } label: { Image(systemName: "play.circle.fill").font(.title2) }
                    .buttonStyle(.plain).foregroundColor(.accentColor).disabled(dispatching != nil)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func badge(_ run: GHRun) -> some View {
        switch (run.status, run.conclusion) {
        case ("completed", "success"): Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case ("completed", "failure"): Image(systemName: "xmark.circle.fill").foregroundColor(.red)
        case ("completed", _): Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
        default: Image(systemName: "circle.dotted").foregroundColor(.orange)
        }
    }

    private func run(_ wf: GHWorkflow) async {
        dispatching = wf.id
        defer { dispatching = nil }
        do {
            let before = Set((try? await GitHubActions.runs(origin, workflow: wf, perPage: 5).map(\.id)) ?? [])
            let ref = origin.branch ?? (await RepoInfo.fetch(origin))?.branch ?? "main"
            try await GitHubActions.dispatch(origin, workflow: wf, ref: ref)
            let run = try await GitHubActions.waitForNewRun(origin, workflow: wf, before: before)
            freshWorkflow = wf
            freshRun = run
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }
}
