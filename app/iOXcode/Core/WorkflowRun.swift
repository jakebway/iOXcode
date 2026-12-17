import Foundation

/// One step in a live run, shown the way GitHub's Actions run page shows them: a name, a status, and its own
/// slice of the log that you can expand.
struct StepRun: Identifiable {
    enum Status { case pending, running, success, failed, skipped }
    let id = UUID()
    var name: String
    var status: Status = .pending
    var log: String = ""
}

/// Turns the flat log a build pipeline already produces back into the structured, step-by-step view GitHub's own
/// Actions tab shows, by recognizing the same marker lines ioxgen/ioxsh already print ("-- step: NAME", "-- script:
/// NAME", "warning: step 'NAME' failed ...") - no changes needed to the pipeline or shell itself, since those lines
/// were always there, just never parsed back into anything but a scrolling console.
@MainActor
final class WorkflowRun: ObservableObject {
    let job: WorkflowJob
    @Published var steps: [StepRun]
    @Published var finished = false
    @Published var succeeded = false
    @Published var errorText: String?

    private var current = -1
    /// Index of the synthetic step that stands for the actual Xcode build (compiling/linking/packaging), which
    /// has no individually-named GitHub steps of its own - it's everything after "iOXcode takes over from here".
    private var xcodeBuildIndex: Int?

    init(job: WorkflowJob) {
        self.job = job
        self.steps = job.steps.map { StepRun(name: $0) }
    }

    func ingest(_ raw: String) {
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix("-- step skipped (if:") {
                if let r = line.range(of: "): ") { markSkipped(String(line[r.upperBound...])) ; continue }
            }
            if line.hasPrefix("-- step: ") { markRunning(String(line.dropFirst("-- step: ".count))); continue }
            if line.hasPrefix("warning: step '") { markFailed(fromWarning: line); continue }
            if line.contains("is the Xcode build: iOXcode takes over from here") { beginXcodeBuild(); continue }
            if line.hasPrefix("BUILD FAILED") { fail(line); continue }
            appendToCurrent(line)
        }
    }

    /// Call once the whole build finishes (success or thrown error) - whatever step was still "running" becomes
    /// its final state, same as how GitHub leaves the last step when a job ends.
    func finish(success: Bool, error: String? = nil) {
        if current >= 0, current < steps.count, steps[current].status == .running {
            steps[current].status = success ? .success : .failed
        }
        finished = true
        succeeded = success
        errorText = error
    }

    private func appendToCurrent(_ line: String) {
        guard current >= 0, current < steps.count, !line.isEmpty else { return }
        steps[current].log += line + "\n"
    }

    private func markRunning(_ name: String) {
        if current >= 0, current < steps.count, steps[current].status == .running { steps[current].status = .success }
        if let i = steps.firstIndex(where: { $0.name == name && $0.status == .pending }) {
            current = i
        } else {
            steps.append(StepRun(name: name))
            current = steps.count - 1
        }
        steps[current].status = .running
    }

    private func markSkipped(_ name: String) {
        if let i = steps.firstIndex(where: { $0.name == name && $0.status == .pending }) { steps[i].status = .skipped }
    }

    private func markFailed(fromWarning line: String) {
        // "warning: step 'NAME' failed (exit N). ..."
        guard let r1 = line.range(of: "warning: step '"), let r2 = line.range(of: "' failed", range: r1.upperBound..<line.endIndex) else { return }
        let name = String(line[r1.upperBound..<r2.lowerBound])
        if let i = steps.firstIndex(where: { $0.name == name }) { steps[i].status = .failed }
        appendToCurrent(line)
    }

    private func beginXcodeBuild() {
        if current >= 0, current < steps.count, steps[current].status == .running { steps[current].status = .success }
        let step = StepRun(name: "Xcode build", status: .running)
        steps.append(step)
        current = steps.count - 1
        xcodeBuildIndex = current
    }

    private func fail(_ line: String) {
        if let i = xcodeBuildIndex { steps[i].status = .failed } else if current >= 0 { steps[current].status = .failed }
        appendToCurrent(line)
    }
}
