#!/usr/bin/env python3
"""
check_controls.py — a control takes a tap over its whole face, and VoiceOver can say what it does.

Three defects nobody sees on their own phone, all found on 2026-12-28 while driving the app by its
accessibility tree: the profile row in Settings opened only when the tap landed on the letters or
on the chevron, the send button was read out as "Arrow Up Circle", and the switches in Security
had no name at all.

  tap     A Button, NavigationLink or Menu whose label stretches (Spacer, maxWidth: .infinity) and
          draws nothing between its parts. SwiftUI gives a tap only to what is drawn. The label
          says `.contentShape(…)`, or has a background. A label that only calls a view or a helper
          is followed there, and the helper is what gets named.
  name    A control whose label is a picture alone. It needs `.accessibilityLabel(…)`; without one
          VoiceOver reads the symbol's own name, in English.
  switch  A Toggle, Picker, Slider, Stepper or field made with "" for a title. Give it the title and
          `.labelsHidden()`: that hides it from the eye and not from VoiceOver. A field may have a
          `prompt:` instead, which is read out.
  id      A name made of an account's identifier. The avatar of a person without a name was read out
          as 36 letters and digits before the name we give them.

Usage:
  scripts/check_controls.py              check the app and the Mac app
  scripts/check_controls.py self-test    check that each rule still fires, and stays quiet
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCES = ["ConstructMessenger", "Construct Desktop"]

CONTROL = re.compile(r"\b(Button|NavigationLink|Menu|ShareLink|PhotosPicker)\b[ \t]*(?=[({])")
UNTITLED = re.compile(r'\b(Toggle|Picker|Slider|Stepper|TextField|SecureField)\(\s*""')
DEFINITION = re.compile(r"\b(struct|func|var)\s+(\w+)")
CALL = re.compile(r"(?<![\w.])(\w+)\s*(?=[({])|(?<![\w.:])([a-z]\w*)(?![\w(:.])")
STRETCHES = re.compile(r"\bSpacer\(|maxWidth:\s*\.infinity")
TAKES_TAPS = re.compile(r"\.contentShape\(|\.background\(|\.background\s*\{|\.glassEffect|\.ctGlass")
PICTURE = re.compile(r"\bImage\(")
WORDS = re.compile(r"\bText\(|\bLabel\(")
STACK = re.compile(r"\b(?:[HVZ]Stack|Lazy[HV]Stack|Grid|GridRow)\b\s*(?=[({])")
SPOKEN_ID = re.compile(r"\.accessibility(?:Label|Value)\([^\n]*\bText\((?:verbatim:\s*)?(?:\w+\.)*(?:\w+Id|id)\)")
NAMED = re.compile(r"\.accessibilityLabel\(|\.accessibilityHidden\(true\)")


def masked(source):
    """`source` with comments and the insides of strings blanked, every offset kept."""
    out = list(source)

    def blank(a, b):
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "

    def string(i):
        triple = source.startswith('"""', i)
        end = '"""' if triple else '"'
        i += len(end)
        while i < len(source) and not source.startswith(end, i):
            if source.startswith("\\(", i):
                j = code(i + 2, ")")
                blank(i, j + 1)
                i = j + 1
            elif source[i] == "\\":
                blank(i, min(i + 2, len(source)))
                i += 2
            else:
                blank(i, i + 1)
                i += 1
        return i + len(end)

    def code(i, until=None):
        depth = 0
        while i < len(source):
            c = source[i]
            if source.startswith("//", i):
                j = source.find("\n", i)
                j = len(source) if j < 0 else j
                blank(i, j)
                i = j
            elif source.startswith("/*", i):
                j = source.find("*/", i)
                j = len(source) if j < 0 else j + 2
                blank(i, j)
                i = j
            elif c == '"':
                i = string(i)
            elif until and c == "(":
                depth += 1
                i += 1
            elif until and c == ")":
                if depth == 0:
                    return i
                depth -= 1
                i += 1
            else:
                i += 1
        return i

    code(0)
    return "".join(out)


def closing(text, i):
    """The offset just past the bracket that closes the one at `i`."""
    depth = 0
    for j in range(i, len(text)):
        if text[j] in "({[":
            depth += 1
        elif text[j] in ")}]":
            depth -= 1
            if depth == 0:
                return j + 1
    return len(text)


def outside_stacks(text):
    """`text` without what is inside its stacks: what is left is put on the row, not on a part."""
    out, at = [], 0
    while True:
        m = STACK.search(text, at)
        if not m:
            return "".join(out) + text[at:]
        out.append(text[at:m.end()])
        at = m.end()
        if text[at] == "(":
            at = closing(text, at)
        brace = spaces(text, at)
        at = closing(text, brace) if brace < len(text) and text[brace] == "{" else at


def takes_taps(text):
    return bool(TAKES_TAPS.search(outside_stacks(text)))


def spaces(text, i):
    while i < len(text) and text[i].isspace():
        i += 1
    return i


def own_type(path):
    return pathlib.PurePath(path).stem.split("+")[0]


class Control:
    """One control in masked source: its label's text and the modifiers put on it."""

    def __init__(self, text, match):
        self.kind = match[1]
        at = match.end()
        arguments = ""
        if text[at] == "(":
            end = closing(text, at)
            arguments, at = text[at:end], end
        closures = []
        while True:
            start = spaces(text, at)
            named = re.compile(r"(?:(\w+):\s*)?\{").match(text, start)
            if not named or (closures and not named[1]):
                break
            end = closing(text, named.end() - 1)
            closures.append((named[1], text[named.end() - 1:end]))
            at = end
        self.modifiers = ""
        while True:
            start = spaces(text, at)
            name = re.compile(r"\.\w+").match(text, start)
            if not name:
                break
            end = name.end()
            while end < len(text) and text[end] in "({":
                end = closing(text, end)
                brace = spaces(text, end)
                if brace < len(text) and text[brace] == "{" and "\n" not in text[end:brace]:
                    end = brace
            self.modifiers += text[start:end]
            at = end
        self.label = self._label(arguments, closures)

    def _label(self, arguments, closures):
        by_name = [body for name, body in closures if name == "label"]
        if by_name:
            return by_name[-1]
        inline = re.search(r"\blabel:\s*(?=\{)", arguments)
        if inline:
            return arguments[inline.end():closing(arguments, inline.end())]
        # `Button(action: f) { label }` and `NavigationLink(value: v) { label }`; a lone closure of
        # a Button with a title is its action.
        if closures and re.search(r"\b(action|value|destination|item|items|selection):", arguments):
            return closures[0][1]
        return ""


class Sources:
    def __init__(self, files):
        self.text = {path: masked(source) for path, source in files.items()}
        self.definitions = {}
        for path, text in self.text.items():
            for m in DEFINITION.finditer(text):
                at = m.end()
                line_end = text.find("\n", at)
                if m[1] == "func":
                    at = closing(text, text.find("(", at))
                brace = text.find("{", at)
                if brace < 0 or (m[1] == "var" and (line_end >= 0 and brace > line_end or "=" in text[at:brace])):
                    continue
                body = text[brace:closing(text, brace)]
                line = text.count("\n", 0, m.start()) + 1
                self.definitions.setdefault(m[2], []).append((path, line, body))

    def dead_label(self, path, label, depth=0, seen=()):
        """Where a label that stretches and draws nothing in between is written, or None."""
        if takes_taps(label):
            return None
        if STRETCHES.search(label):
            return "here"
        if depth == 3:
            return None
        for m in CALL.finditer(label):
            name = m[1] or m[2]
            if name in seen:
                continue
            if name in ("body", "label", "content"):
                continue
            found = self.definitions.get(name, [])
            # A view is known everywhere; a helper only in its own type's files (`ChatView+Bar.swift`).
            near = [d for d in found if own_type(d[0]) == own_type(path)]
            for where, line, body in near or (found if name[0].isupper() else []):
                if takes_taps(body):
                    continue
                if STRETCHES.search(body):
                    return f"{where}:{line} {name}"
                inner = self.dead_label(where, body, depth + 1, (*seen, name))
                if inner and inner != "here":
                    return inner
        return None

    def has_words(self, path, label):
        """Text in the label itself, or in a view or helper of this file it calls."""
        if WORDS.search(label):
            return True
        calls = {m[1] for m in CALL.finditer(label) if m[1]}
        return any(where == path and WORDS.search(body)
                   for name in calls for where, _, body in self.definitions.get(name, []))

    def problems(self):
        found = {}
        for path, text in self.text.items():
            for m in CONTROL.finditer(text):
                control = Control(text, m)
                at = f"{path}:{text.count(chr(10), 0, m.start()) + 1}"
                if not control.label:
                    continue
                if not TAKES_TAPS.search(control.modifiers):
                    where = self.dead_label(path, control.label)
                    if where:
                        place = at if where == "here" else where.split(" ")[0]
                        name = control.kind if where == "here" else where.split(" ")[1]
                        found[place, "tap"] = f"{place}: {name} takes a tap only where it draws — add .contentShape(Rectangle())"
                whole = control.label + control.modifiers
                if PICTURE.search(control.label) and not self.has_words(path, control.label) and not NAMED.search(whole):
                    found[at, "name"] = f"{at}: {control.kind} is a picture with no name — add .accessibilityLabel(…)"
            for m in UNTITLED.finditer(text):
                arguments = text[m.end(1):closing(text, m.end(1))]
                rest = text[closing(text, m.end(1)):][:600].split(m[1] + "(")[0]
                if "prompt:" in arguments or NAMED.search(rest):
                    continue
                at = f"{path}:{text.count(chr(10), 0, m.start()) + 1}"
                found[at, "switch"] = f"{at}: {m[1]} has no title — give it one and .labelsHidden()"
            for m in SPOKEN_ID.finditer(text):
                at = f"{path}:{text.count(chr(10), 0, m.start()) + 1}"
                found[at, "id"] = f"{at}: VoiceOver would spell an identifier"
        return [found[k] for k in sorted(found)]


def self_test():
    row = 'HStack { Text("a") ; Spacer() ; Image(systemName: "chevron.right") }'
    fires = {
        "a stretched label": f"Button {{ go() }} label: {{ {row} }}.buttonStyle(.plain)",
        "a stretched link": f"NavigationLink {{ Next() }} label: {{ {row} }}",
        "a helper row": f"Button {{ go() }} label: {{ row }}\nvar row: some View {{ {row} }}",
        "a helper with arguments": f'Button(action: go) {{ row("a") }}\nfunc row(_ t: String) -> some View {{ {row} }}',
        "a view of its own": f"Button {{ go() }} label: {{ PersonRow(id: id) }}\nstruct PersonRow: View {{ var body: some View {{ {row} }} }}",
        "a shape named in a comment": f"Button {{ go() }} label: {{ {row} // .contentShape(Rectangle())\n }}",
        "a background on a part": f'Button {{ go() }} label: {{ HStack {{ Text("1").background(Color.red) ; Spacer() }} }}',
        "a picture": 'Button { go() } label: { Image(systemName: "arrow.up") }.help("Send")',
        "a picture with action:": 'Button(action: go) { Image(systemName: "arrow.up") }',
        "an identifier for a name": 'Avatar().accessibilityLabel(name.isEmpty ? Text(verbatim: userId) : Text(name))',
        "an untitled switch": 'Toggle("", isOn: $on).labelsHidden()',
    }
    quiet = {
        "a shape in the label": f"Button {{ go() }} label: {{ {row}.contentShape(Rectangle()) }}",
        "a shape on the control": f"Button {{ go() }} label: {{ {row} }}.contentShape(Rectangle())",
        "a background": f"Button {{ go() }} label: {{ {row}.background(Color.red) }}",
        "a helper with a shape": f"Button {{ go() }} label: {{ row }}\nvar row: some View {{ {row}.contentShape(Rectangle()) }}",
        "a named picture": 'Button { go() } label: { Image(systemName: "arrow.up") }.buttonStyle(.plain).accessibilityLabel(Text("send"))',
        "a picture and words": 'Button { go() } label: { Image(systemName: "arrow.up"); Text("Send") }',
        "a helper of another type": "Button { go() } label: { line }",
        "a picture beside a helper's words": 'Button { go() } label: { row("a") { Image(systemName: "x") }.contentShape(Rectangle()) }\nfunc row(_ t: String) -> some View { Text(t) }',
        "an identifier to look up by": 'Ring().accessibilityValue(Text(progress(for: messageId)))',
        "a name for a name": 'Avatar().accessibilityLabel(Text(displayName))',
        "words alone": 'Button("Send") { go() }',
        "an action that draws nothing": 'Button("Send") { Image(systemName: "x") }',
        "a titled switch": 'Toggle(LocalizedStringKey("k"), isOn: $on).labelsHidden()',
        "a field with a prompt": 'TextField("", text: $t, prompt: Text("Search"))',
    }
    wrong = [f"missed: {k}" for k, v in fires.items() if len(Sources({"a.swift": v}).problems()) != 1]
    wrong += [f"false alarm: {k}" for k, v in quiet.items() if Sources({"a.swift": v}).problems()]
    for line in wrong:
        print(f"✗ self-test {line}")
    return 1 if wrong else 0


def main():
    if sys.argv[1:] == ["self-test"]:
        return self_test()
    files = {
        str(p.relative_to(ROOT)): p.read_text(encoding="utf-8")
        for top in SOURCES for p in sorted((ROOT / top).rglob("*.swift"))
        if "Generated" not in p.parts
    }
    if len(files) < 100:
        print(f"✗ only {len(files)} Swift files found — the check looks in the wrong place")
        return 1
    problems = Sources(files).problems()
    for line in problems:
        print(f"✗ {line}")
    print(f"controls: {len(problems)} problem(s) in {len(files)} files")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
