#!/usr/bin/env python3
"""Deterministic repository guardrails for Fret Positive (zero dependencies, Python 3.9+).

    python3 scripts/lint_repo.py                                  static source + docs gates
    python3 scripts/lint_repo.py --check-rt-binary <binary>       ARM64 real-time disassembly gate
    python3 scripts/lint_repo.py --check-release-bundle <app>     release-bundle asset gate
    python3 scripts/lint_repo.py --self-test                      prove every rule fires on a seeded violation

Every violation prints WHY the pattern is banned and HOW to fix the root cause. Exit 0 = clean, 1 = violations,
2 = usage or tooling error. There is no suppression syntax: fix the code, or change the rule here in review.
"""
import bisect
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CORE_DIR, GUI_DIR = "live_jam", "live_jam/gui"
RT_HEADER = "live_jam/RealtimeAudio/RealtimeAudio.h"
STATE_MACHINES = "live_jam/StateMachines.swift"
VIEW_MODEL = "live_jam/gui/JamStudioViewModel.swift"
STATE_CHARTS = "docs/STATE_CHARTS.md"
AGENTS = "AGENTS.md"
AGENTS_MAX_LINES = 60

NOT_PRODUCTION = {"SelfTests.swift", "make_icon.swift"}
HAL_OWNER = "JamStudioViewModel.swift"
HAL_CALLS = ("AudioObjectGetPropertyData", "AudioObjectSetPropertyData", "AudioObjectAddPropertyListener",
             "AudioObjectRemovePropertyListener", "AudioUnitSetProperty", "AudioUnitGetProperty")
GRAPH_MUTATIONS = ("attach", "connect", "detach", "disconnectNodeInput", "installTap", "removeTap")
BARRIER = "withObjCExceptionBarrier"

# Functions that run on the Core Audio IO thread: (file, enclosing type or None, function).
# Functions exported with @_cdecl to RealtimeAudio.h are discovered from the header and added automatically.
RT_FUNCTIONS = [
    ("live_jam/StudioDrumRack.swift", "StudioDrumRack", "renderCallback"),
    ("live_jam/StudioDrumRack.swift", "StudioDrumRack", "renderInto"),
    ("live_jam/StudioDrumRack.swift", "StudioDrumRack", "activateVoice"),
    ("live_jam/AudioEngine.swift", "RealtimeMicRingBuffer", "push"),
    ("live_jam/AudioEngine.swift", "RealtimeMicRingBuffer", "capture"),
]
RT_BANNED = [
    (r"\b(?:print|debugPrint|NSLog|fputs|os_log)\s*\(", "logging call"),
    (r"\b(?:NSLock|NSRecursiveLock|NSCondition|OSAllocatedUnfairLock|os_unfair_lock\w*|pthread_mutex\w*)\b", "lock"),
    (r"\.\s*(?:withLock|withLockUnchecked|lock|unlock)\s*[({]", "lock"),
    (r"\bDispatch(?:Queue|Semaphore|Group)\b", "libdispatch call"),
]

# Parsers of bytes the user (or a crashed run) controls: whole files, or (file, function) pairs.
UNTRUSTED_PARSER_FILES = ("live_jam/ChordChart.swift", "live_jam/JITMPECore.swift")
UNTRUSTED_PARSER_FUNCTIONS = [
    ("live_jam/AudioEngine.swift", "loadMonoAudioBounded"),
    ("live_jam/AudioEngine.swift", "repairOrphanedWavHeaderIfNeeded"),
    ("live_jam/AudioEngine.swift", "recoverSessionRecordings"),
]

# Markers match case-sensitively ("temp" and "hack" are ordinary words); apologies match in any case.
ESCAPE_MARKER = re.compile(r"\b(?:HACK|WORKAROUND|XXX|FIXME|TEMP|KLUDGE)\b")
APOLOGY = re.compile(r"\b(?:hacky|hackish|kludge|band-?aid|quick fix|for now|temporary fix|no idea why|"
                     r"somehow works|don'?t ask|sorry|ugly)\b", re.IGNORECASE)
DIVIDER = re.compile(r"^(?://+|/\*+)\s*([=\-#*~_])\1{2,}")
CHANGELOG = re.compile(r"\b(?:Codex|Round\s*\d+|Phase\s*\d+|Audit\s*R?\d+|[RP]\d+\s+fix(?:es|ed)?|v\d+\s+P\d+)\b")

RT_ENTRY_SYMBOLS = ("___LJDrumSource_block_invoke", "___LJMicSink_block_invoke")
RT_ALLOWED_EXTERNALS = {"___stack_chk_fail", "_memcpy", "_memmove", "_bzero", "_powf", "_vDSP_vsma",
                        "_mach_absolute_time"}
RT_FORBIDDEN_SYMBOLS = [
    (r"swift_(?:retain|release|bridgeObjectRetain|bridgeObjectRelease|unknownObjectRetain|unknownObjectRelease|"
     r"unownedRetain|unownedRelease|weak\w+)", "ARC traffic"),
    (r"objc_(?:retain|release|autorelease|storeStrong|storeWeak|loadWeak)\w*", "ARC traffic"),
    (r"objc_msgSend\w*", "Objective-C message send"),
    (r"os_unfair_lock\w*|NSLock|pthread_mutex\w*|_dispatch_\w+", "lock"),
    (r"(?<![A-Za-z0-9])_(?:malloc|calloc|realloc|free|posix_memalign)(?![A-Za-z0-9_])|malloc_zone_\w+|"
     r"swift_(?:allocObject|deallocObject|deallocClassInstance|slowAlloc|slowDealloc|allocBox|initStackObject)",
     "heap allocation"),
]

BUNDLE_REQUIRED = ("THIRD_PARTY_LICENSES.md", "LICENSE", "JIT_MPE_LICENSE.txt", "jit_mpe_s1.bin")
BUNDLE_SAMPLE_SUFFIXES = (".wav", ".caf", ".aif", ".aiff", ".exs", ".dls", ".sf2")


class Violation:
    def __init__(self, rule, path, line, what, why, fix):
        self.rule, self.path, self.line, self.what, self.why, self.fix = rule, path, line, what, why, fix

    def render(self):
        where = f"{self.path}:{self.line}" if self.line else self.path
        return f"{where}: [{self.rule}] {self.what}\n    WHY: {self.why}\n    FIX: {self.fix}"


# --------------------------------------------------------------------------- Swift lexing

class Source:
    """A Swift (or C) file with comments and string-literal text masked out, so rules only ever see code.
    String interpolations `\\( ... )` stay visible: they are code."""

    def __init__(self, path, text):
        self.path, self.text = path, text
        self.line_starts = [0] + [m.end() for m in re.finditer("\n", text)]
        self.code, self.comments = self._mask(text)

    def line(self, offset):
        return bisect.bisect_right(self.line_starts, offset)

    def _mask(self, src):
        out, comments, n, i = list(src), [], len(src), 0
        stack = [["code", None]]            # ["code", interpolation paren depth | None] or ["str", hashes, multiline]
        opener = re.compile(r'(#*)("""|")')

        def blank(a, b):
            for k in range(a, min(b, n)):
                if out[k] != "\n":
                    out[k] = " "

        while i < n:
            top = stack[-1]
            if top[0] == "code":
                if src.startswith("//", i):
                    j = src.find("\n", i)
                    j = n if j < 0 else j
                    comments.append((self.line(i), src[i:j]))
                    blank(i, j)
                    i = j
                    continue
                if src.startswith("/*", i):
                    depth, j = 1, i + 2
                    while j < n and depth:
                        if src.startswith("/*", j):
                            depth, j = depth + 1, j + 2
                        elif src.startswith("*/", j):
                            depth, j = depth - 1, j + 2
                        else:
                            j += 1
                    for k, part in enumerate(src[i:j].split("\n")):
                        comments.append((self.line(i) + k, part.strip()))
                    blank(i, j)
                    i = j
                    continue
                m = opener.match(src, i)
                if m:
                    stack.append(["str", len(m.group(1)), m.group(2) == '"""'])
                    i = m.end()
                    continue
                if top[1] is not None:
                    if src[i] == "(":
                        top[1] += 1
                    elif src[i] == ")":
                        if top[1] == 0:
                            stack.pop()
                            i += 1
                            continue
                        top[1] -= 1
                i += 1
                continue
            hashes, multiline = top[1], top[2]
            escape = "\\" + "#" * hashes
            if src.startswith(escape, i):
                k = i + len(escape)
                if k < n and src[k] == "(":
                    blank(i, k)
                    stack.append(["code", 0])
                    i = k + 1
                else:
                    blank(i, k + 1)
                    i = k + 1
                continue
            closer = ('"""' if multiline else '"') + "#" * hashes
            if src.startswith(closer, i):
                stack.pop()
                i += len(closer)
                continue
            if src[i] == "\n" and not multiline:
                stack.pop()                  # unterminated literal: recover at the line end
            else:
                blank(i, i + 1)
            i += 1
        return "".join(out), comments

    def match(self, open_index):
        """Index just past the bracket that closes the one at `open_index` (masked code, so strings can't lie)."""
        pairs = {"(": ")", "{": "}", "[": "]"}
        opening, closing, depth = self.code[open_index], pairs[self.code[open_index]], 0
        for k in range(open_index, len(self.code)):
            c = self.code[k]
            if c == opening:
                depth += 1
            elif c == closing:
                depth -= 1
                if depth == 0:
                    return k + 1
        return len(self.code)

    def skip_space(self, index):
        while index < len(self.code) and self.code[index].isspace():
            index += 1
        return index

    def call_ranges(self, callee_pattern):
        """(start, end) of every `callee(args) { trailing closure }` / `callee { closure }` in the file."""
        ranges = []
        for m in re.finditer(callee_pattern, self.code):
            start, k = m.start(), self.skip_space(m.end())
            if k < len(self.code) and self.code[k] == "(":
                k = self.skip_space(self.match(k))
            if k < len(self.code) and self.code[k] == "{":
                k = self.match(k)
            if k > m.end():
                ranges.append((start, k))
        return ranges

    def type_ranges(self, name):
        ranges = []
        for m in re.finditer(r"\b(?:class|struct|enum|actor|extension)\s+" + re.escape(name) + r"\b[^{;]*\{", self.code):
            ranges.append((m.end() - 1, self.match(m.end() - 1)))
        return ranges

    def function_ranges(self, name, within=None):
        """Body range of every `func name(...) ... { }` (optionally only inside the `within` ranges)."""
        ranges = []
        for m in re.finditer(r"\bfunc\s+" + re.escape(name) + r"\s*(?:<[^>(]*>)?\s*\(", self.code):
            if within is not None and not any(a <= m.start() < b for a, b in within):
                continue
            after_params = self.match(m.end() - 1)
            brace = self.code.find("{", after_params)
            if brace >= 0:
                ranges.append((brace, self.match(brace)))
        return ranges


def inside(offset, ranges):
    return any(a <= offset < b for a, b in ranges)


# --------------------------------------------------------------------------- source rules

def is_core(path):
    return path.startswith(CORE_DIR + "/") and path.count("/") == 1 and path.endswith(".swift")


def is_gui(path):
    return path.startswith(GUI_DIR + "/") and path.endswith(".swift")


def is_production(path):
    return (is_core(path) or is_gui(path)) and Path(path).name not in NOT_PRODUCTION


def rule_import_boundaries(src):
    out = []
    if is_core(src.path):
        for m in re.finditer(r"^[ \t]*(?:@\w+(?:\([^)]*\))?[ \t]+)*import[ \t]+(?:\w+[ \t]+)?(SwiftUI|AppKit)\b",
                             src.code, re.M):
            out.append(Violation(
                "ARCH-CORE-UI-IMPORT", src.path, src.line(m.start(1)), f"core file imports {m.group(1)}",
                "live_jam/*.swift is the audio/DSP/FSM core shared by the CLI, the self-tests and the offline "
                "benches. A UI import there breaks the headless CLI build and lets view state leak into audio code.",
                "Move the UI-facing code into live_jam/gui/ and pass the core plain values (structs, closures)."))
    if is_gui(src.path) and Path(src.path).name != HAL_OWNER:
        for m in re.finditer(r"\bAVAudioEngine\s*\(", src.code):
            out.append(Violation(
                "ARCH-GUI-AUDIO-HAL", src.path, src.line(m.start()), "GUI file instantiates AVAudioEngine",
                "Engines are owned by LiveJamEngine (AudioEngine.swift), which serialises graph changes on its "
                "queues and guards them with the ObjC exception barrier. A view that owns an engine bypasses both.",
                "Ask JamStudioViewModel for the behaviour you need; it drives LiveJamEngine."))
        for m in re.finditer(r"\b(" + "|".join(HAL_CALLS) + r")\s*\(", src.code):
            out.append(Violation(
                "ARCH-GUI-AUDIO-HAL", src.path, src.line(m.start()), f"GUI file calls {m.group(1)}",
                "CoreAudio HAL / AudioUnit device calls block, fail per device and must be serialised with route "
                "changes. Only AudioEngine.swift and the JamStudioViewModel route listener own that sequencing.",
                "Add a helper in live_jam/AudioEngine.swift (or use an existing one such as listAudioInputDevices) "
                f"and call it through {HAL_OWNER}."))
    return out


def rule_graph_barrier(src):
    if not is_production(src.path):
        return []
    guarded = src.call_ranges(r"\b" + BARRIER + r"\b")
    out = []
    for m in re.finditer(r"\.\s*(" + "|".join(GRAPH_MUTATIONS) + r")\s*\(", src.code):
        if not inside(m.start(), guarded):
            out.append(Violation(
                "RT-GRAPH-BARRIER", src.path, src.line(m.start()),
                f"AVAudioEngine graph mutation .{m.group(1)}( outside {BARRIER}",
                "AVAudioEngine reports graph errors (format mismatch, node already attached, device vanished "
                "mid-change) by raising NSException. Swift cannot catch that, so an unguarded call aborts the app "
                "in the middle of a take.",
                f"Wrap it: try {BARRIER}(while: \"<what you are doing>\") {{ engine.{m.group(1)}(...) }} and "
                "surface the thrown error to the caller."))
    return out


def rt_function_ranges(src, header_entries):
    """[(label, range)] for the real-time functions of this file, and [label] for anchors that went missing."""
    found, missing = [], []
    for path, type_name, func in RT_FUNCTIONS:
        if path != src.path:
            continue
        ranges = src.function_ranges(func, within=src.type_ranges(type_name))
        (found.extend((f"{type_name}.{func}", r) for r in ranges) if ranges else missing.append(f"{type_name}.{func}"))
    for m in re.finditer(r'@_cdecl\(\s*"(\w+)"\s*\)\s*(?:\w+\s+)*func\s+(\w+)', src.text):
        if m.group(1) in header_entries:
            found.extend((f"{m.group(2)} (@_cdecl {m.group(1)})", r) for r in src.function_ranges(m.group(2)))
    return found, missing


def rule_rt_callbacks(src, header_entries):
    found, missing = rt_function_ranges(src, header_entries)
    out = [Violation(
        "LINT-ANCHOR", src.path, 0, f"real-time function {label} was not found",
        "The linter guards the audio render path by name. A renamed or moved function would silently lose its "
        "guard.", "Update RT_FUNCTIONS in scripts/lint_repo.py to the new name in the same change.")
        for label in missing]
    for label, (a, b) in found:
        for pattern, kind in RT_BANNED:
            for m in re.finditer(pattern, src.code[a:b]):
                out.append(Violation(
                    "RT-CALLBACK-BLOCKING", src.path, src.line(a + m.start()),
                    f"{kind} `{m.group(0).strip()}` inside real-time function {label}",
                    "This runs on the Core Audio IO thread with a ~2.7 ms deadline at 128 frames. Locks can be "
                    "held by a preempted lower-priority thread and print/NSLog take stdio locks and allocate: "
                    "either one is an audible dropout.",
                    "Hand data across with the existing lock-free paths (the drum command ring, "
                    "RealtimeMicRingBuffer, atomics) and log from the session queue after the callback returns."))
    return out


def rule_timer_tasks(src):
    if not is_production(src.path):
        return []
    periodic = (src.call_ranges(r"\bTimer\s*\.\s*scheduledTimer\b") + src.call_ranges(r"\bCanvas\b(?=\s*[({])")
                + src.call_ranges(r"\bTimelineView\b(?=\s*\()"))
    out = []
    for m in re.finditer(r"\bTask\b\s*(?:\.\s*detached\s*)?(?:\([^(){}]*\)\s*)?\{", src.code):
        if inside(m.start(), periodic):
            out.append(Violation(
                "UI-TIMER-TASK", src.path, src.line(m.start()), "Task { } spawned inside a periodic render closure",
                "Timer / Canvas / TimelineView closures fire 30-120 times a second. A Task per tick is a heap "
                "allocation plus an executor hop per frame, and the hops pile up when the main actor is busy.",
                "Timer.scheduledTimer on the main run loop already runs on the main thread: use "
                "MainActor.assumeIsolated { }. A Canvas must only read precomputed state (StageSignal snapshots); "
                "move the work to the model."))
    return out


def rule_force_unwrap(src):
    if src.path in UNTRUSTED_PARSER_FILES:
        scopes = [("this untrusted-input parser", (0, len(src.code)))]
    else:
        scopes = [(f"{func}()", r) for path, func in UNTRUSTED_PARSER_FUNCTIONS if path == src.path
                  for r in src.function_ranges(func)]
        out = [Violation(
            "LINT-ANCHOR", src.path, 0, f"untrusted-input function {func}() was not found",
            "The linter guards this parser by name. A renamed function would silently lose its guard.",
            "Update UNTRUSTED_PARSER_FUNCTIONS in scripts/lint_repo.py in the same change.")
            for path, func in UNTRUSTED_PARSER_FUNCTIONS if path == src.path and not src.function_ranges(func)]
        if out:
            return out
    out = []
    for label, (a, b) in scopes:
        # A postfix `!` touches the expression on its left; `!=`, `!flag` and `!(...)` do not.
        for m in re.finditer(r"(?<=[\w)\]])!(?!=)", src.code[a:b]):
            start = a + m.start()
            word = re.search(r"(\w+)$", src.code[max(0, start - 12):start])
            kind = {"try": "try!", "as": "as!"}.get(word.group(1) if word else "", "force-unwrap `!`")
            out.append(Violation(
                "PARSE-FORCE-UNWRAP", src.path, src.line(start), f"{kind} in {label}",
                "This code reads bytes the user controls (typed charts, dropped audio files, a WAV left by a "
                "crashed run, model weights on disk). A trap here turns a malformed file into a crash, possibly "
                "on every launch.",
                "Bind with guard let / if let (or try + a thrown error) and return a described failure the UI "
                "can show."))
    return out


def rule_comments(src):
    if not (is_production(src.path) or src.path == RT_HEADER):
        return []
    out = []
    for line, text in src.comments:
        m = ESCAPE_MARKER.search(text) or APOLOGY.search(text)
        if m:
            out.append(Violation(
                "COMMENT-ESCAPE-HATCH", src.path, line, f"escape-hatch comment (`{m.group(0)}`)",
                "A HACK/FIXME/apology comment records a known defect without fixing it. It ages into a "
                "landmine nobody owns.",
                "Fix the root cause now. If it truly cannot be fixed, state the invariant and the reason as "
                "a plain fact (what is true, why) with no marker."))
            continue
        if DIVIDER.match(text.strip()):
            out.append(Violation(
                "COMMENT-NOISE", src.path, line, "decorative divider comment",
                "Banner dividers add scroll length and no information; the comment diet removed them.",
                "Delete it. Type and function names already head each section."))
        elif CHANGELOG.search(text):
            out.append(Violation(
                "COMMENT-NOISE", src.path, line, f"changelog narration in a comment (`{CHANGELOG.search(text).group(0)}`)",
                "Which review round changed a line is history. It belongs in git, goes stale at the next edit and "
                "hides the comments that state real invariants.",
                "Delete it, or rewrite it as the invariant the code maintains (thread ownership, ordering, "
                "units)."))
    return out


def lint_swift(path, text, header_entries):
    src = Source(path, text)
    return (rule_import_boundaries(src) + rule_graph_barrier(src) + rule_rt_callbacks(src, header_entries)
            + rule_timer_tasks(src) + rule_force_unwrap(src) + rule_comments(src))


def lint_rt_header(path, text):
    """The render/capture blocks in RealtimeAudio.h may only forward to their extern C entry point."""
    src, out = Source(path, text), []
    entries = re.findall(r"\bextern\s+OSStatus\s+(\w+)\s*\(", src.code)
    blocks = [(m.end() - 1, src.match(m.end() - 1)) for m in re.finditer(r"\^\s*OSStatus\s*\([^)]*\)\s*\{", src.code)]
    if not entries or not blocks:
        out.append(Violation(
            "LINT-ANCHOR", path, 0, "no `extern OSStatus LJ...` entry point or render block found",
            "The linter derives the real-time entry points from this header.",
            "Keep the render blocks as `^OSStatus(...) { return LJ...(context, ...); }` or update lint_rt_header."))
    for a, b in blocks:
        for m in re.finditer(r"\[|@\w+|\b(?:NSLog|printf|malloc|calloc|free|dispatch_\w+|os_unfair_lock\w*|objc_\w+)\b",
                             src.code[a + 1:b]):
            out.append(Violation(
                "RT-CALLBACK-BLOCKING", path, src.line(a + 1 + m.start()),
                f"`{m.group(0)}` inside a real-time render block",
                "The block body is the Core Audio IO thread. An Objective-C send, @synchronized, a log call or an "
                "allocation there can block or take the runtime lock: an audible dropout.",
                "Keep the block a single `return LJ...(context, ts, frames, buffers);` and do the work in the "
                "@_cdecl Swift function, which the binary gate (--check-rt-binary) proves is ARC- and lock-free."))
    return out + rule_comments(src), set(entries)


# --------------------------------------------------------------------------- docs gates

def enum_cases(src, only=None):
    """{enum name: [(case name, line)]} for the top-level cases of every enum (or just `only`) in a file."""
    enums = {}
    for m in re.finditer(r"\benum\s+(\w+)\b[^{;]*\{", src.code):
        if only and m.group(1) not in only:
            continue
        a, b = m.end(), src.match(m.end() - 1) - 1
        cases, depth, k = [], 0, a
        while k < b:
            c = src.code[k]
            if c in "{([":
                depth += 1
            elif c in "})]":
                depth -= 1
            elif depth == 0 and re.match(r"case\b", src.code[k:k + 5]) and not src.code[k - 1].isalnum():
                k += 4
                while k < b:
                    name = re.compile(r"\s*(?:`?)(\w+)").match(src.code, k)
                    cases.append((name.group(1), src.line(name.start(1))))
                    k, nest = name.end(), 0
                    while k < b and not (nest == 0 and src.code[k] in ",\n"):
                        nest += src.code[k] in "(["
                        nest -= src.code[k] in ")]"
                        k += 1
                    if k >= b or src.code[k] == "\n":
                        break
                    k += 1
                continue
            k += 1
        enums[m.group(1)] = cases
    return enums


def lint_state_charts(sources, doc_text):
    """`sources` = [(path, text, enum names or None for all)]. Every enum needs a `##` section naming it in
    backticks, every case must appear in that section, and every Mermaid state there must be a real case."""
    out = []
    if doc_text is None:
        return [Violation(
            "DOC-STATE-CHART", STATE_CHARTS, 0, "file is missing",
            "The state charts are the reviewable picture of every FSM; agents and humans read them before "
            "touching transitions.", f"Restore {STATE_CHARTS} with one Mermaid stateDiagram-v2 per FSM enum.")]
    sections = []
    for m in re.finditer(r"^##\s+(.*)$", doc_text, re.M):
        if sections:
            sections[-1][2] = m.start()
        sections.append([m.group(1), m.end(), len(doc_text)])
    for path, text, only in sources:
        src = Source(path, text)
        enums = enum_cases(src, only)
        for name in (only or []):
            if name not in enums:
                out.append(Violation(
                    "LINT-ANCHOR", path, 0, f"enum {name} was not found",
                    "The state-chart gate tracks this enum by name.",
                    "Update the enum list in scripts/lint_repo.py (static_checks) in the same change."))
        for enum, cases in enums.items():
            mine = [s for s in sections if f"`{enum}`" in s[0]]
            if not mine:
                line = src.line(re.search(r"\benum\s+" + enum + r"\b", src.code).start())
                out.append(Violation(
                    "DOC-STATE-CHART", path, line, f"enum {enum} has no section in {STATE_CHARTS}",
                    "Every state machine must have a chart that is provably in sync with the source.",
                    f"Add a `## ... `{enum}`` heading to {STATE_CHARTS} with a Mermaid stateDiagram-v2 that "
                    "shows each case and its transitions."))
                continue
            body = "\n".join(doc_text[s[1]:s[2]] for s in mine)
            for case, line in cases:
                if not re.search(r"(?<![\w.])" + re.escape(case) + r"(?!\w)", body):
                    out.append(Violation(
                        "DOC-STATE-CHART", path, line,
                        f"enum case {enum}.{case} is not documented in {STATE_CHARTS}",
                        "The chart no longer matches the code: a state or event exists that no reviewer can see.",
                        f"Add `{case}` (and the transitions into and out of it) to the `{enum}` section of "
                        f"{STATE_CHARTS}."))
    known = {}
    for path, text, only in sources:
        for enum, cases in enum_cases(Source(path, text), only).items():
            known[enum] = {c for c, _ in cases}
    for heading, a, b in sections:
        named = [e for e in known if f"`{e}`" in heading]
        if not named:
            continue
        legal = set().union(*(known[e] for e in named)) | {"[*]"}
        for block in re.finditer(r"```mermaid\n(.*?)```", doc_text[a:b], re.S):
            for t in re.finditer(r"^[ \t]*(\[\*\]|\w+)[ \t]*-->[ \t]*(\[\*\]|\w+)", block.group(1), re.M):
                for state in t.groups():
                    if state not in legal:
                        line = doc_text.count("\n", 0, a + block.start(1) + t.start()) + 1
                        out.append(Violation(
                            "DOC-STATE-CHART", STATE_CHARTS, line,
                            f"chart state `{state}` is not a case of {' / '.join(named)}",
                            "The chart shows a state the code does not have (renamed or deleted case).",
                            "Rename or delete the state in the diagram to match the enum in the source."))
    return out


def lint_agents(text):
    if text is None:
        return [Violation(
            "DOC-AGENTS-BUDGET", AGENTS, 0, "file is missing",
            "AGENTS.md is the entry point every coding agent reads first.",
            f"Restore a root {AGENTS} (<= {AGENTS_MAX_LINES} lines) that points at scripts/verify.sh and the docs.")]
    lines = len(text.splitlines())
    if lines > AGENTS_MAX_LINES:
        return [Violation(
            "DOC-AGENTS-BUDGET", AGENTS, AGENTS_MAX_LINES + 1, f"{lines} lines (budget {AGENTS_MAX_LINES})",
            "Every line is loaded into every agent context. Prose rules are forgotten or misread; deterministic "
            "checks are not.",
            "Move anything checkable into scripts/lint_repo.py or scripts/verify.sh, anything descriptive into "
            "docs/, and keep only judgment calls here.")]
    return []


SCRIPT_GLOBS = ("scripts/*.sh", "scripts/*.py", "evals/*.sh", "evals/*.py", "live_jam/*.sh")
SCREEN_GRAB = re.compile(r"(?:^|[;&|(`]|\s)(screencapture\b|open\s+[^;&|\n]*(?:\.app\b|\$\{?APP))")


def lint_script(rel, text):
    """Automation must never take over the user's screen or speakers."""
    out = []
    for number, line in enumerate(text.splitlines(), 1):
        m = SCREEN_GRAB.search(line.split("#", 1)[0])
        if m:
            out.append(Violation(
                "SCREEN-GRAB", rel, number, f"script runs `{m.group(1).split()[0]}` on the app or the screen",
                "Launching the app or grabbing the screen from automation steals the user's display, focus and audio "
                "device, and proves nothing a headless check cannot.",
                "Render offscreen with ImageRenderer (research/hillclimb_benchmarks/SnapshotMain.swift, stage 8 of "
                "scripts/verify.sh) and assert on the PNG or on view-model state instead."))
    return out


def static_checks(root=REPO):
    def read(rel):
        p = root / rel
        return p.read_text(encoding="utf-8") if p.is_file() else None

    out, header_entries = [], set()
    header = read(RT_HEADER)
    if header is None:
        out.append(Violation("LINT-ANCHOR", RT_HEADER, 0, "file is missing",
                             "The real-time entry points are declared here.", "Restore the header."))
    else:
        found, header_entries = lint_rt_header(RT_HEADER, header)
        out += found
    files = sorted(p.relative_to(root).as_posix() for d in (CORE_DIR, GUI_DIR) for p in (root / d).glob("*.swift"))
    for rel in files:
        out += lint_swift(rel, read(rel), header_entries)
    for rel in sorted({p for p, _, _ in RT_FUNCTIONS} | set(UNTRUSTED_PARSER_FILES)
                      | {p for p, _ in UNTRUSTED_PARSER_FUNCTIONS} | {STATE_MACHINES, VIEW_MODEL}):
        if rel not in files:
            out.append(Violation("LINT-ANCHOR", rel, 0, "guarded file is missing",
                                 "Rules in scripts/lint_repo.py are anchored to this path.",
                                 "Update the path constants in scripts/lint_repo.py in the same change."))
    if STATE_MACHINES in files and VIEW_MODEL in files:
        out += lint_state_charts([(STATE_MACHINES, read(STATE_MACHINES), None),
                                  (VIEW_MODEL, read(VIEW_MODEL), ["StudioPhase"])], read(STATE_CHARTS))
    out += lint_agents(read(AGENTS))
    scripts = sorted({p.relative_to(root).as_posix() for g in SCRIPT_GLOBS for p in root.glob(g)} - {"scripts/lint_repo.py"})
    for rel in scripts:
        out += lint_script(rel, read(rel))
    return out, len(files) + 1 + len(scripts)


# --------------------------------------------------------------------------- binary + bundle gates

def tool(*argv):
    try:
        return subprocess.run(argv, capture_output=True, text=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"lint_repo.py: `{' '.join(argv[:2])} ...` failed: {error}", file=sys.stderr)
        sys.exit(2)


def check_rt_binary(binary):
    """Walks every function reachable from the two render blocks and fails on anything that can block."""
    why = ("Everything reachable from the render blocks runs on the Core Audio IO thread. ARC traffic, ObjC sends, "
           "locks and malloc can each block on another thread; an indirect branch is a call the gate cannot follow.")
    if not Path(binary).is_file():
        return [Violation("RT-BINARY", binary, 0, "binary not found", "The gate disassembles the built app.",
                          "Run ./live_jam/build_app.sh first, then pass FretPositive.app/Contents/MacOS/FretPositive.")]
    symbol_address, out = {}, []
    for line in tool("nm", "-n", binary).splitlines():
        m = re.match(r"^([0-9a-f]{16}) [tT] (\S+)$", line)
        if m:
            symbol_address[m.group(2)] = int(m.group(1), 16)
    functions, label, current = {}, None, None        # start address -> (label, [instruction lines])
    for line in tool("otool", "-tvV", binary).splitlines():
        if line.endswith(":") and not line[:1].isdigit() and not line.startswith(" "):
            label, current = line[:-1], None
            continue
        m = re.match(r"^([0-9a-f]{16})\t", line)
        if not m:
            continue
        if label is not None:
            current = int(m.group(1), 16)
            functions[current] = (label, [])
            label = None
        if current is not None:
            functions[current][1].append(line)
    starts = sorted(functions)

    def owner(address):
        i = bisect.bisect_right(starts, address) - 1
        return starts[i] if i >= 0 else None

    for entry in RT_ENTRY_SYMBOLS:
        if entry not in symbol_address:
            out.append(Violation(
                "RT-BINARY", binary, 0, f"entry symbol {entry} not found",
                "The gate starts from the AVAudioSourceNode / AVAudioSinkNode blocks in RealtimeAudio.h.",
                "Build with ./live_jam/build_app.sh (not stripped). If the block helpers were renamed, update "
                "RT_ENTRY_SYMBOLS in scripts/lint_repo.py."))
            continue
        seen, queue, externals = [], [owner(symbol_address[entry])], {}
        while queue:
            f = queue.pop(0)
            if f is None or f in seen:
                continue
            seen.append(f)
            index = starts.index(f)
            end = starts[index + 1] if index + 1 < len(starts) else 1 << 62
            name = functions[f][0]
            for line in functions[f][1]:
                parts = line.split("\t")
                if len(parts) < 2:
                    continue
                op, args, shown = parts[1], parts[2] if len(parts) > 2 else "", " ".join(line.split())
                if re.fullmatch(r"blr\w*|br\w*", op) and op != "brk":
                    out.append(Violation(
                        "RT-BINARY", binary, 0, f"indirect branch reachable from {entry}: in {name}: {shown}", why,
                        "Find the dynamic dispatch in that function (protocol existential, closure, class method "
                        "that is not final, switch jump table) and make it static: final class, concrete type, "
                        "@inline(__always) or an if-chain."))
                    continue
                for pattern, kind in RT_FORBIDDEN_SYMBOLS:
                    if re.search(pattern, line):
                        out.append(Violation(
                            "RT-BINARY", binary, 0, f"{kind} reachable from {entry}: in {name}: {shown}", why,
                            "Open that Swift function and remove the cause: class references crossing the "
                            "callback (use Unmanaged._withUnsafeGuaranteedRef and unsafe pointers), arrays or "
                            "closures (preallocate, use UnsafeMutablePointer), locks (use the lock-free rings)."))
                if op not in ("bl", "b", "cbz", "cbnz", "tbz", "tbnz") and not op.startswith("b."):
                    continue
                stub = re.search(r"symbol stub for: (\S+)", line)
                if stub:
                    externals.setdefault(stub.group(1), (name, shown))
                    continue
                target = args.split(";")[0].split(",")[-1].strip()
                if target.startswith("0x"):
                    address = int(target, 16)
                elif target in symbol_address:
                    address = symbol_address[target]
                else:
                    externals.setdefault(target, (name, shown))
                    continue
                if f <= address < end:
                    continue
                o = owner(address)
                if o is None:
                    externals.setdefault(target, (name, shown))
                elif o not in seen:
                    queue.append(o)
        for external in sorted(set(externals) - RT_ALLOWED_EXTERNALS):
            name, shown = externals[external]
            if any(re.search(p, external) for p, _ in RT_FORBIDDEN_SYMBOLS):
                continue                              # already reported with its instruction above
            out.append(Violation(
                "RT-BINARY", binary, 0, f"unaudited external call {external} reachable from {entry}: in {name}: {shown}",
                why + " Only calls proven wait-free are allowed: " + ", ".join(sorted(RT_ALLOWED_EXTERNALS)) + ".",
                "Remove the call from the render path, or prove it never locks or allocates and add it to "
                "RT_ALLOWED_EXTERNALS in scripts/lint_repo.py in a reviewed change."))
        print(f"  {entry}: {len(seen)} reachable functions, externals: {' '.join(sorted(externals)) or '(none)'}")
        for f in seen:
            print(f"    {f:#x} {functions[f][0]} ({len(functions[f][1])} instructions)")
    return out


def check_release_bundle(app):
    resources, out = Path(app) / "Contents" / "Resources", []
    if not resources.is_dir():
        return [Violation("RELEASE-BUNDLE", app, 0, "Contents/Resources not found", "This is not a built .app.",
                          "Run ./scripts/package_release.sh (or REDISTRIBUTABLE=1 ./live_jam/build_app.sh) first.")]
    licence_why = ("Apple's Logic Pro sound library licence forbids redistributing its samples; shipping them makes "
                   "every download of the app infringing (see LICENSING_AND_ASSETS.md).")
    if (resources / "kit_socal").exists():
        out.append(Violation(
            "RELEASE-BUNDLE", app, 0, "Contents/Resources/kit_socal is present", licence_why,
            "Build the release with ./scripts/package_release.sh (REDISTRIBUTABLE=1); never copy a development "
            "bundle into dist/."))
    for sample in sorted(p for p in Path(app).rglob("*") if p.is_file() and p.suffix.lower() in BUNDLE_SAMPLE_SUFFIXES):
        out.append(Violation(
            "RELEASE-BUNDLE", app, 0, f"sample / sampler-instrument file in the bundle: {sample.relative_to(app)}",
            licence_why + " The release kit is synthesised at launch and needs no sample files.",
            "Remove the file from the build's resource step in live_jam/build_app.sh."))
    for required in BUNDLE_REQUIRED:
        target = resources / required
        if not target.is_file() or target.stat().st_size == 0:
            out.append(Violation(
                "RELEASE-BUNDLE", app, 0, f"Contents/Resources/{required} is missing or empty",
                "The MIT and third-party licences require their notices to travel with the binary, and the app "
                "cannot transcribe polyphonic guitar without the JIT-MPE weights.",
                f"Restore the `cp ... \"$RES_DIR/{required}\"` step in live_jam/build_app.sh and rebuild."))
    return out


# --------------------------------------------------------------------------- self-test

def self_test():
    """Seeds one violation per rule (and its clean twin) so a rule that stops firing fails the build."""
    entries = {"LJRenderDrums"}
    MIC_RING_FIXTURE = "final class RealtimeMicRingBuffer {\n func push() {}\n func capture() {}\n}\n"
    cases = [
        ("ARCH-CORE-UI-IMPORT", "live_jam/Core.swift", "import Foundation\n@preconcurrency import SwiftUI\n",
         "import Foundation\n// import SwiftUI\nlet s = \"import AppKit\"\n"),
        ("ARCH-GUI-AUDIO-HAL", "live_jam/gui/V.swift", "let e = AVAudioEngine()\n",
         "let e: AVAudioEngine? = nil // AVAudioEngine()\n"),
        ("ARCH-GUI-AUDIO-HAL", "live_jam/gui/V.swift", "AudioUnitSetProperty(u, 0, 0, 0, nil, 0)\n",
         "let name = \"AudioUnitSetProperty(\"\n"),
        ("RT-GRAPH-BARRIER", "live_jam/A.swift", "func f() { engine.attach(node) }\n",
         "func f() throws {\n try withObjCExceptionBarrier(while: \"x\") {\n  if a { engine.attach(n) }\n"
         "  engine.connect(a, to: b, format: nil)\n }\n try? withObjCExceptionBarrier(while: \"y\") { e.detach(n) }\n"
         " log(\"engine.attach(node)\") // engine.detach(node)\n}\n"),
        ("RT-GRAPH-BARRIER", "live_jam/A.swift",
         "func f() throws {\n try withObjCExceptionBarrier(while: \"x\") { a() }\n node.removeTap(onBus: 0)\n}\n", None),
        ("RT-CALLBACK-BLOCKING", "live_jam/StudioDrumRack.swift",
         "final class StudioDrumRack {\n func renderCallback() {}\n func renderInto(left: Int) { print(\"x\") }\n"
         " func activateVoice() {}\n}\n",
         "final class StudioDrumRack {\n let lock = NSLock()\n func load() { print(\"ok\"); lock.lock() }\n"
         " func renderCallback() {}\n func renderInto(left: Int) { let s = \"print(\" /* NSLock */ }\n"
         " func activateVoice() {}\n}\n"),
        ("RT-CALLBACK-BLOCKING", "live_jam/StudioDrumRack.swift",
         "final class StudioDrumRack {\n func renderCallback() {}\n func renderInto() {}\n func activateVoice() {}\n}\n"
         "@_cdecl(\"LJRenderDrums\")\nfunc renderDrums() -> Int32 { gate.withLock { 0 } }\n", None),
        ("LINT-ANCHOR", "live_jam/StudioDrumRack.swift", "final class StudioDrumRack { func renderInto() {} }\n", None),
        ("UI-TIMER-TASK", "live_jam/gui/V.swift",
         "let t = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in\n Task { @MainActor in tick() }\n}\n",
         "let t = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in\n"
         " MainActor.assumeIsolated { tick() }\n}\nButton(\"Go\") { Task { @MainActor in go() } }\n"),
        ("UI-TIMER-TASK", "live_jam/gui/V.swift", "Canvas { ctx, size in\n Task.detached { await f() }\n}\n", None),
        ("PARSE-FORCE-UNWRAP", "live_jam/ChordChart.swift", "let x = Int(token)!\n",
         "if a != b, !flag, !(c && d) { let s = \"wow!\" } // yes!\nlet t = \"\\(a != b)!\"\n"),
        ("PARSE-FORCE-UNWRAP", "live_jam/ChordChart.swift", "let d = try! load()\n", None),
        ("PARSE-FORCE-UNWRAP", "live_jam/JITMPECore.swift", "let s = \"\\(dict[key]!)\"\n", None),
        ("PARSE-FORCE-UNWRAP", "live_jam/AudioEngine.swift",
         "func loadMonoAudioBounded(url: URL, cancel: () -> Bool = { false }) throws -> Int { file.first! }\n"
         "func repairOrphanedWavHeaderIfNeeded() {}\nfunc recoverSessionRecordings() {}\n" + MIC_RING_FIXTURE,
         "func other() -> Int { cache.first! }\n"
         "func loadMonoAudioBounded(url: URL, cancel: () -> Bool = { false }) throws -> Int { 0 }\n"
         "func repairOrphanedWavHeaderIfNeeded() {}\nfunc recoverSessionRecordings() {}\n" + MIC_RING_FIXTURE),
        ("COMMENT-ESCAPE-HATCH", "live_jam/A.swift", "let a = 1 // HACK: until the driver is fixed\n",
         "let a = \"HACK\" // attack/decay template\n"),
        ("COMMENT-ESCAPE-HATCH", "live_jam/A.swift", "/* sorry, this is ugly */\n", None),
        ("COMMENT-NOISE", "live_jam/A.swift", "// ===== Section =====\n", "// MARK: - Section\n"),
        ("COMMENT-NOISE", "live_jam/A.swift", "// Codex v2 P1 fixes\n", "// Phase is measured in turns, not radians.\n"),
    ]
    failures = []
    for rule, path, bad, good in cases:
        if rule not in {v.rule for v in lint_swift(path, bad, entries)}:
            failures.append(f"{rule} did not fire on: {bad!r}")
        if good is not None:
            leaked = [v.render() for v in lint_swift(path, good, entries)]
            if leaked:
                failures.append(f"false positive on clean twin of {rule}: {good!r}\n      " + "\n      ".join(leaked))
    header_bad = ("extern OSStatus LJRenderDrums(void *);\nstatic id f(id o) { return [[N alloc] initWithBlock:\n"
                  "^OSStatus(BOOL *s) { NSLog(@\"x\"); return LJRenderDrums(c); }]; }\n")
    header_good = header_bad.replace("NSLog(@\"x\"); ", "")
    if "RT-CALLBACK-BLOCKING" not in {v.rule for v in lint_rt_header(RT_HEADER, header_bad)[0]}:
        failures.append("RT-CALLBACK-BLOCKING did not fire on a logging render block")
    if lint_rt_header(RT_HEADER, header_good)[0]:
        failures.append("false positive on a clean render block")

    machine = "enum Mode: Equatable {\n case idle\n case groove(tier: Int), ending(hit: Double, stop: Double)\n" \
              " var name: String { switch self { case .idle: return \"i\"; default: return \"x\" } }\n}\n"
    doc_ok = "# Charts\n## Band `Mode`\n```mermaid\nstateDiagram-v2\n [*] --> idle\n idle --> groove: play\n" \
             " groove --> ending\n```\n"
    if lint_state_charts([("live_jam/StateMachines.swift", machine, None)], doc_ok):
        failures.append("false positive on an in-sync state chart")
    for label, doc in (("missing case", doc_ok.replace("ending", "groove")),
                       ("stale chart state", doc_ok.replace("idle --> groove", "idle --> vamp")),
                       ("missing section", "# Charts\n")):
        if "DOC-STATE-CHART" not in {v.rule for v in lint_state_charts([("live_jam/StateMachines.swift", machine, None)], doc)}:
            failures.append(f"DOC-STATE-CHART did not fire on: {label}")
    if not lint_agents("line\n" * (AGENTS_MAX_LINES + 1)) or lint_agents("line\n" * AGENTS_MAX_LINES) or not lint_agents(None):
        failures.append("DOC-AGENTS-BUDGET boundary is wrong")
    grab = 'APP="$ROOT/FretPositive.app"\nopen "$APP"\nscreencapture -x /tmp/shot.png\n'
    if len(lint_script("scripts/x.sh", grab)) != 2:
        failures.append("SCREEN-GRAB did not fire on `open \"$APP\"` and `screencapture`")
    if lint_script("scripts/x.sh", '# never run: open FretPositive.app\nopen_log() { exec 3>"$1"; }\necho "open the app yourself"\n'):
        failures.append("false positive on a script that never launches the app")
    total = len(cases) + 9
    if failures:
        print("lint_repo.py --self-test FAILED:\n  " + "\n  ".join(failures))
        return 1
    print(f"lint_repo.py --self-test: {total} seeded rule checks passed (each rule fires; clean twins stay clean)")
    return 0


# --------------------------------------------------------------------------- entry point

def report(title, violations, scanned):
    for v in violations:
        print(v.render())
    if violations:
        rules = sorted({v.rule for v in violations})
        print(f"\n{title}: FAILED with {len(violations)} violation(s) [{', '.join(rules)}]")
        return 1
    print(f"{title}: OK, 0 violations ({scanned})")
    return 0


def main(argv):
    args, status, ran = list(argv), 0, False
    while args:
        flag = args.pop(0)
        if flag in ("-h", "--help"):
            print(__doc__)
            return 0
        if flag == "--self-test":
            status |= self_test()
        elif flag in ("--check-rt-binary", "--check-release-bundle"):
            if not args:
                print(f"lint_repo.py: {flag} needs a path", file=sys.stderr)
                return 2
            target = args.pop(0)
            if flag == "--check-rt-binary":
                print(f"RT disassembly gate: {target}")
                status |= report("RT disassembly gate", check_rt_binary(target),
                                 "0 ARC / 0 locks / 0 ObjC sends / 0 allocs / 0 indirect branches reachable from "
                                 + " and ".join(RT_ENTRY_SYMBOLS))
            else:
                status |= report("Release-bundle gate", check_release_bundle(target),
                                 f"kit_socal absent, no sample files, {', '.join(BUNDLE_REQUIRED)} present in {target}")
        else:
            print(f"lint_repo.py: unknown argument {flag}\n{__doc__}", file=sys.stderr)
            return 2
        ran = True
    if not ran:
        violations, scanned = static_checks()
        status = report("lint_repo.py", violations, f"{scanned} source files, {STATE_CHARTS}, {AGENTS}")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
