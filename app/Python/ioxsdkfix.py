"""Fixes known incompatibilities between an Xcode SDK pack and iOXcode's bundled ld64.lld,
applied once when a pack is imported (not on every build).

ld64.lld's TAPI reader doesn't know the dotted target-qualifier syntax newer SDKs started
writing in .tbd stub files (e.g. "arm64e.x1-ios" beside the plain "arm64e-ios"), and fails the
whole link with "malformed file" / "unknown target" the moment it meets one. Apple's own tapi
in Xcode's SDK generation outruns the tapi that ships in redistributable toolchains; see
https://developer.apple.com/forums/thread/849269 for the same mismatch on the desktop side.
The fix: drop the qualifier and keep the plain target, which already covers the same arch -
nothing the linker needs is lost, since the qualifier narrows to a CPU feature subset we are
not using (we are not emitting code that requires it).
"""
import os
import re

_QUALIFIED = re.compile(r"\b([A-Za-z][A-Za-z0-9_]*)\.[A-Za-z0-9_]+(-[A-Za-z0-9_.]+)")


def _debase(text):
    """Rewrites "arm64e.x1-ios" (and any similar dotted qualifier) to its plain "arm64e-ios"."""
    return _QUALIFIED.sub(r"\1\2", text)


def _dedupe_inline_list(m):
    seen, out = set(), []
    for tok in m.group(1).split(","):
        t = tok.strip()
        if t and t not in seen:
            seen.add(t)
            out.append(t)
    return "[ " + ", ".join(out) + " ]"


_INLINE_LIST = re.compile(r"\[\s*([^\[\]]+?)\s*\]")


def _dedupe_block_list(text):
    """Drops a "- token" line that exactly repeats the line right before it in the same flat
    list - the shape a debased "- arm64e.x1-ios" leaves next to the "- arm64e-ios" it now
    duplicates. Deliberately only touches a bare scalar item (no ":" - never a "- key: value"
    or "- key:" mapping item), so a list of actual records (uuids, per-target exports, ...) is
    never touched even if two of its items happen to open with the same first word."""
    out = []
    prev_indent, prev_pure, seen = None, False, set()
    for line in text.split("\n"):
        m = re.match(r"^(\s*)-\s+([^\s:][^:]*)\s*$", line)
        pure = bool(m) and ":" not in line.split("-", 1)[1]
        if pure:
            indent, tok = len(m.group(1)), m.group(2).strip()
            if not (prev_pure and prev_indent == indent):
                seen = set()
            if tok in seen:
                prev_indent, prev_pure = indent, True
                continue
            seen.add(tok)
            prev_indent, prev_pure = indent, True
        else:
            prev_pure = False
        out.append(line)
    return "\n".join(out)


def fix_tbd(text):
    text = _debase(text)
    text = _INLINE_LIST.sub(_dedupe_inline_list, text)
    text = _dedupe_block_list(text)
    return text


def sanitize(root):
    """Walks an SDK root and rewrites every .tbd file in place. Returns how many changed."""
    changed = 0
    for dirpath, _dirs, files in os.walk(root):
        for name in files:
            if not name.endswith(".tbd"):
                continue
            path = os.path.join(dirpath, name)
            try:
                with open(path, encoding="utf-8", errors="replace") as f:
                    src = f.read()
            except OSError:
                continue
            new = fix_tbd(src)
            if new != src:
                try:
                    with open(path, "w", encoding="utf-8") as f:
                        f.write(new)
                    changed += 1
                except OSError:
                    continue
    return changed


def run(root):
    """{"root": <SDK root>} -> {"changed": N}. Entry point for the app."""
    n = sanitize(root)
    print("fixed %d .tbd file(s)" % n)
