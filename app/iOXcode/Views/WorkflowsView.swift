import SwiftUI

/// A repo's "Actions tab" equivalent: every workflow+job iOXcode found in .github/workflows, so you can run and
/// watch any one of them - not just whichever one "Build IPA" would auto-pick.
struct WorkflowsView: View {
    let project: Project
    @State private var jobs: [WorkflowJob] = []
    @State private var loading = true

    var body: some View {
        List {
            if loading {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden)
            } else if jobs.isEmpty {
                Text("No GitHub workflow in this repo builds something iOXcode recognizes.")
                    .font(.footnote).foregroundColor(.secondary)
            } else {
                ForEach(groupedByFile) { group in
                    Section(group.file) {
                        ForEach(group.jobs) { job in
                            NavigationLink(destination: WorkflowRunView(project: project, job: job)) { row(job) }
                        }
                    }
                }
            }
        }
        .navigationTitle("Workflows")
        .navigationBarTitleDisplayMode(.inline)
        .task { jobs = Workflows.list(for: project); loading = false }
        .refreshable { jobs = Workflows.list(for: project) }
    }

    private struct Group: Identifiable { var file: String; var jobs: [WorkflowJob]; var id: String { file } }

    private var groupedByFile: [Group] {
        var order: [String] = []
        var byFile: [String: [WorkflowJob]] = [:]
        for j in jobs {
            if byFile[j.file] == nil { order.append(j.file) }
            byFile[j.file, default: []].append(j)
        }
        return order.map { Group(file: $0, jobs: byFile[$0] ?? []) }
    }

    private func row(_ job: WorkflowJob) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "play.circle.fill").font(.title2).foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(job.jobName).font(.body.weight(.semibold))
                    if job.isDefault {
                        Text("default").font(.caption2.weight(.semibold)).foregroundColor(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2).background(Color.accentColor).clipShape(Capsule())
                    }
                }
                Text("\(job.steps.count) step\(job.steps.count == 1 ? "" : "s")" + (job.runsOn.isEmpty ? "" : " · runs-on: \(job.runsOn)"))
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
