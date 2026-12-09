import ast
import bisect
import hashlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import tokenize
from dataclasses import dataclass, field

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ODIN_TOKENIZER = os.path.join(ROOT, "tools", "odin_comments", "main.odin")
EXE = ".exe" if os.name == "nt" else ""

DEPENDENCIES = (
    "tree-sitter==0.27.0",
    "tree-sitter-bash==0.25.1",
    "tree-sitter-javascript==0.25.0",
    "tree-sitter-json==0.24.8",
    "tree-sitter-toml==0.7.0",
    "tree-sitter-typescript==0.23.2",
    "tree-sitter-yaml==0.7.2",
)

PUBLIC_PROSE = {"README.md", "SPEC.md", "LICENSE", "LICENSE.md", "LICENSE.txt", "COPYING", "NOTICE"}
GENERATED = {"odin.lock", "package-lock.json"}
PROSE_EXTENSIONS = {
    "md", "mdx", "markdown", "mdown", "mkd", "txt", "text", "rst", "adoc", "asciidoc", "asc", "org", "textile", "rtf", "tex",
    "wiki", "mediawiki", "pod", "rdoc", "creole", "doc", "docx", "odt", "pdf", "pages", "nfo",
}
BINARY_EXTENSIONS = {"png", "jpg", "jpeg", "gif", "webp", "avif", "ico", "woff", "woff2", "ttf", "otf", "wasm"}
BY_NAME = {".gitignore": "ignore", ".gitattributes": "ignore", ".dockerignore": "ignore"}
BY_EXTENSION = {
    "ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "tsx",
    "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascript",
    "json": "json", "odin": "odin", "py": "python", "luau": "luau",
    "sh": "shell", "bash": "shell", "toml": "toml", "yml": "yaml", "yaml": "yaml",
}
BY_INTERPRETER = {"sh": "shell", "bash": "shell", "python": "python", "python3": "python"}
HASH_COMMENTED = {"python", "shell", "toml", "yaml", "ignore"}
SCRIPTS = {"typescript", "tsx", "javascript"}
WORKFLOW_DIR = ".github/"

LEGAL_NOTICES = ("SPDX-License-Identifier: ", "SPDX-FileCopyrightText: ")
SAFETY = "SAFETY: "
WORK_MARKERS = ("TODO", "FIXME", "XXX", "HACK")
SCRIPT_DIRECTIVES = {
    "// @ts-expect-error",
    "/* @vite-ignore */",
    "/*#__PURE__*/",
    "/* #__PURE__ */",
    "/*@__PURE__*/",
    "/* @__PURE__ */",
}
NO_COMMENTS = "ZSP001"
NO_PROSE = "ZSP002"


class Untokenizable(Exception):
    pass


@dataclass(order=True)
class Finding:
    path: str
    line: int
    column: int
    rule: str
    message: str

    def __str__(self):
        return f"{self.path}:{self.line}:{self.column}: {self.rule} {self.message}"


def git(*args, stdin=None):
    ran = subprocess.run(["git", *args], cwd=ROOT, input=stdin, capture_output=True)
    if ran.returncode != 0:
        raise SystemExit(f"x: git {' '.join(args)}: {ran.stderr.decode(errors='replace').strip()}")
    return ran.stdout


def nul_separated(out):
    return [entry.decode("utf-8", "surrogateescape") for entry in out.split(b"\0") if entry]


class Worktree:
    def __init__(self):
        listed = nul_separated(git("ls-files", "-z", "--cached", "--others", "--exclude-standard"))
        self.paths = sorted({path for path in listed if os.path.isfile(os.path.join(ROOT, path)) and not os.path.islink(os.path.join(ROOT, path))})

    def read(self, path):
        with open(os.path.join(ROOT, path), "rb") as f:
            return f.read()


class Revision:
    def __init__(self, rev):
        objects, paths = [], []
        for entry in nul_separated(git("ls-tree", "-r", "-z", "--full-tree", rev)):
            meta, path = entry.split("\t", 1)
            mode, kind, obj = meta.split(" ")
            if kind != "blob":
                raise SystemExit(f"x: {rev} has {path}, which lint cannot read")
            if mode == "120000":
                continue
            objects.append(obj)
            paths.append(path)
        out = git("cat-file", "--batch", stdin="".join(f"{obj}\n" for obj in objects).encode())
        self.contents, at = {}, 0
        for path in paths:
            end = out.index(b"\n", at)
            size = int(out[at:end].split(b" ")[2])
            self.contents[path] = out[end + 1 : end + 1 + size]
            at = end + 1 + size + 1
        self.paths = sorted(paths)

    def read(self, path):
        return self.contents[path]


class Given:
    def __init__(self, contents):
        self.contents = contents
        self.paths = sorted(contents)

    def read(self, path):
        return self.contents[path]


def tree_sitter():
    pins = "\n".join(DEPENDENCIES) + f"\n{sys.version_info.major}.{sys.version_info.minor}"
    place = os.path.join(ROOT, "build", "lint-deps-" + hashlib.sha256(pins.encode()).hexdigest()[:12])
    if not os.path.isdir(place):
        os.makedirs(os.path.join(ROOT, "build"), exist_ok=True)
        fresh = tempfile.mkdtemp(prefix="lint-deps-", dir=os.path.join(ROOT, "build"))
        ran = subprocess.run(
            [sys.executable, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "--no-input",
             "--only-binary", ":all:", "--target", fresh, *DEPENDENCIES],
            capture_output=True,
        )
        if ran.returncode != 0:
            shutil.rmtree(fresh, ignore_errors=True)
            raise SystemExit(f"x: lint could not install its tokenizers ({', '.join(DEPENDENCIES)}): {ran.stderr.decode(errors='replace').strip()}")
        try:
            os.rename(fresh, place)
        except OSError:
            shutil.rmtree(fresh, ignore_errors=True)
    if place not in sys.path:
        sys.path.insert(0, place)
    import tree_sitter
    return tree_sitter


@dataclass
class Grammars:
    parsers: dict = field(default_factory=dict)

    def parser(self, name):
        if name not in self.parsers:
            ts = tree_sitter()
            if name == "typescript":
                import tree_sitter_typescript as grammar
                language = grammar.language_typescript()
            elif name == "tsx":
                import tree_sitter_typescript as grammar
                language = grammar.language_tsx()
            else:
                grammar = __import__("tree_sitter_" + name)
                language = grammar.language()
            self.parsers[name] = ts.Parser(ts.Language(language))
        return self.parsers[name]

    def parse(self, name, source):
        tree = self.parser(name).parse(source)
        if tree.root_node.has_error:
            raise Untokenizable(f"does not parse as {name} at line {first_error(tree.root_node).start_point[0] + 1}")
        return tree


def first_error(node):
    while True:
        if node.is_error or node.is_missing:
            return node
        child = next((child for child in node.children if child.has_error or child.is_error or child.is_missing), None)
        if child is None:
            return node
        node = child


def nodes(tree):
    cursor = tree.walk()
    while True:
        yield cursor.node
        if cursor.goto_first_child():
            continue
        while not cursor.goto_next_sibling():
            if not cursor.goto_parent():
                return


def syntax_tree_comments(grammars, name, source):
    return [(node.start_byte, node.end_byte) for node in nodes(grammars.parse(name, source)) if node.type in ("comment", "html_comment")]


def yaml_comments(grammars, path, source):
    tree = grammars.parse("yaml", source)
    comments = [(node.start_byte, node.end_byte) for node in nodes(tree) if node.type == "comment"]
    if path.startswith(WORKFLOW_DIR):
        for node in nodes(tree):
            if node.type == "block_mapping_pair" and node.child_by_field_name("key") is not None:
                key = source[node.child_by_field_name("key").start_byte : node.child_by_field_name("key").end_byte]
                value = node.child_by_field_name("value")
                if key == b"run" and value is not None:
                    scalar = next((n for n in nodes_under(value) if n.type == "block_scalar"), None)
                    if scalar is not None and source[scalar.start_byte : scalar.start_byte + 1] == b"|":
                        comments += embedded_shell_comments(grammars, source, scalar.start_byte, scalar.end_byte)
    return sorted(comments)


def nodes_under(node):
    yield node
    for child in node.children:
        yield from nodes_under(child)


def without_expressions(script):
    out, at = bytearray(), 0
    while True:
        start = script.find(b"${{", at)
        if start < 0:
            out += script[at:]
            return bytes(out)
        end = script.find(b"}}", start)
        if end < 0:
            raise Untokenizable("a ${{ expression }} is never closed")
        out += script[at:start] + b"_" * (end + 2 - start)
        at = end + 2


def embedded_shell_comments(grammars, source, start, end):
    first = source.index(b"\n", start) + 1 if b"\n" in source[start:end] else end
    lines, at = [], first
    while at < end:
        stop = source.find(b"\n", at, end)
        stop = end if stop < 0 else stop + 1
        lines.append((at, source[at:stop]))
        at = stop
    filled = [line for _, line in lines if line.strip()]
    if not filled:
        return []
    indent = min(len(line) - len(line.lstrip(b" ")) for line in filled)
    script, places = bytearray(), []
    for at, line in lines:
        cut = line[indent:] if line.strip() else line.lstrip(b" ")
        places.append((len(script), at + len(line) - len(cut)))
        script += cut
    found = syntax_tree_comments(grammars, "bash", without_expressions(bytes(script)))

    def raw(offset):
        base, place = next((base, place) for base, place in reversed(places) if base <= offset)
        return place + offset - base

    return [(raw(s), raw(e)) for s, e in found]


def python_comments(source):
    try:
        tree = ast.parse(source)
    except (SyntaxError, ValueError) as error:
        raise Untokenizable(f"does not parse as Python at line {getattr(error, 'lineno', 1)}")
    lines = source.split(b"\n")
    starts = [0]
    for line in lines:
        starts.append(starts[-1] + len(line) + 1)

    def offset(row, column_chars):
        return starts[row - 1] + len(lines[row - 1].decode("utf-8")[:column_chars].encode("utf-8"))

    ranges = []
    try:
        for token in tokenize.tokenize(io.BytesIO(source).readline):
            if token.type == tokenize.COMMENT:
                ranges.append((offset(*token.start), offset(*token.end)))
    except (tokenize.TokenError, SyntaxError) as error:
        raise Untokenizable(f"does not tokenize as Python: {error}")
    for node in ast.walk(tree):
        if isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
            ranges.append((starts[node.lineno - 1] + node.col_offset, starts[node.end_lineno - 1] + node.end_col_offset))
    return sorted(ranges)


def luau_comments(source):
    import json
    program = shutil.which("luau-ast")
    if program is None:
        raise Untokenizable("no luau-ast, Luau's parser, on PATH: it comes with Luau's release, as luau-analyze does")
    with tempfile.TemporaryDirectory() as folder:
        file = os.path.join(folder, "source.luau")
        with open(file, "wb") as f:
            f.write(source)
        ran = subprocess.run([program, file], capture_output=True)
    if ran.returncode != 0:
        said = ran.stdout.decode(errors="replace").split("\n{")[0].strip() or ran.stderr.decode(errors="replace").strip()
        raise Untokenizable(f"does not parse as Luau: {said}")
    starts = [0]
    for line in source.split(b"\n"):
        starts.append(starts[-1] + len(line) + 1)

    def offset(place):
        row, column = place.strip().split(",")
        return starts[int(row)] + int(column)

    ranges = []
    for comment in json.loads(ran.stdout.decode("utf-8", "replace"))["commentLocations"]:
        first, last = comment["location"].split(" - ")
        ranges.append((offset(first), offset(last)))
    return ranges


def ignore_comments(source):
    ranges, at = [], 0
    for line in source.split(b"\n"):
        if line.startswith(b"#"):
            ranges.append((at, at + len(line.rstrip(b"\r"))))
        at += len(line) + 1
    return ranges


class Odin:
    def __init__(self):
        self.program = None

    def build(self):
        compiler = shutil.which("odin")
        if compiler is None:
            raise SystemExit("x: lint needs odin on PATH, to build its Odin tokenizer (tools/odin_comments)")
        with open(ODIN_TOKENIZER, "rb") as f:
            source = f.read()
        key = hashlib.sha256(os.path.realpath(compiler).encode() + b"\0" + source).hexdigest()[:16]
        program = os.path.join(ROOT, "build", f"odin-comments-{key}{EXE}")
        if not os.path.isfile(program):
            os.makedirs(os.path.join(ROOT, "build"), exist_ok=True)
            fresh = program + f".{os.getpid()}{EXE}"
            ran = subprocess.run([compiler, "build", os.path.dirname(ODIN_TOKENIZER), f"-out:{fresh}", "-vet", "-strict-style"], capture_output=True)
            if ran.returncode != 0:
                raise SystemExit(f"x: building tools/odin_comments failed: {(ran.stdout + ran.stderr).decode(errors='replace').strip()}")
            os.replace(fresh, program)
        return program

    def comments(self, sources):
        if not sources:
            return []
        if self.program is None:
            self.program = self.build()
        given = b"".join(str(len(source)).encode() + b"\n" + source for source in sources)
        ran = subprocess.run([self.program], input=given, capture_output=True)
        if ran.returncode != 0:
            raise SystemExit(f"x: the Odin tokenizer failed: {ran.stderr.decode(errors='replace').strip()}")
        said, ranges, each = [], [], ran.stdout.decode().split("\n")
        for line in each:
            if line in (".", "!"):
                said.append(ranges if line == "." else Untokenizable("does not tokenize as Odin"))
                ranges = []
            elif line:
                start, end = line.split(" ")
                ranges.append((int(start), int(end)))
        if len(said) != len(sources):
            raise SystemExit("x: the Odin tokenizer said something else")
        return said


def base(path):
    return path.rsplit("/", 1)[-1]


def interpreter(source):
    first = source.split(b"\n", 1)[0]
    if not first.startswith(b"#!"):
        return None
    words = first[2:].decode(errors="replace").split()
    if not words:
        return None
    program = base(words[0])
    if program == "env":
        program = next((word for word in words[1:] if not word.startswith("-")), "")
    return base(program)


def is_binary(source):
    return b"\0" in source[:8000]


def classify(path, source):
    if path in PUBLIC_PROSE:
        return "public prose"
    name = base(path)
    if name in GENERATED:
        return "generated"
    extension = name.rsplit(".", 1)[1] if "." in name.lstrip(".") else None
    lower = extension.lower() if extension else None
    if lower in BINARY_EXTENSIONS:
        return "binary" if is_binary(source) else "unknown"
    if is_binary(source):
        return "unknown"
    if lower in PROSE_EXTENSIONS:
        return "prose"
    if name in BY_NAME:
        return BY_NAME[name]
    if extension is None:
        return BY_INTERPRETER.get(interpreter(source), "unknown")
    return BY_EXTENSION.get(extension, "unknown")


def body(language, text):
    if language in HASH_COMMENTED:
        inner = text[1:] if text.startswith("#") else text
        if language == "python" and not text.startswith("#"):
            quote = min(at for at in (text.find('"'), text.find("'"), len(text)) if at >= 0)
            inner = text[quote:].strip("\"'")
    elif language == "luau":
        inner = text[2:] if text.startswith("--") else text
        if inner.startswith("["):
            close = inner.find("[", 1)
            inner = inner[close + 1 :] if close > 0 else inner
            inner = inner.rstrip("]=")
    elif text.startswith("//"):
        inner = text[2:]
    elif text.startswith("/*") and text.endswith("*/"):
        inner = text[2:-2]
    else:
        inner = text
    return inner.lstrip("/!*").strip()


def is_directive(language, source, start, end):
    text = source[start:end]
    if start == 0 and text.startswith("#!"):
        return True
    if language in SCRIPTS:
        return text in SCRIPT_DIRECTIVES or (text.startswith("/// <reference ") and text.endswith("/>"))
    if language == "luau":
        return text.startswith("--!") and all(not line.strip() or line.lstrip().startswith("--!") for line in source[:start].split("\n"))
    return False


def allowed(language, source, start, end):
    said = body(language, source[start:end])
    return is_directive(language, source, start, end) or said.startswith(LEGAL_NOTICES) or said.startswith(SAFETY)


def line_starts(source, newline):
    starts, at = [0], source.find(newline)
    while at >= 0:
        starts.append(at + 1)
        at = source.find(newline, at + 1)
    return starts


def position(starts, offset):
    line = bisect.bisect_right(starts, offset)
    return line, offset - starts[line - 1] + 1


def excerpt(text):
    first = text.split("\n", 1)[0]
    return first[:71] + "…" if len(first) > 72 else first


def advice(said):
    if said.upper().startswith(WORK_MARKERS):
        return "track the work as an issue, not in the code"
    if not any(c.isalnum() for c in said):
        return "decoration: let the structure of the code separate it"
    return "say it with a name, a type, the structure or an assertion, then delete it"


def comment(path, language, source, starts, start, end):
    line, column = position(starts, start)
    text = source[start:end]
    kind = "docstring" if language == "python" and not text.startswith("#") else "comment"
    return Finding(path, line, column, NO_COMMENTS, f"{kind}: {advice(body(language, text))}  {excerpt(text)}")


def untokenizable(path, error):
    return Finding(path, 1, 1, NO_COMMENTS, f"cannot tokenize, so its comments cannot be checked: {error}")


def prose(path):
    return Finding(path, 1, 1, NO_PROSE, "prose documentation: put rules in ./x lint and meaning in names and types; only a root README.md, SPEC.md and license files are prose")


def unknown(path):
    return Finding(path, 1, 1, NO_PROSE, "no tokenizer for this kind of file, so lint cannot see what it says: give it one in tools/lint.py")


def char_ranges(source_bytes, text, ranges):
    if len(source_bytes) == len(text):
        return ranges
    chars, at, count = {}, 0, 0
    for offset in sorted({offset for pair in ranges for offset in pair}):
        count += len(source_bytes[at:offset].decode("utf-8"))
        chars[offset], at = count, offset
    return [(chars[start], chars[end]) for start, end in ranges]


def comment_ranges(grammars, language, path, source):
    if language == "python":
        return python_comments(source)
    if language == "luau":
        return luau_comments(source)
    if language == "ignore":
        return ignore_comments(source)
    if language == "yaml":
        return yaml_comments(grammars, path, source)
    if language == "shell":
        return syntax_tree_comments(grammars, "bash", source)
    return syntax_tree_comments(grammars, language, source)


def lint(files, selected):
    grammars, odin, findings = Grammars(), Odin(), []
    odin_files = []
    for path in selected:
        source = files.read(path)
        kind = classify(path, source)
        if kind in ("binary", "generated", "public prose"):
            continue
        if kind == "prose":
            findings.append(prose(path))
            continue
        if kind == "unknown":
            findings.append(unknown(path))
            continue
        try:
            text = source.decode("utf-8")
        except UnicodeDecodeError:
            findings.append(untokenizable(path, "not UTF-8"))
            continue
        if kind == "odin":
            odin_files.append((path, source, text))
            continue
        try:
            ranges = comment_ranges(grammars, kind, path, source)
        except Untokenizable as error:
            findings.append(untokenizable(path, str(error)))
            continue
        findings += judged(path, kind, source, text, ranges)
    for (path, source, text), ranges in zip(odin_files, odin.comments([source for _, source, _ in odin_files])):
        if isinstance(ranges, Untokenizable):
            findings.append(untokenizable(path, str(ranges)))
        else:
            findings += judged(path, "odin", source, text, ranges)
    return sorted(findings)


def judged(path, language, source, text, ranges):
    starts = line_starts(text, "\n")
    return [comment(path, language, text, starts, start, end) for start, end in char_ranges(source, text, ranges) if not allowed(language, text, start, end)]


def wanted(args):
    here = os.getcwd()
    out = []
    for arg in args:
        full = os.path.realpath(os.path.join(here, arg))
        relative = os.path.relpath(full, os.path.realpath(ROOT)).replace(os.sep, "/")
        if relative.startswith(".."):
            raise SystemExit(f"x: {arg} is not in {ROOT}")
        out.append("" if relative == "." else relative)
    return out


def run(args):
    rev = None
    if args[:1] == ["--rev"]:
        if len(args) < 2:
            raise SystemExit("x: --rev needs a commit")
        rev, args = args[1], args[2:]
    files = Revision(rev) if rev else Worktree()
    wants = wanted(args)
    selected = [path for path in files.paths if not wants or any(want == "" or path == want or path.startswith(want + "/") for want in wants)]
    findings = lint(files, selected)
    for finding in findings:
        print(finding)
    place = f" in {rev[:12]}" if rev else ""
    if findings:
        print(f"lint: {len(findings)} problems{place}", file=sys.stderr)
    else:
        print(f"lint: {len(selected)} files clean{place}", file=sys.stderr)
    return not findings


def pre_push():
    pushed = sorted({line.split(" ")[1] for line in sys.stdin.read().splitlines() if len(line.split(" ")) > 1 and line.split(" ")[1].strip("0")})
    clean = True
    for obj in pushed:
        clean = run(["--rev", obj]) and clean
    return clean


FIXTURES = {
    "zsp/a.odin": ("package a\n\n// a line\nx :: \"// a string\" /* a block */\ny :: `/* raw */`\n/* outer /* nested */ */\n", [3, 4, 6]),
    "zsp/allowed.odin": ("#+build linux\n#+private\npackage a\n// SPDX-License-Identifier: MIT\n// SAFETY: the pointer outlives the call\nz :: 1\n", []),
    "zsp/shebang.odin": ("#!/usr/bin/env odin\npackage a\n", []),
    "zsp/work.odin": ("package a\n// TODO: later\n// ------\n", [2, 3]),
    "zsp/bad.odin": ("package a\nx :: \"never closed\n", [1]),
    "tools/a.py": ("#!/usr/bin/env python3\n\"\"\"A docstring.\"\"\"\nx = \"# a string\"  # a comment\ny = f\"{x}#\"\n\n\ndef f():\n    '''Another.'''\n    return 1\n\n\n# SPDX-License-Identifier: MIT\n", [2, 3, 8]),
    "tools/bad.py": ("def f(:\n", [1]),
    "web/a.ts": ("/// <reference types=\"node\" />\n// a line\nconst a = \"// a string\" /* a block */\nconst b = `${a} // in a template`\nconst c = /\\/\\//\n// @ts-expect-error\nconst d: number = \"x\"\nconst e = /*#__PURE__*/ f()\n", [2, 3]),
    "web/b.tsx": ("const a = <div>{/* in jsx */}</div>\n", [1]),
    "relay/a.mjs": ("#!/usr/bin/env node\n/** a doc */\nexport const a = 1 // a line\n", [2, 3]),
    "relay/bad.js": ("const a = (\n", [1]),
    "web/a.json": ("{\"a\": \"// a string\"}\n", []),
    "web/b.json": ("{\n  // a comment\n  \"a\": 1\n}\n", [2]),
    "luau/a.luau": ("--!strict\n--!native\nlocal a = \"-- a string\" -- a line\n--[[ a block ]]\nlocal b = [[ -- long ]]\nlocal c = `{a} -- {b}`\n--[==[ a level ]==]\n--!optimize 2\n", [3, 4, 7, 8]),
    "luau/bad.luau": ("local a = (\n", [1]),
    "tests/a.sh": ("#!/bin/sh\n# a line\necho \"# a string\" a#b ${#x} # trailing\ncat <<EOF\n# in a heredoc\nEOF\n", [2, 3]),
    "x": ("#!/bin/sh\nset -eu # a comment\n", [2]),
    "odin.toml": ("# a line\n[a]\nb = \"# a string\" # trailing\n", [1, 3]),
    ".github/workflows/a.yml": (
        "name: a # trailing\non: push\n# a line\njobs:\n  a:\n    steps:\n      - run: echo \"# a string\"\n      - run: |\n          # in the script\n          echo \"${{ matrix.os }}\" # after\n          echo '# quoted'\n",
        [1, 3, 9, 10],
    ),
    ".gitignore": ("# a line\nbuild/\n", [1]),
    ".gitattributes": ("* text=auto\n# a line\n", [2]),
    "README.md": ("# ZSP\n", []),
    "SPEC.md": ("# ZSP\n", []),
    "LICENSE": ("MIT\n", []),
    "docs/a.md": ("# a\n", [1]),
    "relay/README.md": ("# a\n", [1]),
    "notes.txt": ("a\n", [1]),
    "a.xyz": ("a\n", [1]),
    "web/a.png": ("\x89PNG\x00", []),
    "web/b.png": ("not an image", [1]),
    "odin.lock": ("# generated\n", []),
    "web/package-lock.json": ("{}\n", []),
}


def selftest():
    files = Given({path: source.encode("utf-8", "surrogateescape") for path, (source, _) in FIXTURES.items()})
    files.contents["zsp/latin1.odin"] = b"package a\nx :: \"\xe9\"\n"
    expected = {path: lines for path, (_, lines) in FIXTURES.items()}
    expected["zsp/latin1.odin"] = [1]
    findings = lint(files, files.paths)
    failed = False
    for path in files.paths:
        got = [finding.line for finding in findings if finding.path == path]
        if got != expected[path]:
            failed = True
            print(f"FAIL {path}: findings on lines {got}, expected {expected[path]}")
            for finding in findings:
                if finding.path == path:
                    print(f"     {finding}")
    rules = {finding.path: finding.rule for finding in findings}
    for path, rule in (("docs/a.md", NO_PROSE), ("a.xyz", NO_PROSE), ("zsp/a.odin", NO_COMMENTS), ("tools/a.py", NO_COMMENTS)):
        if rules.get(path) != rule:
            failed = True
            print(f"FAIL {path}: rule {rules.get(path)}, expected {rule}")
    messages = {(finding.path, finding.line): finding.message for finding in findings}
    for key, start in (
        (("zsp/work.odin", 2), "comment: track the work as an issue"),
        (("zsp/work.odin", 3), "comment: decoration"),
        (("tools/a.py", 2), "docstring: say it with a name"),
        (("tools/a.py", 3), "comment: say it with a name"),
    ):
        if not messages.get(key, "").startswith(start):
            failed = True
            print(f"FAIL {key[0]}:{key[1]}: said {messages.get(key)!r}, expected it to start {start!r}")
    if failed:
        return False
    print(f"ok   lint finds each comment, docstring and prose file in its {len(files.paths)} fixtures, and allows each exception")
    return True


def main():
    args = sys.argv[1:]
    if args[:1] == ["--selftest"]:
        return selftest()
    if args[:1] == ["--pre-push"]:
        return pre_push()
    return run(args)


if __name__ == "__main__":
    sys.exit(0 if main() else 1)
