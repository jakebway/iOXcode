import Foundation

struct GHWorkflow: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    let path: String
    let state: String
}

struct GHRun: Decodable, Identifiable, Hashable {
    let id: Int
    let status: String          // queued, in_progress, completed, waiting...
    let conclusion: String?     // success, failure, cancelled, skipped... (nil until completed)
    let htmlURL: URL
    let createdAt: Date
    let headBranch: String?
    let runNumber: Int

    enum CodingKeys: String, CodingKey {
        case id, status, conclusion
        case htmlURL = "html_url"
        case createdAt = "created_at"
        case headBranch = "head_branch"
        case runNumber = "run_number"
    }

    var finished: Bool { status == "completed" }
}

struct GHStep: Decodable, Identifiable, Hashable {
    let number: Int
    let name: String
    let status: String
    let conclusion: String?
    var id: Int { number }
}

struct GHJob: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    let status: String
    let conclusion: String?
    let steps: [GHStep]
    let htmlURL: URL?

    enum CodingKeys: String, CodingKey { case id, name, status, conclusion, steps; case htmlURL = "html_url" }
}

enum GitHubActionsError: LocalizedError {
    case noToken
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .noToken: return "Add a GitHub personal access token in Setup to run workflows from here."
        case .http(let code, let message): return message.isEmpty ? "GitHub answered \(code)." : message
        }
    }
}

/// Talks to GitHub's real Actions API, authenticated with the token from GitHubCredentials: lists a repo's
/// workflows, dispatches a run, and polls it. Running a workflow here means exactly what it means on github.com -
/// GitHub's own runners, GitHub's own repo secrets, GitHub's own status - not an on-device emulation of it.
enum GitHubActions {
    private static func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Data, Int) {
        guard let token = GitHubCredentials.load() else { throw GitHubActionsError.noToken }
        var req = URLRequest(url: URL(string: "https://api.github.com/" + path)!)
        req.httpMethod = method
        req.setValue("iOXcode", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func message(_ data: Data) -> String {
        ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String)
            ?? String(data: data, encoding: .utf8) ?? ""
    }

    private static func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    static func workflows(_ o: GitHubOrigin) async throws -> [GHWorkflow] {
        let (data, code) = try await request("GET", "repos/\(o.owner)/\(o.repo)/actions/workflows?per_page=50")
        guard code == 200 else { throw GitHubActionsError.http(code, message(data)) }
        struct Wrap: Decodable { let workflows: [GHWorkflow] }
        return try decoder().decode(Wrap.self, from: data).workflows
    }

    /// Triggers `workflow_dispatch`. The workflow's YAML must declare `on: workflow_dispatch` for this to work -
    /// GitHub answers 422 with a clear message when it doesn't, which is surfaced as-is.
    static func dispatch(_ o: GitHubOrigin, workflow: GHWorkflow, ref: String) async throws {
        let (data, code) = try await request("POST", "repos/\(o.owner)/\(o.repo)/actions/workflows/\(workflow.id)/dispatches", body: ["ref": ref])
        guard code == 204 else { throw GitHubActionsError.http(code, message(data)) }
    }

    static func runs(_ o: GitHubOrigin, workflow: GHWorkflow, perPage: Int = 10) async throws -> [GHRun] {
        let (data, code) = try await request("GET", "repos/\(o.owner)/\(o.repo)/actions/workflows/\(workflow.id)/runs?per_page=\(perPage)")
        guard code == 200 else { throw GitHubActionsError.http(code, message(data)) }
        struct Wrap: Decodable { let workflow_runs: [GHRun] }
        return try decoder().decode(Wrap.self, from: data).workflow_runs
    }

    static func jobs(_ o: GitHubOrigin, runId: Int) async throws -> [GHJob] {
        let (data, code) = try await request("GET", "repos/\(o.owner)/\(o.repo)/actions/runs/\(runId)/jobs")
        guard code == 200 else { throw GitHubActionsError.http(code, message(data)) }
        struct Wrap: Decodable { let jobs: [GHJob] }
        return try decoder().decode(Wrap.self, from: data).jobs
    }

    static func cancel(_ o: GitHubOrigin, runId: Int) async throws {
        let (data, code) = try await request("POST", "repos/\(o.owner)/\(o.repo)/actions/runs/\(runId)/cancel")
        guard code == 202 else { throw GitHubActionsError.http(code, message(data)) }
    }

    /// The branch to dispatch a workflow on: the one the project was imported from if we remembered one, otherwise
    /// the repo's default branch. (Written as its own function, not inlined with `??`, because `??`'s right-hand
    /// side is an autoclosure and Swift doesn't allow `await` inside one.)
    static func resolveRef(_ o: GitHubOrigin) async -> String {
        if let b = o.branch { return b }
        return await RepoInfo.fetch(o)?.branch ?? "main"
    }

    /// The dispatch endpoint doesn't hand back the run it created (a known GitHub API gap), so after dispatching,
    /// poll the workflow's run list for a new run that wasn't in `before` - that's the one that was just queued.
    static func waitForNewRun(_ o: GitHubOrigin, workflow: GHWorkflow, before: Set<Int>, timeout: TimeInterval = 20) async throws -> GHRun {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let r = try await runs(o, workflow: workflow, perPage: 5).first(where: { !before.contains($0.id) }) { return r }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        throw GitHubActionsError.http(0, "GitHub accepted the request but hasn't shown a new run yet - check the Actions tab on github.com.")
    }
}
