import SwiftUI

/// Watching one run, the way GitHub's Actions run page shows it: an overall status, then each step with its own
/// status icon and an expandable slice of the log - backed by WorkflowRun, which is just the same log stream the
/// Builds tab's console already gets, parsed back into steps as it arrives.
struct WorkflowRunView: View {
    let project: Project
    let job: WorkflowJob
    @EnvironmentObject var model: AppModel
    @State private var expanded: Set<UUID> = []
    @State private var started = false
    @State private var busy = false

    var body: some View {
        Group {
            if let run = model.currentRun, run.job.id == job.id {
                content(run)
            } else if busy {
                VStack(spacing: 10) {
                    Image(systemName: "hourglass").font(.largeTitle).foregroundColor(.secondary)
                    Text("iOXcode is already building something else.\nWait for it to finish, then try again.")
                        .font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack { Spacer(); ProgressView("Starting…"); Spacer() }
            }
        }
        .navigationTitle(job.jobName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !started else { return }
            started = true
            if model.currentRun?.job.id == job.id { return }
            if model.building { busy = true; return }
            model.runWorkflow(project, job: job)
        }
    }

    private func content(_ run: WorkflowRun) -> some View {
        List {
            Section {
                HStack(spacing: 14) {
                    overallIcon(run)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(run.finished ? (run.succeeded ? "Success" : "Failed") : "Running…").font(.headline)
                        Text("\(job.workflowName) · \(job.file)").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            Section("Steps") {
                ForEach(run.steps) { step in
                    DisclosureGroup(isExpanded: binding(for: step.id)) {
                        if step.log.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("No output").font(.caption).foregroundColor(.secondary)
                        } else {
                            ScrollView(.horizontal) {
                                Text(step.log).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            icon(for: step.status)
                            Text(step.name).font(.subheadline).lineLimit(2)
                        }
                    }
                }
            }
            if let e = run.errorText {
                Section("Error") { Text(e).font(.footnote).foregroundColor(.red) }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { v in if v { expanded.insert(id) } else { expanded.remove(id) } })
    }

    @ViewBuilder private func overallIcon(_ run: WorkflowRun) -> some View {
        if !run.finished { ProgressView().controlSize(.large) }
        else if run.succeeded { Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundColor(.green) }
        else { Image(systemName: "xmark.circle.fill").font(.largeTitle).foregroundColor(.red) }
    }

    @ViewBuilder private func icon(for s: StepRun.Status) -> some View {
        switch s {
        case .pending: Image(systemName: "circle.dashed").foregroundColor(.secondary)
        case .running: ProgressView().controlSize(.small)
        case .success: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundColor(.red)
        case .skipped: Image(systemName: "arrow.uturn.forward.circle").foregroundColor(.secondary)
        }
    }
}
