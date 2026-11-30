import Foundation

/// Reads a real Xcode project (project.pbxproj) and turns its first app target into a Manifest.
enum XcodeProjectReader {
    struct Result {
        var manifest: Manifest
        var root: URL
        var warnings: [String]
    }

    /// `KEY[sdk=iphoneos*][arch=arm64]`: the setting name and whether its conditions hold for a Release build of an iPhone app.
    static func splitCondition(_ key: String) -> (base: String, applies: Bool) {
        guard let first = key.firstIndex(of: "[") else { return (key, true) }
        let base = String(key[..<first])
        var applies = true
        var rest = key[first...]
        let values = ["sdk": "iphoneos", "arch": "arm64", "config": "Release", "variant": "normal"]
        while let open = rest.firstIndex(of: "["), let close = rest.firstIndex(of: "]"), open < close {
            let cond = String(rest[rest.index(after: open)..<close])
            let parts = cond.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                let pattern = "^" + NSRegularExpression.escapedPattern(for: parts[1]).replacingOccurrences(of: "\\*", with: ".*") + "$"
                let value = values[parts[0]] ?? ""
                if value.range(of: pattern, options: .regularExpression) == nil { applies = false }
            }
            rest = rest[rest.index(after: close)...]
        }
        return (base, applies)
    }

    static func findProject(in dir: URL) -> URL? {
        let fm = FileManager.default
        func scan(_ d: URL) -> URL? {
            let kids = (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? []
            return kids.first { $0.pathExtension == "xcodeproj" }
        }
        if let p = scan(dir) { return p }
        let kids = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for k in kids {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: k.path, isDirectory: &isDir), isDir.boolValue, k.pathExtension != "xcodeproj" {
                if let p = scan(k) { return p }
            }
        }
        return nil
    }

    static func read(projectDir: URL) -> Result? {
        guard let proj = findProject(in: projectDir) else { return nil }
        let root = proj.deletingLastPathComponent()
        guard let data = try? Data(contentsOf: proj.appendingPathComponent("project.pbxproj")),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let objects = plist["objects"] as? [String: [String: Any]] else { return nil }
        var warnings: [String] = []

        // parent map so that group paths can be resolved
        var parent: [String: String] = [:]
        for (id, o) in objects {
            let isa = o["isa"] as? String ?? ""
            if isa == "PBXGroup" || isa == "PBXVariantGroup" || isa == "XCVersionGroup" {
                for c in (o["children"] as? [String]) ?? [] { parent[c] = id }
            }
        }
        func resolve(_ id: String) -> String? {
            guard let o = objects[id] else { return nil }
            let path = o["path"] as? String
            let tree = o["sourceTree"] as? String ?? "<group>"
            switch tree {
            case "SOURCE_ROOT": return path ?? ""
            case "<group>":
                let base = parent[id].flatMap { resolve($0) } ?? ""
                guard let p = path else { return base }
                return base.isEmpty ? p : base + "/" + p
            default: return nil
            }
        }

        // build settings: project level, then target level (Release)
        // .xcconfig files: `KEY = value`, `#include "other"` / `#include? "other"`, `$(inherited)`; conditional keys
        // (`KEY[sdk=macosx*]`) are skipped.
        func parseXcconfig(_ rel: String, into out: inout [String: Any], depth: Int = 0) {
            guard depth < 8, let text = try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8) else { return }
            let dir = (rel as NSString).deletingLastPathComponent
            func join(_ a: String, _ b: String) -> String {
                let p = (a.isEmpty ? b : a + "/" + b)
                return (p as NSString).standardizingPath
            }
            for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
                var line = raw.trimmingCharacters(in: .whitespaces)
                if let r = line.range(of: "//") , !line.hasPrefix("#include"), !line.contains("://") { line = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
                if line.isEmpty || line.hasPrefix("//") { continue }
                if line.hasPrefix("#include") {
                    let parts = line.split(separator: "\"")
                    if parts.count >= 2 { parseXcconfig(join(dir, String(parts[1])), into: &out, depth: depth + 1) }
                    continue
                }
                guard let eq = line.firstIndex(of: "=") else { continue }
                var key = line[..<eq].trimmingCharacters(in: .whitespaces)
                if key.contains("[") {
                    let c = splitCondition(key)
                    if !c.applies { continue }          // e.g. KEY[sdk=macosx*] is not for an iPhone build
                    key = c.base
                }
                var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if value.contains("$(inherited)") || value.contains("${inherited}") {
                    let prev = (out[key] as? String) ?? ""
                    value = value.replacingOccurrences(of: "$(inherited)", with: prev).replacingOccurrences(of: "${inherited}", with: prev)
                }
                out[key] = value
            }
        }
        func settings(forList id: String?) -> [String: Any] {
            guard let id = id, let list = objects[id], let cfgs = list["buildConfigurations"] as? [String] else { return [:] }
            let all = cfgs.compactMap { objects[$0] }
            let pick = all.first { ($0["name"] as? String) == "Release" } ?? all.first
            var out: [String: Any] = [:]
            if let pick {
                if let ref = pick["baseConfigurationReference"] as? String, let rel = resolve(ref) {
                    parseXcconfig(rel, into: &out)
                } else if let anchor = pick["baseConfigurationReferenceAnchor"] as? String, let rel = pick["baseConfigurationReferenceRelativePath"] as? String,
                          let dir = resolve(anchor) {
                    parseXcconfig(dir.isEmpty ? rel : dir + "/" + rel, into: &out)
                }
            }
            let own = (pick?["buildSettings"] as? [String: Any]) ?? [:]
            for (k, v) in own where !k.contains("[") { out[k] = v }
            for (k, v) in own where k.contains("[") {      // conditional settings (KEY[sdk=iphoneos*]) win when they apply
                let c = splitCondition(k)
                if c.applies { out[c.base] = v }
            }
            return out
        }
        let projectObj = objects.first { ($0.value["isa"] as? String) == "PBXProject" }?.value
        func merged(_ target: [String: Any]) -> [String: Any] {
            var m = settings(forList: projectObj?["buildConfigurationList"] as? String)
            for (k, v) in settings(forList: target["buildConfigurationList"] as? String) { m[k] = v }
            return m
        }
        // an iPhone app: the SDK is iOS (or only an iOS deployment target is set). Multi-platform projects
        // such as NetNewsWire have a Mac app target too, and that one cannot be built here.
        func isIOS(_ t: [String: Any]) -> Bool {
            let m = merged(t)
            let sdk = (m["SDKROOT"] as? String ?? "").lowercased()
            let plats = (m["SUPPORTED_PLATFORMS"] as? String ?? "").lowercased()
            if sdk == "iphoneos" || plats.contains("iphoneos") { return true }
            if sdk == "macosx" || m["MACOSX_DEPLOYMENT_TARGET"] != nil { return false }
            return m["IPHONEOS_DEPLOYMENT_TARGET"] != nil || sdk.isEmpty
        }

        // pick the first application target, iOS ones first
        let targets = objects.filter { ($0.value["isa"] as? String) == "PBXNativeTarget" }
        let appTargets = targets.filter { ($0.value["productType"] as? String) == "com.apple.product-type.application" }
        let ordered = appTargets.sorted {
            let a = isIOS($0.value), b = isIOS($1.value)
            if a != b { return a }
            return ($0.value["name"] as? String ?? "") < ($1.value["name"] as? String ?? "")
        }
        guard let appTarget = ordered.first else { return nil }
        guard isIOS(appTarget.value) else { return nil }      // a macOS-only app has no IPA to build
        if appTargets.count > 1 { warnings.append("This project has \(appTargets.count) app targets; building \(appTarget.value["name"] as? String ?? "App").") }
        /// One target's Manifest from its build settings, phases and packages.
        func buildManifest(_ target: (key: String, value: [String: Any])) -> Manifest {
            let targetName = target.value["name"] as? String ?? "App"

            let bs = merged(target.value)

            func str(_ key: String) -> String? {
                if let s = bs[key] as? String { return s }
                if let a = bs[key] as? [String] { return a.joined(separator: " ") }
                return nil
            }
            let productName0 = (str("PRODUCT_NAME") ?? targetName)
            func expand(_ s: String) -> String {
                var out = s
                let vars: [String: String] = ["PRODUCT_NAME": productName0.replacingOccurrences(of: "$(TARGET_NAME)", with: targetName),
                                              "TARGET_NAME": targetName, "SRCROOT": ".", "PROJECT_DIR": ".",
                                              "inherited": "", "PRODUCT_NAME:rfc1034identifier": productName0.filter { $0.isLetter || $0.isNumber || $0 == "-" }]
                for (k, v) in vars {
                    out = out.replacingOccurrences(of: "$(\(k))", with: v).replacingOccurrences(of: "${\(k)}", with: v)
                }
                // anything else that is itself a build setting (often from an .xcconfig): $(ORGANIZATION_IDENTIFIER) etc.
                for _ in 0..<5 {
                    guard out.contains("$(") else { break }
                    var changed = false
                    let names: [String] = {
                        guard let re = try? NSRegularExpression(pattern: "\\$\\(([A-Za-z0-9_]+)\\)") else { return [] }
                        let ns = out as NSString
                        return re.matches(in: out, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
                    }()
                    for name in names {
                        if let v = str(name), !v.contains("$(\(name))") {
                            out = out.replacingOccurrences(of: "$(\(name))", with: v); changed = true
                        }
                    }
                    if !changed { break }
                }
                return out
            }

            var m = Manifest()
            let cleanName = expand(productName0).filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            m.name = cleanName.isEmpty ? "App" : cleanName
            if let n = str("INFOPLIST_KEY_CFBundleDisplayName") { m.displayName = expand(n) }
            m.bundleId = expand(str("PRODUCT_BUNDLE_IDENTIFIER") ?? "com.example.\(m.name.lowercased())")
            m.bundleId = m.bundleId.replacingOccurrences(of: "\\$\\([A-Za-z0-9_:]+\\)", with: "", options: .regularExpression)     // unset variables (e.g. a missing local override) are empty, as in Xcode
            if let v = str("MARKETING_VERSION") { m.version = expand(v) }
            if let v = str("CURRENT_PROJECT_VERSION") { m.build = expand(v) }
            if let v = str("IPHONEOS_DEPLOYMENT_TARGET") { m.minOS = expand(v) }
            if let f = str("TARGETED_DEVICE_FAMILY") {
                let fam = expand(f).split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 == 1 || $0 == 2 }
                if !fam.isEmpty { m.deviceFamily = fam }
            }
            if let v = str("SWIFT_VERSION") { do {
                    // -swift-version takes a language mode (4, 4.2, 5, 6); SWIFT_VERSION = 6.2 means mode 6
                    let ver = expand(v).trimmingCharacters(in: .whitespaces)
                    m.swiftVersion = ver == "4.2" ? "4.2" : String(ver.split(separator: ".").first ?? "5")
                } }
            if let h = str("SWIFT_OBJC_BRIDGING_HEADER") { m.bridgingHeader = expand(h).replacingOccurrences(of: "./", with: "") }
            switch str("SWIFT_OPTIMIZATION_LEVEL") ?? "" {
            case "-O", "-Ounchecked": m.optimization = "speed"
            case "-Osize": m.optimization = "size"
            default: m.optimization = "none"
            }
            if let f = str("INFOPLIST_FILE") { m.infoPlistFile = expand(f).replacingOccurrences(of: "./", with: "") }
            for (k, v) in bs where k.hasPrefix("INFOPLIST_KEY_") {
                let key = String(k.dropFirst("INFOPLIST_KEY_".count))
                // every value goes through (YES/NO, lists, *_Generation); BuildPipeline turns them into Info.plist values like Xcode
                if let s = v as? String, !s.isEmpty { m.infoPlist[key] = expand(s) }
                else if let a = v as? [String] { m.infoPlist[key] = a.map(expand).joined(separator: " ") }
            }
            var swiftSettings: [String: String] = [:]
            for k in bs.keys where k.hasPrefix("SWIFT_") { if let v = str(k) { swiftSettings[k] = v } }
            m.swiftFlags = SwiftSettings.flags(swiftSettings)
            m.swiftFlags += (str("OTHER_SWIFT_FLAGS") ?? "").split(separator: " ").map(String.init).filter { !$0.hasPrefix("$") && !$0.isEmpty }
            m.linkerFlags = []
            // OTHER_LDFLAGS: -lname, -framework Name, everything else is passed through
            var extraLibs: [String] = [], extraFrameworks: [String] = []
            do {
                let raw: String = expand(str("OTHER_LDFLAGS") ?? "")
                let pieces: [String] = raw.split(separator: " ").map { String($0) }
                var toks: [String] = []
                for piece in pieces {
                    if piece.isEmpty || piece == "$(inherited)" || piece == "-ObjC" { continue }
                    toks.append(piece)
                }
                var i = 0
                while i < toks.count {
                    let t = toks[i]
                    if t == "-framework", i + 1 < toks.count { extraFrameworks.append(toks[i + 1]); i += 2; continue }
                    if t.hasPrefix("-l") && t.count > 2 { extraLibs.append(String(t.dropFirst(2))) }
                    else if !t.hasPrefix("$") { m.linkerFlags.append(t) }
                    i += 1
                }
            }
            if (str("OTHER_LDFLAGS") ?? "").contains("-ObjC") { m.linkerFlags.append("-ObjC") }

            // build phases
            var swiftFiles: [String] = []
            var resources: [String] = []
            var frameworks: [String] = []
            var libs: [String] = []
            var libDirs: [String] = []
            var cSources: [String] = []
            var scripts: [BuildScript] = []
            var sawSources = false
            for phaseId in (target.value["buildPhases"] as? [String]) ?? [] {
                guard let phase = objects[phaseId], let isa = phase["isa"] as? String else { continue }
                if isa == "PBXSourcesBuildPhase" { sawSources = true }
                if isa == "PBXShellScriptBuildPhase", let text = phase["shellScript"] as? String {
                    let name = (phase["name"] as? String) ?? "Run Script"
                    let shell = (phase["shellPath"] as? String) ?? "/bin/sh"
                    let body = shell.contains("python") ? "python3 - <<'IOXCODE_PY'\n\(text)\nIOXCODE_PY\n" : text
                    scripts.append(BuildScript(name: name, script: body, afterCompile: sawSources))
                    continue
                }
                for bf in (phase["files"] as? [String]) ?? [] {
                    guard let buildFile = objects[bf] else { continue }
                    if buildFile["productRef"] != nil { continue }
                    guard let ref = buildFile["fileRef"] as? String, let fo = objects[ref] else { continue }
                    let name = (fo["path"] as? String) ?? (fo["name"] as? String) ?? ""
                    let ext = (name as NSString).pathExtension.lowercased()
                    switch isa {
                    case "PBXSourcesBuildPhase":
                        if ext == "swift", let p = resolve(ref) { swiftFiles.append(p) }
                        else if CCompiler.extensions.contains(ext), let p = resolve(ref) { cSources.append(p) }
                    case "PBXResourcesBuildPhase":
                        if (fo["isa"] as? String) == "PBXVariantGroup" {
                            // a localized file (Main.storyboard with Base.lproj/en.lproj variants): every variant is a resource
                            for c in (fo["children"] as? [String]) ?? [] { if let p = resolve(c) { resources.append(p) } }
                            continue
                        }
                        if let p = resolve(ref) { resources.append(p) }
                    case "PBXFrameworksBuildPhase":
                        let base = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
                        if ext == "framework" { frameworks.append(base) }
                        else if ext == "tbd" || ext == "dylib" { libs.append(base.hasPrefix("lib") ? String(base.dropFirst(3)) : base) }
                        else if ext == "a", let p = resolve(ref) {
                            libs.append(base.hasPrefix("lib") ? String(base.dropFirst(3)) : base)
                            libDirs.append((p as NSString).deletingLastPathComponent)
                        }
                    default: break
                    }
                }
            }
            // Folder-synced groups (Xcode 16+): every file in the folder belongs to the target, except listed exceptions.
            var syncedDirs: [String] = []
            var syncedExcludes: [String] = []
            let claimedGroupIds = Set((target.value["fileSystemSynchronizedGroups"] as? [String]) ?? [])
            for gid in claimedGroupIds {
                guard let g = objects[gid], let dir = resolve(gid) else { continue }
                syncedDirs.append(dir)
                for eid in (g["exceptions"] as? [String]) ?? [] {
                    guard let ex = objects[eid], (ex["target"] as? String) == nil || (ex["target"] as? String) == target.key else { continue }
                    for e in (ex["membershipExceptions"] as? [String]) ?? [] { syncedExcludes.append(dir + "/" + e) }
                }
            }
            if !syncedDirs.isEmpty {
                let fm = FileManager.default
                let ex = syncedExcludes.map { root.appendingPathComponent($0).standardizedFileURL.path }
                for d in syncedDirs {
                    let base = root.appendingPathComponent(d)
                    guard let en = fm.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
                    for case let u as URL in en {
                        if u.lastPathComponent.hasPrefix(".") { en.skipDescendants(); continue }
                        let path = u.standardizedFileURL.path
                        if ex.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { en.skipDescendants(); continue }
                        let rel = String(path.dropFirst(root.standardizedFileURL.path.count + 1))
                        if u.pathExtension == "swift" { swiftFiles.append(rel) }
                        else if CCompiler.extensions.contains(u.pathExtension.lowercased()) { cSources.append(rel) }
                    }
                }
                m.sources = syncedDirs
                m.excludes = syncedExcludes
                m.sourceResources = true
            }
            // A root group this target doesn't claim can still hand it individual files: an app extension's
            // own two source files can sit in a synced folder that belongs to no target's own
            // fileSystemSynchronizedGroups list at all, named one by one in a PBXFileSystemSynchronizedBuildFileExceptionSet
            // whose "target" field is this target (IceCubesApp's IceCubesNotifications/IceCubesShareExtension folders
            // work this way: the group itself is unclaimed, and each file's exception set assigns it directly).
            for (gid, g) in objects where (g["isa"] as? String) == "PBXFileSystemSynchronizedRootGroup" && !claimedGroupIds.contains(gid) {
                guard let dir = resolve(gid) else { continue }
                for eid in (g["exceptions"] as? [String]) ?? [] {
                    guard let ex = objects[eid], (ex["target"] as? String) == target.key else { continue }
                    for e in (ex["membershipExceptions"] as? [String]) ?? [] {
                        let rel = dir.isEmpty ? e : dir + "/" + e
                        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(rel).path) else { continue }
                        let ext = (e as NSString).pathExtension.lowercased()
                        if ext == "swift" { swiftFiles.append(rel) }
                        else if CCompiler.extensions.contains(ext) { cSources.append(rel) }
                    }
                }
            }

            // Swift packages that live inside the project folder (referenced by path)
            var localDirs: [String: String] = [:]      // relative dir -> Package.swift text
            func addLocal(_ rel: String) {
                let pkg = root.appendingPathComponent(rel).appendingPathComponent("Package.swift")
                if let t = try? String(contentsOf: pkg, encoding: .utf8) { localDirs[rel] = t }
            }
            // Xcode picks up every package inside a folder-synced group (NetNewsWire keeps ~20 under Modules/)
            for (id, o) in objects where (o["isa"] as? String) == "PBXFileSystemSynchronizedRootGroup" {
                guard let gdir = resolve(id) else { continue }
                let base = root.appendingPathComponent(gdir)
                if let subs = try? FileManager.default.contentsOfDirectory(atPath: base.path) {
                    for sub in subs.sorted() where !sub.hasPrefix(".") { addLocal(gdir.isEmpty ? sub : gdir + "/" + sub) }
                }
                addLocal(gdir)
            }
            for (id, o) in objects {
                if (o["isa"] as? String) == "XCLocalSwiftPackageReference", let rel = o["relativePath"] as? String { addLocal(rel) }
                else if (o["isa"] as? String) == "PBXFileReference", (o["lastKnownFileType"] as? String) == "wrapper", let rel = resolve(id) { addLocal(rel) }
            }

            // Swift packages: XCRemoteSwiftPackageReference + the products this target links
            var wanted: [String: [String]] = [:]     // package reference id -> product names
            for pid in (target.value["packageProductDependencies"] as? [String]) ?? [] {
                guard let dep = objects[pid], let pname = dep["productName"] as? String else { continue }
                if let pref = dep["package"] as? String { wanted[pref, default: []].append(pname) }
                else {
                    // the package that declares a library product of this name, else any package that mentions it
                    let declares = localDirs.filter { $0.value.range(of: "\\.library\\(\\s*name:\\s*\"\(pname)\"", options: .regularExpression) != nil }
                    let hit = declares.keys.sorted().first ?? localDirs.filter { $0.value.contains("\"\(pname)\"") }.keys.sorted().first
                    if let rel = hit { wanted["local:" + rel, default: []].append(pname) }
                }
            }
            var packages: [PackageRef] = []
            for (id, products) in wanted {
                if id.hasPrefix("local:") {
                    let rel = String(id.dropFirst(6))
                    let abs = root.appendingPathComponent(rel).standardizedFileURL.path
                    packages.append(PackageRef(name: (rel as NSString).lastPathComponent, url: abs, kind: "local", value: "", products: products))
                    continue
                }
                guard let o = objects[id] else { continue }
                if let rel = o["relativePath"] as? String {
                    let abs = root.appendingPathComponent(rel).standardizedFileURL.path
                    packages.append(PackageRef(name: (rel as NSString).lastPathComponent, url: abs, kind: "local", value: "", products: products))
                } else if let url = o["repositoryURL"] as? String {
                    var kind = "branch", value = "HEAD"
                    if let r = o["requirement"] as? [String: Any] {
                        switch r["kind"] as? String ?? "" {
                        case "upToNextMajorVersion": kind = "from"; value = r["minimumVersion"] as? String ?? ""
                        case "upToNextMinorVersion": kind = "minor"; value = r["minimumVersion"] as? String ?? ""
                        case "exactVersion": kind = "exact"; value = r["version"] as? String ?? ""
                        case "versionRange": kind = "from"; value = r["minimumVersion"] as? String ?? ""
                        case "branch": kind = "branch"; value = r["branch"] as? String ?? "HEAD"
                        case "revision": kind = "revision"; value = r["revision"] as? String ?? ""
                        default: break
                        }
                    }
                    packages.append(PackageRef(name: (url as NSString).lastPathComponent.replacingOccurrences(of: ".git", with: ""), url: url, kind: kind, value: value, products: products))
                }
            }
            m.packages = packages
            m.swiftFiles = swiftFiles
            m.cFiles = cSources
            if let d = str("GCC_PREPROCESSOR_DEFINITIONS") { m.cDefines = d.split(separator: " ").map(String.init).filter { !$0.contains("$") && !$0.isEmpty } }
            if let a = str("CLANG_ENABLE_OBJC_ARC") { m.objcArc = a != "NO" }
            m.scripts = scripts
            m.resources = resources
            m.frameworks = frameworks + extraFrameworks
            m.libraries = libs + extraLibs
            // library search paths from build settings
            var dirs = libDirs
            if let ls = str("LIBRARY_SEARCH_PATHS") {
                for d in ls.split(separator: " ") { let e = expand(String(d)).replacingOccurrences(of: "\"", with: ""); if !e.hasPrefix("$") { dirs.append(e) } }
            }
            m.libraryDirs = Array(Set(dirs)).sorted()
            return m
        }
        /// Framework and static-library targets that `t` depends on (through other such targets too), dependencies first.
        func localClosure(_ t: [String: Any], _ seen: inout Set<String>, _ out: inout [(key: String, value: [String: Any])]) {
            for depId in (t["dependencies"] as? [String]) ?? [] {
                guard let dep = objects[depId], let tid = dep["target"] as? String, let tt = objects[tid], !seen.contains(tid) else { continue }
                let type = tt["productType"] as? String ?? ""
                guard type == "com.apple.product-type.framework" || type == "com.apple.product-type.library.static", isIOS(tt) else { continue }
                seen.insert(tid)
                localClosure(tt, &seen, &out)
                out.append((key: tid, value: tt))
            }
        }
        func withLocalTargets(_ man: Manifest, _ t: (key: String, value: [String: Any])) -> Manifest {
            var result = man
            var seen = Set<String>()
            var list: [(key: String, value: [String: Any])] = []
            localClosure(t.value, &seen, &list)
            var built: [Manifest] = []
            for item in list {
                var x = buildManifest(item)
                x.productType = "framework"
                built.append(x)
            }
            result.localTargets = built
            return result
        }
        var m = withLocalTargets(buildManifest(appTarget), appTarget)
        // App extensions (widgets, share, intents, ...) that the app target embeds
        var skipped = Set<String>()
        for depId in (appTarget.value["dependencies"] as? [String]) ?? [] {
            guard let dep = objects[depId], let tid = dep["target"] as? String, let t = objects[tid],
                  (t["isa"] as? String) == "PBXNativeTarget" else { continue }
            let type = t["productType"] as? String ?? ""
            if type.hasPrefix("com.apple.product-type.app-extension") {
                guard isIOS(t) else { skipped.insert(t["name"] as? String ?? tid); continue }
                var e = withLocalTargets(buildManifest((key: tid, value: t)), (key: tid, value: t))
                e.productType = "app-extension"
                m.extensions.append(e)
            } else if type != "com.apple.product-type.framework" && type != "com.apple.product-type.library.static" {
                skipped.insert(t["name"] as? String ?? tid)
            }
        }
        if !skipped.isEmpty { warnings.append("Not built yet: \(skipped.sorted().joined(separator: ", ")).") }
        return Result(manifest: m, root: root, warnings: warnings)
    }
}
