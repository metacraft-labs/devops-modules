#!/usr/bin/env python3
"""Fail when a workflow, composite action or action script names a moving ref.

Everything a job runs or fetches must be named by an immutable ref, so the
same commit of a workflow always runs the same code. A branch or a tag can be
moved by whoever can push to it, and the next run then executes the new code
with the job's secrets and on the job's runner.

SCOPE: every text file under the directories given (default: this
repository's `.github/`): the reusable and repository workflows, the composite
actions and the scripts those actions run, whatever their extension. Then,
FOLLOWED, every file of this repository that a workflow runs from a checkout
of this repository (`<checkout path>/<file>` in a `run:`) or fetches from it
by raw URL (`…/devops-modules/<ref>/<file>`), when that file exists in the
tree being checked. Comment lines are ignored.

The rules apply to every line of every file, and to every job and step of
every workflow. Nothing is selected by the secrets a job holds: a job without
secrets today can be given one tomorrow, and its runner may be shared.

RULES (each finding names its rule):

  uses-not-pinned       a `uses:` that is neither a local path (`./…`) nor
                        `OWNER/REPO[/PATH]@<40-hex commit>`: a branch (`@dev`,
                        `@main`), a tag (`@v7`), a short sha, or no ref. In a
                        YAML file every `uses` key is read from the parsed
                        document, however it is spelled (quoted key, a space
                        before the colon, a flow mapping `{ uses: … }`).
  uses-pin-unlabelled   a sha-pinned `uses:` without a trailing `# <tag>`
                        comment naming what the sha was resolved from. The
                        setup-nix alignment checker compares installer steps
                        by that tag, and a reviewer needs it to read a bump.
  flake-ref-not-pinned  a `github:` / `gitlab:` flake ref whose ref is not a
                        40-hex commit (`…/dev`, `…/nixos-unstable`, or none,
                        which is the default branch).
  raw-url-not-pinned    a raw.githubusercontent.com URL on a ref that is not a
                        40-hex commit.
  registry-ref          a flake-registry ref (`nixpkgs#jq`, `builtins.getFlake
                        "nixpkgs"`) in a command without `--inputs-from`: the
                        registry resolves it to a moving branch. With
                        `--inputs-from <flake>` it resolves through that
                        flake's lock, which pins it.
  pipe-to-shell         `curl … | sh` / `wget … | bash`: a remote script run
                        without a pinned ref or checksum.
  package-install-unpinned
                        `pip install` without `--require-hashes`, or `npx` /
                        `npm install -g`: a package index serves whatever the
                        name resolves to on the day.
  checkout-ref-not-pinned
                        an `actions/checkout` of another repository whose
                        `ref:` is missing (the default branch), a branch or
                        tag, or an expression other than: `job.workflow_sha`
                        (the commit of the workflow file itself, set by
                        GitHub), an input an earlier step of the job checks is
                        a 40-hex sha, or an output of an earlier step that
                        checks the value it writes is a 40-hex sha. A checkout
                        of `job.workflow_repository` must use
                        `job.workflow_sha`. DATA_ONLY_CHECKOUTS lists the
                        checkouts that follow another repository's branch on
                        purpose; each must hold no credentials, and nothing
                        in its job may execute from it.
  ref-input-not-validated
                        a fetch (flake ref, raw URL) whose ref is an input,
                        a variable bound to an input, or a shell variable,
                        where no step before the fetch (or the fetching step,
                        before the fetch) refuses a value that is not a
                        40-hex sha. A validating step has no `if:` and no
                        `continue-on-error`, tests `[[ "$VAR" =~
                        ^[0-9a-f]{40}$ ]]` (or calls a function that does) and
                        exits non-zero. An input-derived ref outside a step
                        (workflow or job `env:`) is refused too.
  yaml-unparsable       a .yml/.yaml file the YAML parser rejects: nothing in
                        it could be checked.

The only refs these rules accept besides a 40-hex sha are those the
ref-input-not-validated rule has checked, and a revision read from a
flake.lock (`\\($locked.rev)`).

NOT COVERED: whether a pinned sha is reachable from the upstream's tags or
branches (GitHub serves a commit of any fork in the repository network under
the upstream's name), and whether the `# <tag>` comment is true. Check both
when a pin is bumped, against the network.

Usage: check_immutable_refs.py [DIR_OR_FILE ...]
Exit 0 when clean, 1 with one line per finding.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

SHA = re.compile(r"[0-9a-f]{40}")
LOCK_REV_EXPRESSION = r"\($locked.rev)"
# A ref the line rules hand to the structural rule: an input, or a variable.
EXPRESSION_REF = re.compile(r"\$\{\{\s*inputs\.([\w-]+)\s*\}\}|\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)")

# Checkouts of another repository's branch kept on purpose. Key: (path of the
# workflow under the scanned directory, job id, checkout `path:`).
DATA_ONLY_CHECKOUTS: dict[tuple[str, str, str], str] = {
    ("workflows/setup-nix-alignment.yml", "alignment", ".alignment/metacraft-github-actions"): (
        "compares this repository's setup-nix with metacraft-github-actions' LIVE mainline, so a "
        "change made there is caught; a Python script from this repository reads the files with "
        "regular expressions and hashes. The job has no secrets and a read-only token, and the "
        "checkout keeps no credentials"
    ),
}

USES_LINE = re.compile(r"""^\s*(?:-\s+)?['"]?uses['"]?\s*:""")
USES_PINNED = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[^@\s]+)?@([0-9a-f]{40})$")
FLAKE_REF = re.compile(
    r"""(?<![A-Za-z0-9_])(github|gitlab):([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)"""
    r"""(?:/((?:\$\{\{[^}]*\}\}|\$\{[A-Za-z0-9_]+\}|\\\([^)]*\)|[^#?\s"'\]\)/])+))?"""
)
RAW_URL = re.compile(
    r"""raw\.githubusercontent\.com/([^/\s"']+)/([^/\s"']+)/((?:\$\{\{[^}]*\}\}|\$\{[A-Za-z0-9_]+\}|[^/\s"'])+)"""
)
REGISTRY_REF = re.compile(r"""(?<![A-Za-z0-9_./:${}%-])([A-Za-z][A-Za-z0-9_-]*)#[A-Za-z_]""")
GET_FLAKE = re.compile(r"""getFlake\s*\(?\s*"([^"]+)\"""")
NIX_COMMAND = re.compile(r"(?<![A-Za-z0-9_.-])nix(?![A-Za-z0-9_-])")
PIPE_TO_SHELL = re.compile(r"\b(?:curl|wget)\b[^|]*\|\s*(?:sudo\s+(?:-\S+\s+)*)?(?:ba|z|da)?sh\b")
PIP_INSTALL = re.compile(r"\bpip3?\s+install\b")
NPM_GLOBAL = re.compile(r"(?<![\w-])(?:npx\s|npm\s+(?:install|i)\s+(?:\S+\s+)*?(?:-g|--global)\b)")
RAW_SELF_FILE = re.compile(r"raw\.githubusercontent\.com/metacraft-labs/devops-modules/[^/\s\"']+/([\w./-]+)")

VALIDATE_TEST = r"""\[\[\s*"?\$\{{?{var}(?::-[^}}"]*)?\}}?"?\s*=~\s*\^\[0-9a-f\]\{{40\}}\$\s*\]\]"""
VALIDATE_FUNCTION = re.compile(r"""([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*\{\s*\[\[\s*"\$1"\s*=~\s*\^\[0-9a-f\]\{40\}\$\s*\]\]""")
INTERPRETERS = {"bash", "sh", "zsh", "source", ".", "python", "python3", "node", "perl", "ruby", "exec", "env", "sudo"}


def logical_lines(text: str) -> list[tuple[int, str]]:
    """(first line number, line) with comment-only lines dropped and `\\` continuations joined."""
    out: list[tuple[int, str]] = []
    pending: tuple[int, str] | None = None
    for number, raw in enumerate(text.splitlines(), 1):
        if raw.lstrip().startswith("#"):
            continue
        if pending is not None:
            start, acc = pending
            raw = acc + " " + raw.strip()
            number = start
        if raw.rstrip().endswith("\\"):
            pending = (number, raw.rstrip()[:-1])
            continue
        pending = None
        out.append((number, raw))
    if pending is not None:
        out.append(pending)
    return out


def is_expression_ref(ref: str | None) -> bool:
    return ref is not None and EXPRESSION_REF.fullmatch(ref) is not None


def ref_refs(code: str):
    """Yield (rule, match text, ref) for every flake ref and raw URL in one line of code."""
    for match in FLAKE_REF.finditer(code):
        yield "flake-ref-not-pinned", match.group(0), match.group(4)
    for match in RAW_URL.finditer(code):
        yield "raw-url-not-pinned", match.group(0), match.group(3)


def scan_text(label: str, text: str, structural: bool = False) -> list[str]:
    """The line rules. With `structural`, expression refs are left to the YAML rules."""
    findings: list[str] = []

    def find(number: int, rule: str, message: str) -> None:
        findings.append(f"{label}:{number}: [{rule}] {message}")

    for number, line in logical_lines(text):
        if structural and USES_LINE.match(line):
            continue
        # Drop a trailing comment (whitespace, then `#`) before looking at code.
        code = re.sub(r"\s#\s.*$", "", line)

        for rule, whole, ref in ref_refs(code):
            if ref is not None and (SHA.fullmatch(ref) or ref == LOCK_REV_EXPRESSION):
                continue
            if structural and is_expression_ref(ref):
                continue
            if rule == "flake-ref-not-pinned":
                find(number, rule, f"`{whole}` does not name a 40-hex commit")
            else:
                find(number, rule, f"raw.githubusercontent.com URL on ref `{ref}`, not a 40-hex commit")
        if "--inputs-from" not in code:
            for match in GET_FLAKE.finditer(code):
                if ":" not in match.group(1) and not match.group(1).startswith(("/", ".")):
                    find(number, "registry-ref", f'`builtins.getFlake "{match.group(1)}"` resolves through the flake registry')
            if NIX_COMMAND.search(code):
                for match in REGISTRY_REF.finditer(code):
                    if "${{" in code[max(0, match.start() - 4) : match.start()]:
                        continue
                    find(number, "registry-ref", f"`{match.group(0)}…` resolves `{match.group(1)}` through the flake registry; pin it or add --inputs-from")
        if PIPE_TO_SHELL.search(code):
            find(number, "pipe-to-shell", "a remote script is piped into a shell")
        if PIP_INSTALL.search(code) and "--require-hashes" not in code:
            find(number, "package-install-unpinned", "`pip install` without --require-hashes")
        if NPM_GLOBAL.search(code):
            find(number, "package-install-unpinned", "`npx` / `npm install -g` resolves the package by name on the day")
    return findings


# --------------------------------------------------------------------------
# YAML rules
# --------------------------------------------------------------------------


def yaml_uses(text: str) -> list[tuple[int, str, str | None]]:
    """(line, value, trailing `# comment`) for every `uses` key in a YAML document."""
    root = yaml.compose(text, Loader=yaml.SafeLoader)
    lines = text.splitlines()
    out: list[tuple[int, str, str | None]] = []
    seen: set[int] = set()

    def walk(node) -> None:
        if node is None or id(node) in seen:
            return
        seen.add(id(node))
        if isinstance(node, yaml.MappingNode):
            for key, value in node.value:
                if isinstance(key, yaml.ScalarNode) and key.value == "uses" and isinstance(value, yaml.ScalarNode):
                    end = value.end_mark
                    rest = lines[end.line][end.column :] if end.line < len(lines) else ""
                    comment = re.search(r"#\s*(\S.*?)\s*$", rest)
                    out.append((value.start_mark.line + 1, value.value, comment.group(1) if comment else None))
                walk(key)
                walk(value)
        elif isinstance(node, yaml.SequenceNode):
            for item in node.value:
                walk(item)

    walk(root)
    return out


def uses_findings(label: str, text: str) -> list[str]:
    findings = []
    for number, target, comment in yaml_uses(text):
        if target.startswith("./"):
            continue
        if not USES_PINNED.match(target):
            findings.append(f"{label}:{number}: [uses-not-pinned] `uses: {target}` is not pinned to a 40-hex commit sha")
        elif not comment:
            findings.append(f"{label}:{number}: [uses-pin-unlabelled] `uses: {target}` has no `# <tag>` comment naming the ref it was resolved from")
    return findings


def norm(value) -> str:
    return re.sub(r"\s+", " ", str(value)).strip()


def step_is_unconditional(step: dict) -> bool:
    return "if" not in step and not step.get("continue-on-error")


def validates_var(run: str, var: str, before: int | None = None) -> bool:
    """`run` refuses a value of `var` that is not a 40-hex sha, and fails closed."""
    text = run if before is None else run[:before]
    if re.search(r"\bexit\s+[1-9]", run) is None:
        return False
    if re.search(VALIDATE_TEST.format(var=re.escape(var)), text):
        return True
    for function in VALIDATE_FUNCTION.findall(text):
        if re.search(rf"""\b{re.escape(function)}\s+"?\$\{{?{re.escape(var)}(?::-[^}}"]*)?\}}?"?""", text):
            return True
    return False


def env_vars_bound_to_input(env: dict, name: str) -> list[str]:
    want = f"${{{{ inputs.{name} }}}}"
    return [var for var, value in env.items() if norm(value) == want]


def step_validates_input(step: dict, job_env: dict, name: str, before: int | None = None) -> bool:
    if not step_is_unconditional(step) or "run" not in step:
        return False
    env = {**job_env, **(step.get("env") or {})}
    return any(validates_var(str(step["run"]), var, before) for var in env_vars_bound_to_input(env, name))


def step_validates_output(step: dict, output: str) -> bool:
    if not step_is_unconditional(step) or "run" not in step:
        return False
    run = str(step["run"])
    written = re.findall(rf"""\b{re.escape(output)}=\$\{{?([A-Za-z_][A-Za-z0-9_]*)\}}?""", run)
    written += re.findall(rf"""printf\s+['"]{re.escape(output)}=%s\\n['"]\s+"\$\{{?([A-Za-z_][A-Za-z0-9_]*)\}}?""", run)
    return bool(written) and all(validates_var(run, var) for var in written)


def checkout_ref_ok(ref, earlier: list[dict], job_env: dict) -> bool:
    if ref is None:
        return False
    text = norm(ref)
    if SHA.fullmatch(text):
        return True
    expression = re.fullmatch(r"\$\{\{\s*(.+?)\s*\}\}", text)
    if not expression:
        return False
    expression = expression.group(1)
    if expression == "job.workflow_sha":
        return True
    output = re.fullmatch(r"steps\.([\w-]+)\.outputs\.([\w-]+)", expression)
    if output:
        step = next((s for s in earlier if s.get("id") == output.group(1)), None)
        return step is not None and step_validates_output(step, output.group(2))
    inp = re.fullmatch(r"inputs\.([\w-]+)", expression)
    if inp:
        return any(step_validates_input(s, job_env, inp.group(1)) for s in earlier)
    return False


def executes_from(text: str, path: str) -> bool:
    """A command in `text` runs something under `path` (as the command or an interpreter's script)."""
    path = path.rstrip("/")
    for segment in re.split(r"\n|;|&&|\|\||\|", text):
        words = segment.split()
        while words and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=\S*", words[0]):
            words = words[1:]
        if not words:
            continue
        candidates = [words[0]]
        if words[0] in INTERPRETERS and len(words) > 1:
            candidates += [w for w in words[1:] if not w.startswith("-")][:1]
        if any(c.strip("\"'").lstrip("./").startswith(path.lstrip("./")) for c in candidates):
            return True
    return False


def data_only_problems(doc: dict, job: dict, index: int, path: str) -> list[str]:
    problems = []
    step = job["steps"][index]
    if str((step.get("with") or {}).get("persist-credentials")).lower() != "false":
        problems.append("keeps credentials (set persist-credentials: false)")
    if "secrets." in yaml.safe_dump(job):
        problems.append("its job reads a secret")
    for perms in (doc.get("permissions"), job.get("permissions")):
        if perms is None:
            continue
        if isinstance(perms, str) and perms != "read-all":
            problems.append(f"permissions `{perms}`")
        elif isinstance(perms, dict) and any(str(v) not in ("read", "none") for v in perms.values()):
            problems.append("a write permission")
    if doc.get("permissions") is None and job.get("permissions") is None:
        problems.append("no `permissions:` (the default token may write)")
    for later in job["steps"][index + 1 :]:
        if str(later.get("uses", "")).lstrip("./").startswith(path.lstrip("./")):
            problems.append(f"a later step uses an action from {path}")
        if "run" in later and executes_from(str(later["run"]), path):
            problems.append(f"a later step runs a program from {path}")
    return problems


def expression_ref_problem(ref: str, step_index: int, run_offset: int | None, steps: list[dict], job_env: dict) -> str | None:
    """None when the expression ref is validated before use, else why not."""
    match = EXPRESSION_REF.fullmatch(ref)
    step = steps[step_index]
    env = {**job_env, **(step.get("env") or {})}
    run = str(step.get("run", ""))
    if match.group(1):
        names = [match.group(1)]
    else:
        var = match.group(2) or match.group(3)
        if var in env:
            bound = re.fullmatch(r"\$\{\{\s*inputs\.([\w-]+)\s*\}\}", norm(env[var]))
            if not bound:
                return f"`{var}` is bound to `{norm(env[var])}`, not to an input"
            names = [bound.group(1)]
        else:
            # A shell variable of this step: every assignment must take a value
            # this run has checked is a 40-hex sha.
            assigned = re.findall(rf"""(?<![\w]){re.escape(var)}=["']?\$\{{?([A-Za-z_][A-Za-z0-9_]*)""", run)
            if run_offset is not None and assigned and step_is_unconditional(step) and all(
                validates_var(run, source, run_offset) for source in assigned
            ):
                return None
            return f"shell variable `{var}` is not assigned only from values this step checks are 40-hex shas"
    for name in names:
        if any(step_validates_input(s, job_env, name) for s in steps[:step_index]):
            continue
        if run_offset is not None and step_validates_input(step, job_env, name, before=run_offset):
            continue
        return f"input `{name}` is not checked to be a 40-hex sha by an earlier step"
    return None


def structural_findings(label: str, rel: str, doc: dict) -> list[str]:
    findings: list[str] = []

    def find(where: str, rule: str, message: str) -> None:
        findings.append(f"{label}: {where}: [{rule}] {message}")

    def strings(node):
        if isinstance(node, dict):
            for v in node.values():
                yield from strings(v)
        elif isinstance(node, list):
            for v in node:
                yield from strings(v)
        elif isinstance(node, str):
            yield node

    def expression_refs(text: str):
        for _, line in logical_lines(text):
            code = re.sub(r"\s#\s.*$", "", line)
            for _, whole, ref in ref_refs(code):
                if is_expression_ref(ref):
                    yield whole, ref

    if "runs" in doc and isinstance(doc.get("runs"), dict):
        jobs = {"(composite)": {"steps": doc["runs"].get("steps") or []}}
        outside = {k: v for k, v in doc.items() if k != "runs"}
    else:
        jobs = doc.get("jobs") or {}
        outside = {k: v for k, v in doc.items() if k not in ("jobs", "on", True)}
    for text in strings(outside):
        for whole, ref in expression_refs(text):
            find("workflow", "ref-input-not-validated", f"`{whole}` takes its ref from `{ref}` outside any step")

    for job_id, job in jobs.items():
        if not isinstance(job, dict):
            continue
        job_env = job.get("env") or {}
        for text in strings({k: v for k, v in job.items() if k not in ("steps", "with", "if")}):
            for whole, ref in expression_refs(text):
                find(f"job {job_id}", "ref-input-not-validated", f"`{whole}` takes its ref from `{ref}` outside any step")
        steps = [s for s in (job.get("steps") or []) if isinstance(s, dict)]
        for index, step in enumerate(steps):
            where = f"job {job_id} step {step.get('name') or step.get('id') or index}"
            uses = str(step.get("uses", ""))
            if uses.startswith("actions/checkout@"):
                with_ = step.get("with") or {}
                repo = with_.get("repository")
                if repo is not None and norm(repo) != "${{ github.repository }}":
                    ref = with_.get("ref")
                    if norm(repo) == "${{ job.workflow_repository }}" and norm(ref) != "${{ job.workflow_sha }}":
                        find(where, "checkout-ref-not-pinned", f"checks out job.workflow_repository at `{ref}`, not job.workflow_sha")
                    elif not checkout_ref_ok(ref, steps[:index], job_env):
                        key = (rel, str(job_id), str(with_.get("path", "")))
                        if key in DATA_ONLY_CHECKOUTS:
                            problems = data_only_problems(doc, {**job, "steps": steps}, index, key[2])
                            if problems:
                                find(where, "checkout-ref-not-pinned", f"data-only checkout of {repo}@{ref}, but: " + "; ".join(problems))
                        else:
                            find(where, "checkout-ref-not-pinned", f"checks out {repo} at `{ref}`, which is not a 40-hex sha, job.workflow_sha or a value checked to be one")
            for key, value in (step.get("with") or {}).items():
                for whole, ref in expression_refs(str(value)):
                    problem = expression_ref_problem(ref, index, None, steps, job_env)
                    if problem:
                        find(where, "ref-input-not-validated", f"with.{key}: `{whole}`: {problem}")
            for key, value in (step.get("env") or {}).items():
                for whole, ref in expression_refs(str(value)):
                    problem = expression_ref_problem(ref, index, None, steps, job_env)
                    if problem:
                        find(where, "ref-input-not-validated", f"env.{key}: `{whole}`: {problem}")
            if "run" in step:
                run = str(step["run"])
                starts = [0] + [i + 1 for i, c in enumerate(run) if c == "\n"]
                for number, line in logical_lines(run):
                    code = re.sub(r"\s#\s.*$", "", line)
                    for _, whole, ref in ref_refs(code):
                        if is_expression_ref(ref):
                            problem = expression_ref_problem(ref, index, starts[number - 1], steps, job_env)
                            if problem:
                                find(where, "ref-input-not-validated", f"`{whole}`: {problem}")
    return findings


def followed_files(doc: dict, repo_root: Path) -> set[Path]:
    """Files of this repository a workflow runs from a self-checkout or fetches by raw URL."""
    out: set[Path] = set()
    jobs = doc.get("jobs") or {}
    for job in jobs.values():
        if not isinstance(job, dict):
            continue
        paths = []
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            with_ = step.get("with") or {}
            if str(step.get("uses", "")).startswith("actions/checkout@") and norm(with_.get("repository", "")) in (
                "metacraft-labs/devops-modules",
                "${{ job.workflow_repository }}",
            ):
                if with_.get("path"):
                    paths.append(str(with_["path"]).strip("/"))
            text = "\n".join([str(step.get("run", ""))] + [str(v) for v in (step.get("env") or {}).values()])
            for checkout in paths:
                for match in re.finditer(rf"(?<![\w.-]){re.escape(checkout)}/([\w./-]+)", text):
                    out.add(repo_root / match.group(1))
            for match in RAW_SELF_FILE.finditer(text):
                target = repo_root / match.group(1)
                if target.is_dir():
                    # `base=…/scripts/ci` then `"$base/$f"`: the files of that
                    # directory the step names.
                    out |= {f for f in target.iterdir() if f.is_file() and re.search(rf"(?<![\w.-]){re.escape(f.name)}\b", text)}
                else:
                    out.add(target)
    return {p for p in out if p.is_file()}


def is_text(path: Path) -> bool:
    try:
        return b"\0" not in path.read_bytes()[:8192]
    except OSError:
        return False


def scan_paths(paths: list[Path], repo_root: Path | None = None) -> tuple[list[str], int]:
    files: list[tuple[Path, Path]] = []
    for path in paths:
        if path.is_dir():
            files += sorted((p, path) for p in path.rglob("*") if p.is_file() and not p.is_symlink() and is_text(p))
        else:
            files.append((path, path.parent))
    findings: list[str] = []
    followed: set[Path] = set()
    scanned = {f.resolve() for f, _ in files}
    for f, base in files:
        text = f.read_text(errors="replace")
        is_yaml = f.suffix in {".yml", ".yaml"}
        if not is_yaml:
            findings += scan_text(str(f), text)
            continue
        findings += scan_text(str(f), text, structural=True)
        try:
            doc = yaml.safe_load(text)
            findings += uses_findings(str(f), text)
        except yaml.YAMLError as error:
            findings.append(f"{f}:1: [yaml-unparsable] {str(error).splitlines()[0]}")
            continue
        if isinstance(doc, dict):
            rel = f.relative_to(base).as_posix() if f.is_relative_to(base) else f.name
            findings += structural_findings(str(f), rel, doc)
            root = repo_root or (base.parent if base.name == ".github" else None)
            if root is not None:
                followed |= followed_files(doc, root)
    for extra in sorted(p for p in followed if p.resolve() not in scanned):
        findings += scan_text(f"{extra} (run by a workflow)", extra.read_text(errors="replace"))
    return findings, len(files) + len({p for p in followed if p.resolve() not in scanned})


def main(argv: list[str]) -> int:
    roots = [Path(a) for a in argv] or [Path(__file__).resolve().parents[2] / ".github"]
    findings, scanned = scan_paths(roots)
    for finding in findings:
        print(finding)
    if findings:
        print(f"immutable refs: {len(findings)} finding(s) in {scanned} file(s)")
        return 1
    print(f"immutable refs: {scanned} file(s) clean")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
