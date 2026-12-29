"""Finds the files a shell command would change, for hooks/branch-guard.sh.

Reads the PreToolUse JSON of a Bash call on stdin and prints one line per find:

    write<TAB><absolute path>     the command creates, changes or removes this file
    commit<TAB><absolute dir>     the command runs `git commit` there

It reads the command, it does not run it. What it cannot resolve (output of $(...), unset variables, scripts that write
files themselves) is left out: the gate at `git commit` catches those.
"""
import ast
import json
import os
import re
import sys

UNKNOWN = "\0"
BODY = "\x01"
HEREDOC = re.compile(r"(?<!<)<<-?[ \t]*(['\"]?)([A-Za-z_]\w*)\1")
ASSIGNMENT = re.compile(r"([A-Za-z_]\w*)=(.*)", re.S)
VARIABLE = re.compile(r"\$(?:([A-Za-z_]\w*)|\{([A-Za-z_]\w*)\})")
OPERATOR = re.compile(r"&>>?|[0-9]*>>|[0-9]*>\||[0-9]*>&|[0-9]*>|<<<|<&|<|&&|\|\||;;|[;&|()\n]")
KEYWORDS = {"do", "then", "else", "elif", "if", "while", "until", "!", "{", "}", "time"}
WRAPPERS = {"sudo", "command", "nohup", "exec", "env", "builtin", "caffeinate"}


def cut_heredocs(command):
    """The command without its heredoc bodies, and the bodies. `<<EOF` becomes the word BODY + index."""
    lines, bodies, kept, i = command.split("\n"), [], [], 0
    while i < len(lines):
        line, i = lines[i], i + 1
        for found in list(HEREDOC.finditer(line)):
            word = found.group(2)
            end = next((n for n in range(i, len(lines)) if lines[n].strip() == word), None)
            if end is None:
                continue
            line = line.replace(found.group(0), f" {BODY}{len(bodies)} ", 1)
            bodies.append("\n".join(lines[i:end]))
            i = end + 1
        kept.append(line)
    return "\n".join(kept), bodies


def closing(text, start):
    """Index after the parenthesis that closes the one before `start`."""
    depth = 1
    while start < len(text) and depth:
        depth += {"(": 1, ")": -1}.get(text[start], 0)
        start += 1
    return start


def tokens(text, variables):
    """Yields ("op", operator) and ("word", text), with quotes removed and known variables filled in.

    Lazy, so that a caller who adds `NAME=value` to `variables` has it filled in from the next word on.
    """
    i, word = 0, None

    def value(match):
        return variables.get(match.group(1) or match.group(2), UNKNOWN)

    def expansion(at):
        if text.startswith("$((", at) or text.startswith("$(", at):
            return UNKNOWN, closing(text, at + 2)
        match = VARIABLE.match(text, at)
        if match:
            return value(match), match.end()
        if text.startswith("${", at):
            end = text.find("}", at)
            return UNKNOWN, end + 1 if end > 0 else len(text)
        return (UNKNOWN, at + 2) if re.match(r"\$[0-9@*#?$!-]", text[at:at + 2]) else ("$", at + 1)

    while i < len(text):
        char = text[i]
        operator = OPERATOR.match(text, i)
        if operator and (word is None or not char.isdigit()):
            if word is not None:
                yield "word", word
            word = None
            yield "op", operator.group(0)
            i = operator.end()
        elif char in " \t\r":
            if word is not None:
                yield "word", word
            word, i = None, i + 1
        elif char == "#" and word is None:
            end = text.find("\n", i)
            i = len(text) if end < 0 else end
        elif char == "\\":
            word = (word or "") + ("" if text[i + 1:i + 2] == "\n" else text[i + 1:i + 2])
            i += 2
        elif char == "'":
            end = text.find("'", i + 1)
            end = len(text) if end < 0 else end
            word, i = (word or "") + text[i + 1:end], end + 1
        elif char == '"':
            word, i = word or "", i + 1
            while i < len(text) and text[i] != '"':
                if text[i] == "\\" and text[i + 1:i + 2] in ('"', "\\", "$", "`", "\n"):
                    word, i = word + text[i + 1], i + 2
                elif text[i] == "$":
                    part, i = expansion(i)
                    word += part
                else:
                    word, i = word + text[i], i + 1
            i += 1
        elif char == "`":
            end = text.find("`", i + 1)
            word, i = (word or "") + UNKNOWN, len(text) if end < 0 else end + 1
        elif text.startswith("$'", i):
            quoted = re.compile(r"\$'((?:[^'\\]|\\.)*)'?", re.S).match(text, i)
            word, i = (word or "") + quoted.group(1), quoted.end()
        elif char == "$":
            part, i = expansion(i)
            word = (word or "") + part
        elif char == "~" and word is None and text[i + 1:i + 2] in ("", "/", " ", "\n", ";", "&", ")"):
            word, i = os.path.expanduser("~"), i + 1
        else:
            word, i = (word or "") + char, i + 1
    if word is not None:
        yield "word", word


def operands(args, with_value=()):
    """The arguments that are not options. `with_value` lists the options that take the next argument."""
    found, args = [], list(args)
    while args:
        arg = args.pop(0)
        if arg == "--":
            return found + args
        if arg.startswith("-") and arg != "-":
            if arg in with_value:
                del args[:1]
        else:
            found.append(arg)
    return found


def edited_in_place(name, args):
    """Files that `sed -i` or `perl -i` changes, None without -i."""
    script, in_place, args = False, False, list(args)
    while args and args[0].startswith("-"):
        arg = args.pop(0)
        if name == "sed" and re.match(r"-[A-Za-z]*i|--in-place", arg):
            in_place = True
            if args and args[0] == "":
                args.pop(0)
        elif name == "perl" and re.match(r"-[0-9A-Za-z]*e$", arg):
            in_place = in_place or bool(re.match(r"-[0-9a-z]*i", arg))
            script = True
            del args[:1]
        elif name == "perl" and re.match(r"-[0-9a-z]*i", arg):
            in_place = True
        elif arg in ("-e", "-f", "--expression"):
            script = True
            del args[:1]
    return (args if script else args[1:]) if in_place else None


def python_writes(code):
    """Path expressions that Python code opens for writing, as far as they are plain text in the code."""
    try:
        tree = ast.parse(code)
    except (SyntaxError, ValueError):
        return []
    known, found = {}, []

    def texts(node):
        if isinstance(node, ast.Constant):
            return [node.value] if isinstance(node.value, str) else []
        if isinstance(node, ast.Name):
            return known.get(node.id, [])
        if isinstance(node, (ast.List, ast.Tuple, ast.Set)):
            return [t for item in node.elts for t in texts(item)]
        if isinstance(node, ast.Dict):
            return [t for key in node.keys if key for t in texts(key)]
        if isinstance(node, ast.JoinedStr):
            return ["".join((texts(v) or [UNKNOWN])[0] for v in node.values)]
        if isinstance(node, ast.FormattedValue):
            return texts(node.value)
        if isinstance(node, ast.BinOp) and isinstance(node.op, (ast.Add, ast.Div)):
            glue = "/" if isinstance(node.op, ast.Div) else ""
            return [a + glue + b for a in texts(node.left)[:1] for b in texts(node.right) or [UNKNOWN]]
        if isinstance(node, ast.Call):
            called = node.func.attr if isinstance(node.func, ast.Attribute) else getattr(node.func, "id", "")
            if called == "home":
                return [os.path.expanduser("~")]
            if called == "cwd":
                return ["."]
            if called == "join" and node.args:
                return ["/".join((texts(a) or [UNKNOWN])[0] for a in node.args)]
            if called in ("Path", "expanduser", "abspath", "resolve", "PosixPath"):
                return texts(node.args[0]) if node.args else texts(getattr(node.func, "value", node.func))
        return []

    for node in ast.walk(tree):
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name):
                    known.setdefault(target.id, []).extend(texts(node.value))
                elif isinstance(target, ast.Tuple) and isinstance(node.value, ast.Tuple):
                    for name, part in zip(target.elts, node.value.elts):
                        if isinstance(name, ast.Name):
                            known.setdefault(name.id, []).extend(texts(part))
        elif isinstance(node, (ast.For, ast.comprehension)):
            names = [n.id for n in ast.walk(node.target) if isinstance(n, ast.Name)]
            for name in names[:1]:
                known.setdefault(name, []).extend(texts(node.iter))
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        method = node.func.attr if isinstance(node.func, ast.Attribute) else ""
        if method in ("write_text", "write_bytes"):
            found += texts(node.func.value)
        elif method == "open" or getattr(node.func, "id", "") == "open":
            opens_path = method == "open" and getattr(node.func.value, "id", "") not in ("io", "codecs", "os")
            mode = node.args[0 if opens_path else 1:][:1] + [k.value for k in node.keywords if k.arg == "mode"]
            if mode and isinstance(mode[0], ast.Constant) and re.search(r"[wax+]", str(mode[0].value)):
                found += texts(node.func.value) if opens_path else texts(node.args[0])
    return found


class Command:
    def __init__(self, text, cwd):
        self.text, self.bodies = cut_heredocs(text)
        self.outer = []
        self.variables = {k: v for k, v in os.environ.items() if v.startswith("/")}
        self.enter(cwd)
        self.finds = []

    def enter(self, folder):
        self.cwd = folder
        self.variables.update(PWD=folder or UNKNOWN, OLDPWD=UNKNOWN)

    def place(self, path):
        """Absolute path, or None. An unknown part inside a known folder still tells the folder."""
        head = path.split(UNKNOWN)[0]
        if not path or path.startswith(BODY) or (UNKNOWN in path and "/" not in head):
            return None
        path = os.path.expanduser(path.replace(UNKNOWN, "x"))
        if not os.path.isabs(path) and self.cwd is None:
            return None
        return os.path.normpath(os.path.join(self.cwd or "/", path))

    def writes(self, *paths):
        for path in paths:
            place = self.place(path)
            if place and not place.startswith("/dev/"):
                self.finds.append(("write", place))

    def writes_somewhere_here(self):
        """The command changes files that it does not name."""
        self.writes("./" + UNKNOWN)

    def run(self):
        words, target = [], None
        for kind, text in tokens(self.text, self.variables):
            if kind == "word":
                if target is None:
                    words.append(text)
                    self.assign_early(words)
                elif target != "read" and not (target.endswith("&") and re.fullmatch(r"[0-9-]+", text)):
                    self.writes(text)
                target = None
            elif ">" in text:
                target = text
            elif text in ("<", "<<<", "<&"):
                target = "read"
            else:
                self.simple(words)
                words, target = [], None
                if text == "(":
                    self.outer.append(self.cwd)
                elif text == ")" and self.outer:
                    self.enter(self.outer.pop())
        self.simple(words)
        return self.finds

    def assign_early(self, words):
        """Takes `NAME=value` and `for NAME in value` over as soon as they are read."""
        plain = [w for w in words if w not in KEYWORDS]
        if plain and all(ASSIGNMENT.fullmatch(w) for w in plain if w not in ("export", "local")):
            name, value = ASSIGNMENT.fullmatch(plain[-1]).groups() if "=" in plain[-1] else (None, None)
            if name:
                self.variables[name] = value
        elif len(plain) == 4 and plain[0] == "for" and plain[2] == "in":
            self.variables[plain[1]] = plain[3]

    def simple(self, words):
        while words and (words[0] in KEYWORDS or words[0] in WRAPPERS or ASSIGNMENT.fullmatch(words[0])):
            words = words[1:]
        if not words:
            return
        piped_files = os.path.basename(words[0]) == "xargs"
        if piped_files:
            words = operands(words[1:], ("-I", "-n", "-P", "-L", "-d"))[:1] + words[1:]
            start = next((i for i, w in enumerate(words[1:], 1) if w == words[0]), 0)
            words = words[start:]
        name, args = os.path.basename(words[0]) if words else "", words[1:]
        handler = getattr(self, "do_" + re.sub(r"^python[0-9.]+$", "python", name), None)
        before = len(self.finds)
        if handler:
            handler(args)
        if piped_files and len(self.finds) == before and (
            name in ("rm", "touch") or name in ("sed", "perl") and edited_in_place(name, args) is not None
        ):
            self.writes_somewhere_here()

    def do_cd(self, args):
        self.enter(self.place((operands(args) or ["~"])[0]))

    do_pushd = do_cd

    def do_tee(self, args):
        self.writes(*operands(args))

    do_touch = do_rm = do_unlink = do_truncate = do_tee

    def do_sed(self, args):
        self.writes(*(edited_in_place("sed", args) or []))

    def do_perl(self, args):
        self.writes(*(edited_in_place("perl", args) or []))

    def do_cp(self, args):
        files = operands(args)
        if len(files) > 1 and not re.match(r"[^/]+:", files[-1]):
            folder = self.place(files[-1])
            if folder and os.path.isdir(folder):
                self.writes(*(os.path.join(folder, os.path.basename(f.rstrip("/")) or "x") for f in files[:-1]))
            else:
                self.writes(files[-1])

    do_install = do_ln = do_rsync = do_ditto = do_cp

    def do_mv(self, args):
        self.do_cp(args)
        self.writes(*operands(args)[:-1])

    def do_patch(self, args):
        self.writes_somewhere_here()

    def do_git(self, args):
        folder, args = self.cwd, list(args)
        while args and args[0].startswith("-"):
            option = args.pop(0)
            if option in ("-C", "-c", "--git-dir", "--work-tree") and args:
                value = args.pop(0)
                if option == "-C":
                    folder = self.place(value)
        if folder is None or not args:
            return
        if args[0] == "commit":
            self.finds.append(("commit", folder))
        elif args[0] in ("mv", "rm", "am") or args[0] == "apply" and not {"--check", "--stat", "--cached"} & set(args):
            self.finds.append(("write", os.path.join(folder, "x")))

    def do_python(self, args):
        if "-c" in args:
            code = args[args.index("-c") + 1:][:1]
        elif [a for a in operands(args) if not a.startswith(BODY) and a != "-"][:1] and "-" not in args:
            return
        else:
            code = [self.bodies[int(a[1:])] for a in args if a.startswith(BODY)]
        for text in code:
            self.writes(*python_writes(text))

    def do_uv(self, args):
        for i, arg in enumerate(args):
            if re.fullmatch(r"python[0-9.]*", arg):
                return self.do_python(args[i + 1:])


def main():
    call = json.load(sys.stdin)
    command = (call.get("tool_input") or {}).get("command") or ""
    for kind, path in dict.fromkeys(Command(command, call.get("cwd") or os.getcwd()).run()):
        if "\n" not in path:
            print(kind, path, sep="\t")


if __name__ == "__main__":
    main()
