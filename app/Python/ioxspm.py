"""ioxspm: Swift Package Manager for iOXcode.

SwiftPM normally *runs* Package.swift to learn what a package contains. An iPhone app can't run code it just
compiled, so ioxspm reads the manifest instead: it parses the Package(...) declaration (the declarative part
every manifest has) and resolves the dependency graph itself, downloading packages from GitHub.

resolve(request_json_path) -> writes <work>/packages.json:
  {"modules": [{"name", "dir", "files": [...], "deps": [...], "cfiles": [...], "resources": [...], "flags": [...]}],
   "notes": [...]}
modules come out in build order (dependencies first).
"""
import io, json, os, re, shutil, ssl, sys, urllib.request, zipfile

# ---------------------------------------------------------------- Swift expression parser (just enough)

class Call:
    def __init__(self, name, args):
        self.name, self.args = name, args       # args: list of (label or None, value)
    def get(self, label, default=None):
        for k, v in self.args:
            if k == label:
                return v
        return default
    def positional(self):
        return [v for k, v in self.args if k is None]
    def __repr__(self):
        return "Call(%s, %r)" % (self.name, self.args)


class Member:
    def __init__(self, name):
        self.name = name
    def __repr__(self):
        return ".%s" % self.name


class Ident:
    def __init__(self, name):
        self.name = name
    def __repr__(self):
        return "Ident(%s)" % self.name


_TOKEN = re.compile(r'''
    (?P<ws>\s+|//[^\n]*|/\*.*?\*/)
  | (?P<str>"""(?:\\.|[^\\])*?"""|"(?:\\.|[^"\\])*")
  | (?P<num>\d+(?:\.\d+)*)
  | (?P<id>[A-Za-z_][A-Za-z0-9_]*)
  | (?P<op>\.\.\.|\.\.<|[()\[\]{},:.+\-*/<>=!?&|])
''', re.X | re.S)


def tokenize(src):
    out, i = [], 0
    while i < len(src):
        m = _TOKEN.match(src, i)
        if not m:
            i += 1
            continue
        i = m.end()
        kind = m.lastgroup
        if kind == "ws":
            continue
        out.append((kind, m.group(kind)))
    return out


def _unescape(s):
    if s.startswith('"""'):
        s = s[3:-3]
    else:
        s = s[1:-1]
    return s.replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\")


class Parser:
    def __init__(self, toks):
        self.t, self.i = toks, 0

    def peek(self, k=0):
        return self.t[self.i + k] if self.i + k < len(self.t) else (None, None)

    def eat(self, val=None):
        tok = self.peek()
        self.i += 1
        return tok

    def parse_expr(self):
        node = self.parse_primary()
        # binary operators (+ for array/string concatenation, ternaries are not supported)
        while self.peek()[1] in ("+",):
            self.eat()
            rhs = self.parse_primary()
            if isinstance(node, list) and isinstance(rhs, list):
                node = node + rhs
            elif isinstance(node, str) and isinstance(rhs, str):
                node = node + rhs
            else:
                node = Call("__concat__", [(None, node), (None, rhs)])
        return node

    def parse_primary(self):
        kind, val = self.peek()
        if kind == "str":
            self.eat()
            return _unescape(val)
        if kind == "num":
            self.eat()
            return val
        if val == "[":
            self.eat()
            items, is_dict = [], False
            if self.peek()[1] == ":":
                self.eat(); self.eat()
                return {}
            while self.peek()[1] not in ("]", None):
                v = self.parse_expr()
                if self.peek()[1] == ":":
                    self.eat(); is_dict = True
                    items.append((v, self.parse_expr()))
                else:
                    items.append(v)
                if self.peek()[1] == ",":
                    self.eat()
            self.eat()
            return dict(items) if is_dict else items
        if val == "(":
            self.eat()
            v = self.parse_expr()
            while self.peek()[1] not in (")", None):
                self.eat()
            self.eat()
            return v
        if val == ".":
            self.eat()
            name = self.eat()[1]
            node = self.parse_postfix(Member(name))
            return node
        if kind == "id":
            self.eat()
            if val in ("true", "false"):
                return val == "true"
            node = Ident(val)
            # Foo.bar, Foo(...)
            while self.peek()[1] == "." and self.peek(1)[0] == "id":
                self.eat()
                node = Ident(node.name + "." + self.eat()[1]) if isinstance(node, Ident) else node
            return self.parse_postfix(node)
        # anything else: skip a token
        self.eat()
        return None

    def parse_postfix(self, node):
        name = node.name if isinstance(node, (Member, Ident)) else None
        while True:
            if self.peek()[1] == "(" and name is not None:
                self.eat()
                args = []
                while self.peek()[1] not in (")", None):
                    label = None
                    if self.peek()[0] == "id" and self.peek(1)[1] == ":":
                        label = self.eat()[1]; self.eat()
                    args.append((label, self.parse_expr()))
                    if self.peek()[1] == ",":
                        self.eat()
                self.eat()
                node = Call(name, args)
                name = None
            elif self.peek()[1] == "." and self.peek(1)[0] == "id" and self.peek(2)[1] != "(" and isinstance(node, (Call, Member, Ident)):
                # .package(...).product trailing members: keep the call, drop the member chain
                self.eat(); self.eat()
            elif self.peek()[1] == "." and self.peek(1)[0] == "id" and self.peek(2)[1] == "(":
                # chained call like .define("X", .when(...)): treat as a new call on the same node
                self.eat()
                nxt = self.eat()[1]
                name = nxt
                continue
            else:
                break
        return node


def extract_package_call(src):
    """Finds `let package = Package(...)` / `Package(...)` and returns the parsed Call."""
    # collect simple `let name = "string"` constants so references can be resolved
    consts = {}
    for m in re.finditer(r'(?m)^\s*(?:let|var)\s+(\w+)\s*(?::\s*[^=\n]+)?=\s*', src):
        if re.match(r"(?:Package)?(?:\.init)?\(", src[m.end():m.end() + 16]):
            continue
        try:
            p = Parser(tokenize(src[m.end():m.end() + 200000]))
            val = p.parse_expr()
        except Exception:
            continue
        if isinstance(val, (str, list, Call)):
            consts[m.group(1)] = val
    idx = src.find("Package(")
    if idx < 0:
        # `let package: Package = .init(...)` (swift-png and others)
        m = re.search(r"(?m)^\s*(?:let|var)\s+package\s*(?::\s*Package)?\s*=\s*(?:Package)?\.init\(", src)
        if not m:
            return None, consts
        idx = m.end() - len(".init(")
        src = src[:idx] + "Package(" + src[idx + len(".init("):]
    toks = tokenize(src[idx:])
    p = Parser(toks)
    call = p.parse_expr()
    return call, consts


def _resolve_consts(node, consts, depth=0):
    if depth > 6:
        return node
    if isinstance(node, Ident) and node.name in consts:
        return _resolve_consts(consts[node.name], consts, depth + 1)
    if isinstance(node, list):
        return [_resolve_consts(x, consts, depth + 1) for x in node]
    if isinstance(node, Call):
        c = Call(node.name, [(k, _resolve_consts(v, consts, depth + 1)) for k, v in node.args])
        if c.name == "__concat__":
            a, b = c.args[0][1], c.args[1][1]
            if isinstance(a, list) and isinstance(b, list):
                return a + b
            if isinstance(a, str) and isinstance(b, str):
                return a + b
            return a if isinstance(a, list) else b
        return c
    return node


def as_list(x):
    return x if isinstance(x, list) else []


# ---------------------------------------------------------------- manifest model

def _name_of(x):
    return x.name if isinstance(x, (Member, Ident)) else x


def _setting_applies(call):
    """False when a setting carries .when(platforms: [...]) without iOS, or .when(configuration: .debug)."""
    for v in call.positional()[1:]:
        if isinstance(v, Call) and v.name == "when":
            pl = v.get("platforms")
            if pl is not None:
                names = [getattr(x, "name", None) for x in as_list(pl)]
                if "iOS" not in names:
                    return False
            cfg = v.get("configuration")
            if cfg is not None and getattr(cfg, "name", "") == "debug":
                return False
    return True


def _define_text(call):
    name = (call.positional() or [""])[0]
    if not isinstance(name, str):
        return None
    val = call.get("to")
    if isinstance(val, str):
        return "%s=%s" % (name, val)
    return name


def load_manifest(pkg_dir):
    path = os.path.join(pkg_dir, "Package.swift")
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8", errors="replace") as f:
        src = f.read()
    raw_src = src
    # drop #if blocks: keep the first branch (the normal one)
    src = re.sub(r"#if\b[^\n]*\n(.*?)(?:#else.*?)?#endif", lambda m: m.group(1), src, flags=re.S)
    call, consts = extract_package_call(src)
    if not isinstance(call, Call):
        return None
    call = _resolve_consts(call, consts)
    man = {"name": call.get("name") or os.path.basename(pkg_dir), "targets": [], "products": [], "deps": []}
    def _std(v, cxx):
        n = getattr(v, "name", None)
        m = re.match(r"(gnucxx|cxx|gnu|c)(\d+)$", n) if isinstance(n, str) else None
        if not m:
            return None
        return {"gnucxx": "gnu++", "cxx": "c++", "gnu": "gnu", "c": "c"}[m.group(1)] + m.group(2)
    tv = re.match(r"\s*//\s*swift-tools-version\s*:?\s*(\d+)(?:\.(\d+))?", src)
    man["toolsMajor"] = int(tv.group(1)) if tv else 5
    modes = []
    for key in ("swiftLanguageModes", "swiftLanguageVersions"):
        for v in as_list(call.get(key)):
            n = _name_of(v)
            mm = re.match(r"v?(\d+)", n) if isinstance(n, str) else None
            if mm:
                modes.append(int(mm.group(1)))
    # SwiftPM: the highest listed mode; without a list, the tools version decides (6.0 and later compile in Swift 6 mode)
    man["swiftMode"] = max(modes) if modes else (6 if man["toolsMajor"] >= 6 else 5)
    man["cStd"] = _std(call.get("cLanguageStandard"), False)
    man["cxxStd"] = _std(call.get("cxxLanguageStandard"), True)
    for prod in as_list(call.get("products")):
        if not isinstance(prod, Call):
            continue
        kind = prod.name
        if kind not in ("library", "executable"):
            continue
        pos = prod.positional()
        man["products"].append({"name": prod.get("name") or (pos[0] if pos else ""), "kind": kind,
                                "targets": [x for x in (as_list(prod.get("targets"))) if isinstance(x, str)]})
    for dep in as_list(call.get("dependencies")):
        if isinstance(dep, Call) and dep.name == "package":
            man["deps"].append(parse_dependency(dep))
    # dependencies added after the declaration: `package.dependencies += [ .package(...) ]` (swift-markdown, swift-argument-parser...)
    for m in re.finditer(r"\bpackage\.dependencies\s*\+=\s*\[", src):
        try:
            extra = _resolve_consts(Parser(tokenize(src[m.end() - 1:])).parse_expr(), consts)
        except Exception:
            continue
        for dep in as_list(extra):
            if not (isinstance(dep, Call) and dep.name == "package"):
                continue
            d = parse_dependency(dep)
            if d.get("local") and not os.path.isdir(os.path.normpath(os.path.join(pkg_dir, d["url"]))):
                continue        # the other branch of an `if SWIFTCI_USE_LOCAL_DEPS` check: a checkout we do not have
            if all(d["url"] != e["url"] for e in man["deps"]):
                man["deps"].append(d)
    for t in as_list(call.get("targets")):
        if not isinstance(t, Call):
            continue
        kind = t.name
        def _strs(v):
            return [x for x in as_list(v) if isinstance(x, str)]
        _p = t.get("path")
        td = {"kind": kind, "name": t.get("name"), "path": _p if isinstance(_p, str) else None, "sources": _strs(t.get("sources")) or None,
              "exclude": _strs(t.get("exclude")), "resources": [], "deps": [], "flags": [], "defines": [],
              "publicHeadersPath": (lambda v: v if isinstance(v, str) else None)(t.get("publicHeadersPath"))}
        for d in as_list(t.get("dependencies")):
            pd = parse_target_dep(d)
            if pd.get("traits") is not None and not (set(pd["traits"]) & default_traits(raw_src)):
                continue      # gated on a SwiftPM trait this package does not enable by default
            td["deps"].append(pd)
        for r in as_list(t.get("resources")):
            if isinstance(r, Call):
                td["resources"].append({"kind": r.name, "path": (r.positional() or [None])[0]})
        for s in as_list(t.get("swiftSettings")):
            if isinstance(s, Call) and s.name == "define":
                d = _define_text(s)
                if d and _setting_applies(s):
                    td["defines"].append(d)
            elif isinstance(s, Call) and s.name == "unsafeFlags":
                fl = (s.positional() or [[]])[0]
                td["flags"] += [x for x in fl if isinstance(x, str)]
            elif isinstance(s, Call) and s.name == "swiftLanguageMode" and _setting_applies(s):
                n = _name_of((s.positional() or [None])[0])
                mm = re.match(r"v?(\d+)", n) if isinstance(n, str) else None
                if mm:
                    td["swiftMode"] = int(mm.group(1))
            elif isinstance(s, Call) and s.name == "defaultIsolation" and _setting_applies(s):
                td["isolation"] = "MainActor" if "MainActor" in repr((s.positional() or [None])[0]) else "nonisolated"
            elif isinstance(s, Call) and s.name in ("enableUpcomingFeature", "enableExperimentalFeature") and _setting_applies(s):
                f = (s.positional() or [None])[0]
                if isinstance(f, str):
                    td.setdefault("features", []).append(("-enable-upcoming-feature" if s.name == "enableUpcomingFeature" else "-enable-experimental-feature", f))
        td["libs"], td["fws"] = [], []
        for s in as_list(t.get("linkerSettings")):
            if isinstance(s, Call) and _setting_applies(s):
                n = (s.positional() or [None])[0]
                if isinstance(n, str):
                    if s.name == "linkedLibrary":
                        td["libs"].append(n)
                    elif s.name == "linkedFramework":
                        td["fws"].append(n)
        td["cflags"], td["headerSearch"] = [], []
        for key in ("cSettings", "cxxSettings"):
            for s in as_list(t.get(key)):
                if not isinstance(s, Call):
                    continue
                if s.name == "define" and key == "cSettings":
                    d = _define_text(s)
                    if d and _setting_applies(s):
                        td["defines"].append("C:" + d)
                elif s.name == "headerSearchPath" and _setting_applies(s):
                    p = (s.positional() or [None])[0]
                    if isinstance(p, str):
                        td["headerSearch"].append(p)
                elif s.name == "unsafeFlags" and _setting_applies(s):
                    fl = (s.positional() or [[]])[0]
                    td["cflags"] += [x for x in as_list(fl) if isinstance(x, str)]
        man["targets"].append(td)
    if not man["targets"]:
        infer_targets(pkg_dir, man)
    return man


def infer_targets(pkg_dir, man):
    """The manifest builds its target list with code (map/filter/helpers). Fall back to the folder layout:
    every folder under Sources/ is a module, and `import X` lines tell which modules depend on which."""
    root = None
    for cand in ("Sources", "Source", "src"):
        if os.path.isdir(os.path.join(pkg_dir, cand)):
            root = os.path.join(pkg_dir, cand)
            break
    if not root:
        return
    names = sorted(d for d in os.listdir(root) if os.path.isdir(os.path.join(root, d)) and not d.startswith("."))
    imports = {}
    for n in names:
        found = set()
        for dp, _, fs in os.walk(os.path.join(root, n)):
            for f in fs:
                if f.endswith(".swift"):
                    try:
                        with open(os.path.join(dp, f), encoding="utf-8", errors="replace") as fh:
                            for line in fh:
                                m = re.match(r"\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:public\s+|internal\s+)?import\s+(?:struct\s+|class\s+|enum\s+|func\s+)?(\w+)", line)
                                if m:
                                    found.add(m.group(1))
                    except OSError:
                        pass
        imports[n] = found
    for n in names:
        if n.lower().endswith(("tests", "benchmarks", "benchmark")) or n.startswith("_"):
            kind = "internal"
        else:
            kind = "target"
        deps = [{"kind": "target", "name": i} for i in sorted(imports[n]) if i in names and i != n]
        deps += [{"kind": "byName", "name": i} for i in sorted(imports[n]) if i not in names and i not in SYSTEM_MODULES]
        man["targets"].append({"kind": kind if kind != "internal" else "target", "name": n, "path": None, "sources": None,
                               "exclude": [], "resources": [], "deps": deps, "flags": [], "defines": [], "publicHeadersPath": None})
        if not n.lower().endswith(("tests", "benchmarks", "benchmark")):
            man["products"].append({"name": n, "kind": "library", "targets": [n]})


SYSTEM_MODULES = {"Foundation", "Swift", "SwiftUI", "UIKit", "Combine", "Dispatch", "os", "Darwin", "CoreGraphics", "CoreFoundation",
                  "Security", "Network", "Observation", "SwiftData", "CryptoKit", "AVFoundation", "CoreData", "CoreLocation",
                  "MapKit", "WebKit", "StoreKit", "Metal", "MetalKit", "QuartzCore", "Accelerate", "Synchronization", "RegexBuilder",
                  "_Concurrency", "XCTest", "Testing", "AppKit", "Glibc", "Musl", "WinSDK", "Android", "Bionic", "WASILibc", "ucrt", "CoreImage", "CoreText"}


def _cond_traits(cond):
    """Traits named by a dependency's .when(traits: [...]) condition, or None when it has none."""
    if isinstance(cond, Call) and cond.name == "when" and cond.get("traits") is not None:
        return [x for x in as_list(cond.get("traits")) if isinstance(x, str)]
    return None


def default_traits(src):
    """Traits a package enables by default: .default(enabledTraits: [...]) or the variable it names (last assignment wins,
    which is the non-Linux branch for the usual `#if os(Linux)` pattern)."""
    m = re.search(r"\.default\(\s*enabledTraits:\s*([^)]*)\)", src)
    if not m:
        return set()
    arg = m.group(1).strip()
    if arg.startswith("["):
        return set(re.findall(r'"([^"]+)"', arg))
    last = None
    for a in re.finditer(r"\b" + re.escape(arg) + r"\s*=\s*\[([^\]]*)\]", src):
        last = a
    return set(re.findall(r'"([^"]+)"', last.group(1))) if last else set()


def parse_target_dep(d):
    if isinstance(d, str):
        return {"kind": "byName", "name": d}      # a bare string may be a target of this package or a product of a dependency
    if isinstance(d, Call):
        pos = d.positional()
        if d.name in ("product", "productItem"):
            return {"kind": "product", "name": d.get("name") or (pos[0] if pos else ""), "package": d.get("package"),
                    "traits": _cond_traits(d.get("condition"))}
        if d.name in ("byName", "byNameItem"):
            return {"kind": "byName", "name": d.get("name") or (pos[0] if pos else "")}
        if d.name in ("target", "targetItem"):
            return {"kind": "target", "name": d.get("name") or (pos[0] if pos else "")}
    return {"kind": "unknown", "name": ""}


def _vstr(v):
    """A version written as a string or as Version(3, 9, 1)."""
    if isinstance(v, Call) and v.name == "Version":
        pos = v.positional()
        if pos:
            return ".".join(str(x) for x in pos[:3])
        parts = [v.get(k) for k in ("major", "minor", "patch")]
        return ".".join(str(x) for x in parts if x is not None)
    return v


def parse_dependency(dep):
    url = dep.get("url") or dep.get("path") or ""
    req = {"kind": "branch", "value": "HEAD"}
    if dep.get("from") is not None:
        req = {"kind": "from", "value": _vstr(dep.get("from"))}
    elif dep.get("exact") is not None:
        req = {"kind": "exact", "value": _vstr(dep.get("exact"))}
    elif dep.get("branch") is not None:
        req = {"kind": "branch", "value": dep.get("branch")}
    elif dep.get("revision") is not None:
        req = {"kind": "revision", "value": dep.get("revision")}
    else:
        # .package(url:, .upToNextMajor(from: "1.0.0")) / "1.0.0"..<"2.0.0"
        for k, v in dep.args:
            if k is None and isinstance(v, Call):
                inner = _vstr(v.get("from") or (v.positional() or [None])[0])
                if v.name in ("upToNextMajor", "upToNextMinor"):
                    req = {"kind": "from" if v.name == "upToNextMajor" else "minor", "value": inner}
                elif v.name == "exact":
                    req = {"kind": "exact", "value": inner}
                elif v.name == "branch":
                    req = {"kind": "branch", "value": inner}
                elif v.name == "revision":
                    req = {"kind": "revision", "value": inner}
    return {"url": url, "name": dep.get("name"), "req": req, "local": bool(dep.get("path") and not dep.get("url"))}


# ---------------------------------------------------------------- GitHub access

def _make_ctx():
    try:
        import certifi
        return ssl.create_default_context(cafile=certifi.where())
    except Exception:
        return ssl.create_default_context()


_ctx = _make_ctx()


def _get(url, timeout=120, accept=None):
    h = {"User-Agent": "iOXcode"}
    if accept:
        h["Accept"] = accept
    req = urllib.request.Request(url, headers=h)
    with urllib.request.urlopen(req, timeout=timeout, context=_ctx) as r:
        return r.read()


def github_parts(url):
    m = re.match(r"(?:https?://)?(?:www\.)?github\.com[/:]([^/]+)/([^/#?]+?)(?:\.git)?/?$", url.strip())
    return (m.group(1), m.group(2)) if m else None


def list_refs(owner, repo):
    """Tags and branches of a repo, without the API (git's smart HTTP ref advertisement)."""
    data = _get("https://github.com/%s/%s.git/info/refs?service=git-upload-pack" % (owner, repo),
                accept="application/x-git-upload-pack-advertisement")
    tags, heads, head_sha, i = {}, {}, None, 0
    while i < len(data):
        try:
            n = int(data[i:i + 4], 16)
        except ValueError:
            break
        if n == 0:
            i += 4
            continue
        line = data[i + 4:i + n].decode("utf-8", "replace").strip("\n")
        i += n
        line = line.split("\0")[0]
        parts = line.split(" ", 1)
        if len(parts) != 2:
            continue
        sha, ref = parts
        if ref.startswith("refs/tags/") and not ref.endswith("^{}"):
            tags[ref[len("refs/tags/"):]] = sha
        elif ref.startswith("refs/heads/"):
            heads[ref[len("refs/heads/"):]] = sha
        elif ref == "HEAD":
            head_sha = sha
    return tags, heads, head_sha


def _ver(tag):
    m = re.match(r"^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z.\-]+))?(?:\+.*)?$", tag)
    if not m:
        return None
    pre = m.group(4)
    return (int(m.group(1)), int(m.group(2) or 0), int(m.group(3) or 0), pre is None, pre or "")


def pick_tag(tags, req):
    vers = [(_ver(t), t) for t in tags]
    vers = [(v, t) for v, t in vers if v and v[3]]   # no prereleases
    vers.sort(key=lambda x: x[0])
    kind, value = req["kind"], str(req.get("value") or "")
    if kind == "exact":
        want = _ver(value)
        for v, t in vers:
            if want and v[:3] == want[:3]:
                return t
        return None
    lo = _ver(value) if value else None
    pool = [(v, t) for v, t in vers if lo is None or v[:3] >= lo[:3]]
    if kind == "from" and lo:
        pool = [(v, t) for v, t in pool if v[0] == lo[0]] or pool
    if kind == "minor" and lo:
        pool = [(v, t) for v, t in pool if v[0] == lo[0] and v[1] == lo[1]] or pool
    return pool[-1][1] if pool else None


_PINS = {}


def load_pins(root):
    """Package.resolved the way Xcode finds it: project workspace, then .xcworkspace, then the folder itself."""
    import glob
    paths = (sorted(glob.glob(os.path.join(root, "*.xcodeproj", "project.xcworkspace", "xcshareddata", "swiftpm", "Package.resolved"))) +
             sorted(glob.glob(os.path.join(root, "*.xcworkspace", "xcshareddata", "swiftpm", "Package.resolved"))) +
             [os.path.join(root, "Package.resolved")])
    pins = {}
    for path in paths:
        if not os.path.isfile(path):
            continue
        try:
            with open(path) as f:
                data = json.load(f)
        except Exception:
            continue
        items = data.get("pins") or (data.get("object") or {}).get("pins") or []
        for pin in items:
            loc = pin.get("location") or pin.get("repositoryURL") or ""
            gp = github_parts(loc)
            st = pin.get("state") or {}
            if gp and st.get("revision"):
                pins.setdefault("/".join(gp).lower(), (st["revision"], st.get("version") or st.get("branch")))
    return pins


def _fetch_submodules(top, owner, repo, ref, notes):
    """GitHub's zip archives leave out git submodules; fetch each one at the commit the repository pins."""
    gm = os.path.join(top, ".gitmodules")
    if not os.path.isfile(gm):
        return
    text = open(gm, encoding="utf-8", errors="replace").read()
    for path, url in re.findall(r"path\s*=\s*(\S+)\s*\n\s*url\s*=\s*(\S+)", text):
        target = os.path.join(top, path)
        if os.path.isdir(target) and os.listdir(target):
            continue
        gp = github_parts(url)
        if not gp:
            notes.append("submodule %s is not on github.com; skipped" % url)
            continue
        try:
            info = json.loads(_get("https://api.github.com/repos/%s/%s/contents/%s?ref=%s" % (owner, repo, path, ref.replace("refs/heads/", "").replace("refs/tags/", "")), accept="application/vnd.github+json").decode("utf-8"))
            sha = info.get("sha")
            data = _get("https://codeload.github.com/%s/%s/zip/%s" % (gp[0], gp[1], sha))
            stage = target + ".tmp"
            shutil.rmtree(stage, ignore_errors=True)
            with zipfile.ZipFile(io.BytesIO(data)) as z:
                z.extractall(stage)
            kids = os.listdir(stage)
            inner = os.path.join(stage, kids[0]) if len(kids) == 1 else stage
            shutil.rmtree(target, ignore_errors=True)
            shutil.move(inner, target)
            shutil.rmtree(stage, ignore_errors=True)
            notes.append("  submodule %s fetched" % path)
        except Exception as e:
            notes.append("could not fetch submodule %s: %s" % (path, e))


def fetch_package(url, req, cache_dir, notes):
    gp = github_parts(url)
    if not gp:
        notes.append("package %s is not on github.com; only GitHub packages can be fetched on iPhone" % url)
        return None, None
    owner, repo = gp
    ref = None
    kind = req["kind"]
    pin = _PINS.get((owner + "/" + repo).lower())
    try:
        if pin:
            ref = pin[0]
            notes.append("%s/%s: pinned by Package.resolved at %s" % (owner, repo, pin[1] or ref[:8]))
        elif kind in ("from", "minor", "exact"):
            tags, heads, head = list_refs(owner, repo)
            tag = pick_tag(tags, req)
            if tag:
                ref = "refs/tags/" + tag
            else:
                ref = "HEAD"
                notes.append("%s/%s: no tag matches %s %s; using the default branch" % (owner, repo, kind, req.get("value")))
        elif kind == "branch":
            ref = "refs/heads/" + req["value"] if req["value"] != "HEAD" else "HEAD"
        elif kind == "revision":
            ref = req["value"]
    except Exception as e:
        notes.append("could not list versions of %s/%s (%s); using the default branch" % (owner, repo, e))
        ref = "HEAD"
    key = "%s__%s__%s" % (owner, repo, re.sub(r"[^A-Za-z0-9._-]", "_", ref))
    dest = os.path.join(cache_dir, key)
    if os.path.isdir(dest) and os.path.isfile(os.path.join(dest, ".ioxcode-complete2")):
        _fetch_submodules(dest, owner, repo, ref, notes)
        return dest, ref
    data = None
    for u in ("https://codeload.github.com/%s/%s/zip/%s" % (owner, repo, ref),):
        try:
            data = _get(u)
            break
        except Exception as e:
            notes.append("download failed for %s: %s" % (u, e))
    if data is None:
        return None, ref
    stage = dest + ".tmp"
    shutil.rmtree(stage, ignore_errors=True)
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        z.extractall(stage)
        # zip archives store symlinks as small files holding the target path; turn them back into symlinks
        for info in z.infolist():
            if ((info.external_attr >> 16) & 0o170000) == 0o120000:
                p = os.path.join(stage, info.filename.rstrip("/"))
                try:
                    target = z.read(info).decode("utf-8")
                    os.remove(p)
                    os.symlink(target, p)
                except OSError:
                    pass
    kids = os.listdir(stage)
    top = os.path.join(stage, kids[0]) if len(kids) == 1 else stage
    shutil.rmtree(dest, ignore_errors=True)
    shutil.move(top, dest)
    shutil.rmtree(stage, ignore_errors=True)
    _fetch_submodules(dest, owner, repo, ref, notes)
    open(os.path.join(dest, ".ioxcode-complete2"), "w").close()
    return dest, ref


# ---------------------------------------------------------------- graph

SWIFT_EXT = {".swift"}
IMPLICIT_RESOURCE_DIRS = {".xcassets", ".xcdatamodeld", ".xcdatamodel", ".xcmappingmodel", ".lproj", ".intentdefinition"}
IMPLICIT_RESOURCE_FILES = {".storyboard", ".xib", ".xcstrings", ".xcprivacy"}
C_EXT = {".c", ".m", ".mm", ".cpp", ".cc", ".cxx"}


def target_sources(pkg_dir, td):
    base = td.get("path")
    if base is None:
        cands = [os.path.join("Sources", td["name"]), os.path.join("Source", td["name"]),
                 os.path.join("src", td["name"]), os.path.join("srcs", td["name"]), td["name"]]
        # a single-target package may keep sources directly in Sources/
        if not any(os.path.isdir(os.path.join(pkg_dir, c)) for c in cands):
            cands.append("Sources")
        base = next((c for c in cands if os.path.isdir(os.path.join(pkg_dir, c))), cands[0])
    root = os.path.join(pkg_dir, base)
    excl = [os.path.normpath(os.path.join(root, e)) for e in td.get("exclude") or []]
    roots = [os.path.join(root, s) for s in td["sources"]] if td.get("sources") else [root]
    swift, cfiles, resources = [], [], []
    implicit = []
    for r in roots:
        walk = [(r, [], [os.path.basename(r)])] if os.path.isfile(r) else os.walk(r)
        for dp, dirs, files in walk:
            dirs[:] = [d for d in dirs if not d.startswith(".") and os.path.normpath(os.path.join(dp, d)) not in excl]
            # SwiftPM treats these as resources without being told (tools version 5.3+)
            for d in list(dirs):
                if os.path.splitext(d)[1].lower() in IMPLICIT_RESOURCE_DIRS:
                    implicit.append(os.path.join(dp, d))
                    dirs.remove(d)
            for f in sorted(files):
                full = os.path.join(dp, f) if not os.path.isfile(r) else r
                if os.path.normpath(full) in excl:
                    continue
                ext = os.path.splitext(f)[1].lower()
                if ext in IMPLICIT_RESOURCE_FILES:
                    implicit.append(full)
                elif ext in SWIFT_EXT:
                    swift.append(full)
                elif ext in C_EXT:
                    cfiles.append(full)
    copy_dirs = []
    for res in td.get("resources") or []:
        if res.get("path"):
            full = os.path.join(root, res["path"])
            resources.append(full)
            # .copy keeps the resource's own name as a folder in the bundle ("EPUB/Assets" -> bundle/Assets/...);
            # .process (and anything we auto-detected below) flattens a directory's contents to the bundle root.
            # Readium's EPUBSpreadView.loadScript relies on exactly this: its scripts live under a .copy()'d
            # "EPUB/Assets" and are looked up as "Assets/Static/scripts/*.js" - lose the "Assets" folder and
            # Bundle.module.url(...) returns nil, which Readium force-unwraps into a crash.
            if res.get("kind") == "copy" and os.path.isdir(full):
                copy_dirs.append(full)
    for path in implicit:
        if not any(path == r or path.startswith(r.rstrip("/") + "/") for r in resources):
            resources.append(path)
    return root, swift, cfiles, resources, copy_dirs


def resolve(request_path):
    with open(request_path) as f:
        req = json.load(f)
    work = req["work"]
    cache = req.get("cache") or os.path.join(work, "packages")
    global _PINS
    _PINS = load_pins(req["root"]) if req.get("root") else {}
    os.makedirs(cache, exist_ok=True)
    notes = []
    packages = {}       # url key -> {"dir", "manifest"}
    queue = list(req.get("packages") or [])      # [{"url", "req": {...}}]
    order = []
    while queue:
        item = queue.pop(0)
        key = (github_parts(item["url"]) or (item["url"], ""))
        key = "/".join(key).lower()
        if key in packages:
            continue
        local = item["url"] if os.path.isdir(item["url"]) else None
        if local:
            d, ref = local, "local"
        else:
            d, ref = fetch_package(item["url"], item["req"], cache, notes)
        if not d:
            packages[key] = None
            continue
        man = load_manifest(d)
        if not man:
            notes.append("%s has no readable Package.swift" % item["url"])
            packages[key] = None
            continue
        packages[key] = {"dir": d, "manifest": man, "url": item["url"], "ref": ref}
        order.append(key)
        for dep in man["deps"]:
            if dep["url"]:
                u = dep["url"]
                if dep.get("local"):
                    u = os.path.normpath(os.path.join(d, u))
                queue.append({"url": u, "req": dep["req"]})
        notes.append("package %s %s" % (man["name"], ref))

    # index every target by (package key, name) and products by name
    modules = {}
    product_targets = {}    # (pkgkey, product) -> [target names]
    for key, p in packages.items():
        if not p:
            continue
        for prod in p["manifest"]["products"]:
            product_targets[(key, prod["name"])] = prod["targets"]
        for td in p["manifest"]["targets"]:
            modules[(key, td["name"])] = td

    wanted = []      # module ids to build (ordered, deps first)
    macro_wanted = []   # macro targets reached from the requested products: built as wasm plugins, not linked into the app
    state = {}

    def key_for_url(url):
        gp = github_parts(url)
        return ("/".join(gp).lower() if gp else url.lower())

    def find_product(name, pkg_hint, from_key):
        if pkg_hint:
            for k, p in packages.items():
                if p and (p["manifest"]["name"].lower() == str(pkg_hint).lower() or k.endswith("/" + str(pkg_hint).lower())):
                    if (k, name) in product_targets:
                        return k, product_targets[(k, name)]
        for (k, pn), tgts in product_targets.items():
            if pn == name:
                return k, tgts
        # fall back to a target of that name
        for (k, tn) in modules:
            if tn == name:
                return k, [tn]
        return None, []

    def visit(mid):
        if state.get(mid) == 2:
            return
        if state.get(mid) == 1:
            return
        state[mid] = 1
        k, name = mid
        td = modules[mid]
        if td["kind"] == "macro":
            # a Swift macro: its implementation runs inside the compiler as a WebAssembly plugin built from this target
            macro_wanted.append(mid)
            state[mid] = 2
            return
        if td["kind"] in ("plugin", "testTarget", "executableTarget", "systemLibrary", "binaryTarget"):
            # not built on iPhone; its own dependencies (swift-syntax for macros) are not needed either
            notes.append("%s (%s) is a %s target; not built on iPhone yet" % (name, packages[k]["manifest"]["name"], td["kind"]))
            state[mid] = 2
            return
        for d in td["deps"]:
            if d["kind"] == "target" or (d["kind"] == "byName" and (k, d["name"]) in modules):
                if (k, d["name"]) in modules:
                    visit((k, d["name"]))
            elif d["kind"] in ("product", "byName"):
                pk, tgts = find_product(d["name"], d.get("package"), k)
                if not tgts:
                    notes.append("%s: dependency %s (package %s) was not found" % (name, d["name"], d.get("package")))
                for t in tgts:
                    if (pk, t) in modules:
                        visit((pk, t))
        state[mid] = 2
        wanted.append(mid)

    for ask in req.get("products") or []:
        pk, tgts = find_product(ask["name"], ask.get("package"), None)
        if not tgts:
            notes.append("product %s was not found in any package" % ask["name"])
        for t in tgts:
            if (pk, t) in modules:
                visit((pk, t))

    out = []
    for mid in wanted:
        k, name = mid
        p = packages[k]
        td = modules[mid]
        root, swift, cfiles, resources, copy_dirs = target_sources(p["dir"], td)
        bundle_name = None
        if resources:
            bundle_name = "%s_%s.bundle" % (p["manifest"]["name"], name)
            acc_dir = os.path.join(work, "expanded", name)
            os.makedirs(acc_dir, exist_ok=True)
            acc = os.path.join(acc_dir, "resource_bundle_accessor.swift")
            with open(acc, "w") as f:
                f.write("import Foundation\n\nextension Foundation.Bundle {\n"
                        "    static let module: Bundle = {\n"
                        "        let path = Bundle.main.bundleURL.appendingPathComponent(\"%s\").path\n"
                        "        if let b = Bundle(path: path) { return b }\n"
                        "        fatalError(\"could not load resource bundle: \\(path)\")\n"
                        "    }()\n}\n" % bundle_name)
            swift = list(swift) + [acc]
        try:
            import ioxmacro
            expanded = ioxmacro.expand_files(swift, os.path.join(work, "expanded", name))
            if expanded != swift:
                notes.append("%s: expanded emulated macros in %d file(s)" % (name, sum(1 for a, b in zip(swift, expanded) if a != b)))
            swift = expanded
        except Exception as e:
            notes.append("macro emulation failed for %s: %s" % (name, e))
        deps = []
        for d in td["deps"]:
            if d["kind"] == "target" or (d["kind"] == "byName" and (k, d["name"]) in modules):
                deps.append(d["name"])
            else:
                pk, tgts = find_product(d["name"], d.get("package"), k)
                deps += [t for t in tgts if (pk, t) in modules]
        kind = td["kind"]
        if kind in ("testTarget", "executableTarget", "plugin", "systemLibrary", "binaryTarget", "macro"):
            notes.append("%s (%s) is a %s target; not built on iPhone yet" % (name, p["manifest"]["name"], kind))
            if kind in ("plugin", "macro", "binaryTarget", "systemLibrary"):
                continue
        out.append({"name": name, "package": p["manifest"]["name"], "dir": root, "files": swift, "resourceBundle": bundle_name, "cfiles": cfiles,
                    "deps": sorted(set(deps)), "resources": resources, "resourceCopyDirs": copy_dirs, "flags": td["flags"], "defines": [d for d in td["defines"] if not d.startswith("C:")],
                    "cdefines": [d[2:] for d in td["defines"] if d.startswith("C:")],
                    "libs": td.get("libs", []), "frameworks": td.get("fws", []),
                    "cflags": td.get("cflags", []),
                    "features": [list(x) for x in td.get("features", [])],
                    "swiftMode": td.get("swiftMode") or p["manifest"].get("swiftMode", 5),
                    "isolation": td.get("isolation"),
                    "cStd": p["manifest"].get("cStd"), "cxxStd": p["manifest"].get("cxxStd"),
                    "headerSearch": [os.path.normpath(os.path.join(root, h)) for h in td.get("headerSearch", [])],
                    "includeDir": os.path.join(root, td.get("publicHeadersPath") or "include") if cfiles else None})
    macros = []
    for mid in macro_wanted:
        k, name = mid
        p = packages[k]
        td = modules[mid]
        root, swift, cfiles, resources, copy_dirs = target_sources(p["dir"], td)
        if swift:
            macros.append({"name": name, "package": p["manifest"]["name"], "dir": root, "files": swift,
                           "flags": td["flags"], "defines": [d for d in td["defines"] if not d.startswith("C:")]})
    result = {"modules": out, "macros": macros, "notes": notes}
    with open(os.path.join(work, "packages.json"), "w") as f:
        json.dump(result, f, indent=1)
    return result


if __name__ == "__main__":
    print(json.dumps(resolve(sys.argv[1]), indent=1))
