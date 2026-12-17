import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var projects: [Project] = []
    @Published var console = Console()
    @Published var building = false
    @Published var lastIPA: URL?
    @Published var shareIPA = false
    @Published var compilerStatus = "Not checked"
    @Published var sdkStatus = "Not installed"
    @Published var importing = false
    @Published var importMessage = ""
    @Published var notice: String?
    @Published var tab = 0
    @Published var builds: [BuildRecord] = BuildLibrary.load()
    @Published var currentRun: WorkflowRun?

    init() {
        Paths.prepare()
        if Paths.compilerLibrary != nil { _ = CompilerHost.shared.load() }
        refresh()
    }

    static func isSDKPath(_ name: String) -> Bool {
        let first = name.split(separator: "/").first.map(String.init) ?? ""
        return first.hasPrefix("iPhoneOS") && first.hasSuffix(".sdk")
    }

    /// If an SDK pack ended up in the project list (added with the + button), move it to its proper place.
    private func migrateMisplacedSDK() {
        let fm = FileManager.default
        for p in Project.all() {
            let kids = (try? fm.contentsOfDirectory(atPath: p.url.path)) ?? []
            if kids.contains(where: { Self.isSDKPath($0) }) {
                try? fm.removeItem(at: Paths.sdkRoot)
                try? fm.moveItem(at: p.url, to: Paths.sdkRoot)
            }
        }
        Paths.ensure(Paths.sdkRoot)
    }

    func refresh() {
        migrateMisplacedSDK()
        projects = Project.all()
        if let l = SDKLayout.locate() { sdkStatus = "Ready (\(l.sdk.lastPathComponent))" }
        else { sdkStatus = SDKLayout.problem().map { "Not installed: \($0)" } ?? "Not installed" }
        if Paths.compilerLibrary == nil { compilerStatus = "Missing from this app" }
        else if CompilerHost.shared.isLoaded { compilerStatus = "Loaded (ABI \(CompilerHost.shared.abiVersion))" }
        else { compilerStatus = "Present" }
    }

    func loadCompiler() {
        if let e = CompilerHost.shared.load() { compilerStatus = e; console.line(e) }
        else { compilerStatus = "Loaded (ABI \(CompilerHost.shared.abiVersion))" }
    }

    func build(_ p: Project) {
        guard !building else { return }
        building = true
        currentRun = nil
        tab = 1
        console.clear()
        let logURL = Paths.output.appendingPathComponent("last-build.log")
        try? FileManager.default.createDirectory(at: Paths.output, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logFile = try? FileHandle(forWritingTo: logURL)
        let sink = LogSink { [weak self] s in
            logFile?.write(Data((s.hasSuffix("\n") ? s : s + "\n").utf8))
            Task { @MainActor in self?.console.line(s) }
        }
        Task.detached {
            // Pull the newest commit first, so a build always reflects what is on GitHub.
            if let origin = Origins.load(p.url.lastPathComponent) {
                switch await GitHubSync.sync(p, origin: origin, log: { sink.log($0) }) {
                case .updated: Generator.refresh(p, log: sink)
                default: break
                }
            }
            do {
                let ipa = try BuildPipeline(project: p, log: sink).run()
                let rec = BuildLibrary.add(ipa: ipa, manifest: p.manifest, projectName: p.name)
                DispatchQueue.main.async {
                    self.lastIPA = rec.map { BuildLibrary.url(for: $0) } ?? ipa
                    self.builds = BuildLibrary.load()
                    self.shareIPA = true
                    self.building = false
                }
            } catch {
                sink.log("BUILD FAILED: \(error)")
                DispatchQueue.main.async { self.building = false }
            }
        }
    }

    /// Runs one explicit workflow+job (from the Workflows tab's "Run" button), rather than the "Build IPA" button's
    /// auto-pick of whichever job scores highest. `currentRun` is what WorkflowRunView watches live, step by step.
    func runWorkflow(_ p: Project, job: WorkflowJob) {
        guard !building else { return }
        building = true
        tab = 1
        console.clear()
        let run = WorkflowRun(job: job)
        currentRun = run
        let logURL = Paths.output.appendingPathComponent("last-build.log")
        try? FileManager.default.createDirectory(at: Paths.output, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logFile = try? FileHandle(forWritingTo: logURL)
        let sink = LogSink { [weak self] s in
            logFile?.write(Data((s.hasSuffix("\n") ? s : s + "\n").utf8))
            Task { @MainActor in
                self?.console.line(s)
                run.ingest(s)
            }
        }
        Task.detached {
            if let origin = Origins.load(p.url.lastPathComponent) {
                _ = await GitHubSync.sync(p, origin: origin, log: { sink.log($0) })
            }
            // Re-generate pinned to this exact workflow+job, instead of Generator.refresh's auto-pick.
            _ = PythonHost.shared.run(.shell("python3 -c 'import ioxgen; ioxgen.generate(\".\")'"), args: [], cwd: p.url,
                                       env: ["IOXCODE_WORKFLOW_FILE": job.file, "IOXCODE_WORKFLOW_JOB": job.jobId], log: sink)
            do {
                let ipa = try BuildPipeline(project: p, log: sink).run()
                let rec = BuildLibrary.add(ipa: ipa, manifest: p.manifest, projectName: p.name)
                await MainActor.run {
                    self.lastIPA = rec.map { BuildLibrary.url(for: $0) } ?? ipa
                    self.builds = BuildLibrary.load()
                    self.shareIPA = true
                    self.building = false
                    run.finish(success: true)
                }
            } catch {
                sink.log("BUILD FAILED: \(error)")
                await MainActor.run { self.building = false; run.finish(success: false, error: "\(error)") }
            }
        }
    }

    /// Imports a project folder or a .zip chosen in Files.
    func importProject(_ url: URL, origin: GitHubOrigin? = nil) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        fm.fileExists(atPath: url.path, isDirectory: &isDir)
        // An SDK pack is not a project: store it quietly in the background.
        if !isDir.boolValue, Zip.names(url).contains(where: { Self.isSDKPath($0) }) {
            importSDK(url, scoped: true)
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let name = url.deletingPathExtension().lastPathComponent
            let dest = Paths.projects.appendingPathComponent(name, isDirectory: true)
            try? fm.removeItem(at: dest)
            if isDir.boolValue { try fm.copyItem(at: url, to: dest) }
            else {
                try Zip.extract(url, to: dest)
                // a zip with a single top folder: hoist it
                let kids = try fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)
                if kids.count == 1, (try? kids[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    let tmp = dest.appendingPathExtension("tmp")
                    try fm.moveItem(at: kids[0], to: tmp)
                    try fm.removeItem(at: dest)
                    try fm.moveItem(at: tmp, to: dest)
                }
            }
            // GitHub wraps artifacts in a zip: if the only thing inside is another zip, unpack that one instead
            if !isDir.boolValue {
                let inner = (try? fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)) ?? []
                if inner.count == 1, inner[0].pathExtension.lowercased() == "zip" {
                    let tmp = dest.appendingPathExtension("inner")
                    try? fm.removeItem(at: tmp)
                    try Zip.extract(inner[0], to: tmp)
                    try fm.removeItem(at: dest)
                    try fm.moveItem(at: tmp, to: dest)
                    let kids2 = try fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)
                    if kids2.count == 1, (try? kids2[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                        let t2 = dest.appendingPathExtension("tmp")
                        try fm.moveItem(at: kids2[0], to: t2)
                        try fm.removeItem(at: dest)
                        try fm.moveItem(at: t2, to: dest)
                    }
                }
            }
            if let origin {
                Origins.save(origin, for: name)
                Task.detached { await GitHubSync.recordImport(name: name, folder: dest, origin: origin) }
            } else {
                // not imported from a link: find the repo in the background so Releases is ready when it is opened
                Task.detached { if let o = await GitHubOrigin.infer(from: dest) { Origins.save(o, for: name) } }
            }
            console.line("Imported project \(name)")
            notice = "Added \(name)"
            let proj = Project(url: dest)
            DispatchQueue.global(qos: .userInitiated).async {
                Generator.refresh(proj, log: nil)
                DispatchQueue.main.async { self.refresh() }
            }
        } catch { console.line("Import failed: \(error)"); notice = "Import failed: \(error)" }
        refresh()
    }

    /// Downloads a public GitHub repo (github.com/owner/repo, optionally /tree/<branch>) and imports it like a zip.
    func importGitHub(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "").split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0].lowercased() == "github.com" else { notice = "Paste a link like github.com/owner/repo"; return }
        let owner = parts[1]
        let repo = parts[2].replacingOccurrences(of: ".git", with: "")
        let branch: String? = (parts.count >= 5 && parts[3] == "tree") ? parts[4...].joined(separator: "/") : nil
        importing = true
        importMessage = "Downloading \(repo)…"
        Task {
            do {
                let ref = branch ?? "HEAD"
                let api = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/zipball/\(ref)")!
                var req = URLRequest(url: api)
                req.setValue("iOXcode", forHTTPHeaderField: "User-Agent")
                let (tmp, resp) = try await URLSession.shared.download(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else { throw NSError(domain: "GitHub", code: code, userInfo: [NSLocalizedDescriptionKey: code == 404 ? "Repo not found (is it public?)" : "GitHub answered \(code)"]) }
                let zip = FileManager.default.temporaryDirectory.appendingPathComponent("\(repo).zip")
                try? FileManager.default.removeItem(at: zip)
                try FileManager.default.moveItem(at: tmp, to: zip)
                await MainActor.run {
                    self.importing = false
                    self.importProject(zip, origin: GitHubOrigin(owner: owner, repo: repo, branch: branch))
                }
            } catch {
                await MainActor.run {
                    self.importing = false
                    self.console.line("GitHub import failed: \(error.localizedDescription)")
                    self.notice = "GitHub import failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func importSDK(_ url: URL, scoped useScope: Bool = true) {
        importing = true
        importMessage = "Unpacking…"
        let scoped = useScope && url.startAccessingSecurityScopedResource()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                // unpack next to the old pack and swap at the end, so a failed import keeps the SDK that worked
                let fm = FileManager.default
                let staging = Paths.sdkRoot.deletingLastPathComponent().appendingPathComponent("SDK.importing", isDirectory: true)
                try? fm.removeItem(at: staging)
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)
                try Zip.extract(url, to: staging) { i, n in
                    if i % 500 == 0 { DispatchQueue.main.async { self.importMessage = "Unpacking \(i) of \(n)" } }
                }
                // newer SDKs' .tbd stub files use a dotted target-qualifier syntax (e.g. "arm64e.x1-ios")
                // our bundled ld64.lld doesn't know; rewrite them once here rather than failing every link
                DispatchQueue.main.async { self.importMessage = "Checking SDK compatibility…" }
                let sdkRootInStaging = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil))?
                    .first { $0.lastPathComponent.hasSuffix(".sdk") } ?? staging
                _ = PythonHost.shared.run(.shell("python3 -c 'import ioxsdkfix; ioxsdkfix.run(\"\(sdkRootInStaging.path)\")'"), cwd: staging, log: nil)
                // compiled module caches remember the old SDK files' timestamps and would refuse to load
                try? fm.removeItem(at: Paths.caches.appendingPathComponent("ModuleCache", isDirectory: true))
                try? fm.removeItem(at: Paths.sdkRoot)
                try fm.moveItem(at: staging, to: Paths.sdkRoot)
                DispatchQueue.main.async { self.importMessage = "Done"; self.importing = false; self.refresh(); self.notice = "SDK pack stored" }
            } catch {
                DispatchQueue.main.async { self.importMessage = "Failed: \(error)"; self.importing = false }
            }
        }
    }

    func delete(_ p: Project) { try? FileManager.default.removeItem(at: p.url); Origins.remove(p.url.lastPathComponent); GitHubSync.forget(p.url.lastPathComponent); refresh() }

    func deleteBuild(_ r: BuildRecord) { BuildLibrary.remove(r); builds = BuildLibrary.load() }

    /// Downloads a release asset. An .ipa lands in the Builds tab; anything else is handed to the share sheet.
    func downloadAsset(_ asset: ReleaseAsset, release: GitHubRelease, origin: GitHubOrigin) async {
        do {
            let tmp = try await Releases.download(asset)
            if asset.name.lowercased().hasSuffix(".ipa") {
                BuildLibrary.addDownloaded(tmp, name: origin.repo, version: release.tag, fileName: asset.name)
                builds = BuildLibrary.load()
                notice = "Saved \(asset.name) to Builds"
            } else {
                lastIPA = tmp
                shareIPA = true
            }
        } catch { notice = "Download failed: \(error.localizedDescription)" }
    }
}
