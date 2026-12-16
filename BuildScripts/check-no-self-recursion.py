#!/usr/bin/env python3
"""Review-15 regression check: unconditional self-recursion.

Round 15 found two crash-on-first-use recursions introduced by
refactoring helpers in round 14:

  -[OnScreenControls gpClaimDpadSlot:] called itself instead of
  gpClaimSlot:touch: (stack overflow on every d-pad touch), and
  GPMemBIO() returned GPMemBIO(data) instead of BIO_new_mem_buf
  (stack overflow on every cert/key parse).

This check fails the build if either pattern returns, and more
generally if any Objective-C method or C function in Limelight/
calls itself as an unconditional top-level statement of its own
body (brace depth 1, not inside an if/loop/block). Guarded
recursion (thread hop, retry, tree walk) lives deeper and is
not flagged. Legitimate depth-1 self-calls, if any ever appear,
go in ALLOWLIST with a reason.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ALLOWLIST = {
    # (file suffix, name): reason
}

# B-20: the former exact-pattern list was dead code (its loop
# was `pass`); the general passes below already flag both
# round-15 patterns (gpClaimDpadSlot: self-send, GPMemBIO
# self-return), so the dead list was removed.


def strip_comments_and_strings(src: str) -> str:
    # Single pass, so a "//" inside a string literal (e.g.
    # @"://") is not mistaken for a comment: the old
    # regex order ate the rest of that line including its
    # opening brace, unbalancing brace counting and making
    # a method body overrun into the next method (v2.64
    # false positive on gpValidatedRtspSessionUrl:failed:,
    # whose only call site is in gpMain). Newlines are
    # preserved so reported line numbers stay exact.
    out, i, n = [], 0, len(src)
    while i < n:
        two = src[i:i + 2]
        if two == "//":
            j = src.find("\n", i)
            i = n if j == -1 else j
        elif two == "/*":
            j = src.find("*/", i + 2)
            j = n if j == -1 else j + 2
            out.append("\n" * src.count("\n", i, j))
            i = j
        elif src[i] in "\"'":
            quote = src[i]
            j = i + 1
            while j < n and src[j] != quote and src[j] != "\n":
                j += 2 if src[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(quote + (" " if quote == "'" else "") + quote)
            i = j
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


def body_span(src: str, open_brace: int):
    """Return (body_text, end_index) for the brace at open_brace."""
    depth = 0
    for i in range(open_brace, len(src)):
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
            if depth == 0:
                return src[open_brace + 1:i], i
    return src[open_brace + 1:], len(src)


def depth1_statements(body: str):
    """Statements at brace depth 0 of the body (its top level)."""
    out, depth, cur = [], 0, ""
    for ch in body:
        if ch == "{":
            depth += 1
            cur += ch
        elif ch == "}":
            depth -= 1
            cur += ch
            if depth == 0:
                out.append(cur)
                cur = ""
        elif ch == ";" and depth == 0:
            out.append(cur + ch)
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur)
    return out



def selector_labels(sig: str):
    """Full selector labels from a method signature fragment."""
    sig = re.sub(r"\([^)]*\)", " ", sig)  # drop types
    labels = re.findall(r"([A-Za-z_]\w*)\s*:", sig)
    if labels:
        # Review-16: a one-argument selector (name:) must not
        # compare equal to the no-argument overload (name) —
        # delegating from one to the other is not recursion.
        if len(labels) == 1:
            return labels + [""]
        return labels
    m = re.search(r"([A-Za-z_]\w*)", sig)
    return [m.group(1)] if m else []


def call_labels(stmt: str, call_end: int):
    """Selector labels of a [self ...] send, top bracket level."""
    labels, depth, i = [], 1, call_end
    # first label is right after [self
    m = re.match(r"\s*([A-Za-z_]\w*)", stmt[i:])
    if not m:
        return labels
    labels.append(m.group(1))
    i += m.end()
    # Review-16: remember a colon after the first label so
    # a one-argument send (name:arg) is distinguishable
    # from a no-argument send (name).
    first_label_has_colon = stmt[i:].lstrip().startswith(":")
    while i < len(stmt) and depth > 0:
        ch = stmt[i]
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
        elif depth == 1:
            m = re.match(r"([A-Za-z_]\w*)\s*:", stmt[i:])
            if m and (i == 0 or not (stmt[i-1].isalnum() or stmt[i-1] == "_")):
                labels.append(m.group(1))
                i += m.end()
                continue
        i += 1
    if len(labels) == 1 and first_label_has_colon:
        labels.append("")
    return labels

def check_file(path: Path):
    problems = []
    raw = path.read_text(errors="replace")
    src = strip_comments_and_strings(raw)

    # Objective-C method definitions: -/+ (type)name... { body }
    for m in re.finditer(r"^[-+]\s*\([^)]*\)\s*([A-Za-z_]\w*)", src, re.M):
        name = m.group(1)
        brace = src.find("{", m.end())
        semi = src.find(";", m.end())
        if brace == -1 or (semi != -1 and semi < brace):
            continue  # declaration, not a definition
        # Full selector: overloads sharing a first label
        # (handleTouchUpEvent: -> handleTouchUpEvent:cancelled:)
        # are delegation, not recursion.
        sig_labels = selector_labels(name + src[m.end():brace])
        body, _ = body_span(src, brace)
        for stmt in depth1_statements(body):
            call = re.search(r"\[\s*self\s+([A-Za-z_]\w*)", stmt)
            if not call or call.group(1) != name:
                continue
            # Guarded/blocked calls are not unconditional:
            # inside an if/loop/block, after &&/||/?:, or in a
            # dispatch block (thread hop / retry timer).
            prefix = stmt[:call.start()]
            if "{" in prefix or "&&" in prefix or "||" in prefix \
                    or "?" in prefix:
                continue
            if call_labels(stmt, call.start(1)) != sig_labels:
                continue
            if (path.name, name) in ALLOWLIST:
                continue
            line = src[:m.start()].count("\n") + 1
            problems.append(
                f"{path.relative_to(ROOT)}:{line}: -[{':'.join(sig_labels)}] "
                f"calls itself unconditionally: {stmt.strip()[:90]}")

    # C function definitions at column 0-ish: type name(args) {
    for m in re.finditer(
            r"^(?:static\s+|inline\s+)*[A-Za-z_][\w\s\*]*?\b([A-Za-z_]\w*)\s*\([^;{}]*\)\s*\{",
            src, re.M):
        name = m.group(1)
        if name in ("if", "while", "for", "switch"):
            continue
        brace = src.find("{", m.start())
        body, _ = body_span(src, brace)
        for stmt in depth1_statements(body):
            cm = re.search(r"\b" + re.escape(name) + r"\s*\(", stmt)
            if cm and "{" not in stmt[:cm.start()] \
                    and "&&" not in stmt[:cm.start()] \
                    and "||" not in stmt[:cm.start()] \
                    and "?" not in stmt[:cm.start()]:
                # Skip the signature bleeding into the first stmt
                if stmt.strip().startswith(name):
                    continue
                if (path.name, name) in ALLOWLIST:
                    continue
                line = src[:m.start()].count("\n") + 1
                problems.append(
                    f"{path.relative_to(ROOT)}:{line}: {name}() calls "
                    f"itself unconditionally: {stmt.strip()[:90]}")
    return problems


def main():
    problems = []
    for path in sorted((ROOT / "Limelight").rglob("*.m")):
        problems += check_file(path)
    if problems:
        print("SELF-RECURSION CHECK FAILED (Review-15):")
        for p in problems:
            print(" ", p)
        return 1
    print("Self-recursion check passed: no unconditional "
          "self-calls in Limelight/*.m")
    return 0


if __name__ == "__main__":
    sys.exit(main())
