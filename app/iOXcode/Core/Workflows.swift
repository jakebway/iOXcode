import Foundation

/// One (workflow file, job) pair, the way GitHub's own Actions tab would list it - from ioxgen.list_workflows().
struct WorkflowJob: Decodable, Identifiable, Hashable {
    var file: String
    var jobId: String
    var jobName: String
    var workflowName: String
    var runsOn: String
    var steps: [String]
    var score: Int

    var id: String { file + "#" + jobId }
    /// Whether `Generator`'s plain auto-pick (used by the "Build IPA" button) would already choose this job on its own.
    var isDefault: Bool { score >= 5 }

    enum CodingKeys: String, CodingKey { case file, jobId, jobName, workflowName, runsOn, steps, score }
}

/// Reads a project's `.github/workflows/*.yml` through ioxgen, the same parser the build pipeline itself uses -
/// so what you see listed here always matches what iOXcode is actually able to run.
enum Workflows {
    static func list(for project: Project) -> [WorkflowJob] {
        guard PythonHost.shared.isAvailable else { return [] }
        let script = "import ioxgen, json\nprint(json.dumps(ioxgen.list_workflows(\".\")))\n"
        let r = PythonHost.shared.run(.shell(pyHeredoc(script)), cwd: project.url, log: nil)
        guard r.exitCode == 0, let data = extractJSON(r.message) else { return [] }
        return (try? JSONDecoder().decode([WorkflowJob].self, from: data)) ?? []
    }

    /// ioxsh's `python3` step doesn't take `-c` with embedded newlines well in all shells; a heredoc is unambiguous.
    private static func pyHeredoc(_ body: String) -> String {
        "python3 - <<'IOXCODE_PY'\n\(body)\nIOXCODE_PY\n"
    }

    /// The script's stdout may have other `note:`/log lines above the JSON (e.g. from PythonHost startup); the
    /// JSON is always the last line iOXgen itself prints, so take the last `[` that parses.
    private static func extractJSON(_ text: String) -> Data? {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("["), let d = s.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d)) != nil { return d }
        }
        return nil
    }
}
