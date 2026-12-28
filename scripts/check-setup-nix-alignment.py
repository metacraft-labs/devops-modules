#!/usr/bin/env python3
"""Fail when the two setup-nix composite actions drift apart.

Two actions provision Nix for CI in this org:

  * metacraft-labs/devops-modules          .github/setup-nix
  * metacraft-labs/metacraft-github-actions setup-nix (used by setup-dev-env)

They write their own nix.conf. When a transfer setting is tuned in one and not
the other, half the org keeps the failure the tuning fixed (on 2026-09-25 one
had connect-timeout = 3 with one download attempt while the other had 20 and
5). This compares what the two actually write:

  1. Every `key = value` line of the nix.conf heredoc. Any key present in
     one and not the other, or with a different value, fails, unless the key
     is listed in INTENTIONAL_DIFFERENCES with the reason. A key added to one
     side only is therefore caught without anyone updating a list here.
     `${{ inputs.X == 'a' && 'b' || 'c' }}` is resolved against the input's
     default. Interpolations of caller-supplied extras (`${{ inputs.* }}`,
     `$VAR`) are removed before comparing `substituters` and
     `trusted-public-keys`, so the fixed base must match.
  2. The binary-cache preflight: both declare `substituter-preflight` with the
     same default, both run probe-substituters.sh from a step named
     "Probe binary caches" after the netrc is written, and the script and its
     contract suite are byte-identical in the two repositories.
  3. The Nix install retry: both wait for the download hosts before the
     installer, run it with continue-on-error, revert a failed attempt with
     install-nix-resilience.sh recover and install once more, with the same
     installer-action version; the script and its suite are byte-identical.
     A side may name the installer action by tag (`@v22`) or by commit with
     the tag as a trailing comment (`@<40 hex> # v22`). The two are compared
     by tag, and a commit must be the one INSTALLER_TAG_COMMITS records for
     its comment's tag, so a wrong commit under the right comment fails, and
     a commit with no tag comment is refused.
  4. The pinned Nix (metacraft-github-actions pins/nix.json): both download
     and verify the pinned tarball with pinned-nix.sh fetch before the
     install, hand it to the install and its retry as `nix-package-url`,
     check the installed version with pinned-nix.sh check after them, and
     report a preinstalled Nix with pinned-nix.sh report; all of them read
     one pin, from the source each side must use (PIN_SOURCES). The installer
     steps' `with:` inputs are equal, except INTENTIONAL_WITH_DIFFERENCES;
     an input listed there must still be the same on a side's install and
     its retry.
     The installer binary is pinned the same way: both download and verify it
     with pinned-nix.sh fetch-installer before the install, hand it to the
     install and its retry as `local-root`, and give the revert between them
     that binary and its SHA-256.
     Each of these steps runs exactly that one command, on the condition of
     the install (or of the retry, for the revert), without
     continue-on-error: with an empty `local-root` the installer action
     would download an installer of its own. No other step names the
     installer action. A step takes a package only from the Nixpkgs the pin
     locks: --inputs-from falls back to the registry when the caller's flake
     has no such input. The installer steps name no token.
     pinned-nix.sh and its suite are byte-identical.

Usage:
  check-setup-nix-alignment.py --devops-root DIR --mga-root DIR

Exit status 0 when aligned, 1 with one line per difference otherwise.
"""

from __future__ import annotations

import argparse
import hashlib
import re
import sys
from pathlib import Path

DEVOPS_FILES = {
    "action": ".github/setup-nix/action.yml",
    "probe": ".github/setup-nix/probe-substituters.sh",
    "probe-test": ".github/setup-nix/tests/probe-substituters-test.sh",
    "install": ".github/setup-nix/install-nix-resilience.sh",
    "install-test": ".github/setup-nix/tests/install-nix-resilience-test.sh",
    "pinned": ".github/setup-nix/pinned-nix.sh",
    "pinned-test": ".github/setup-nix/tests/pinned-nix-test.sh",
}
MGA_FILES = {
    "action": "setup-nix/action.yml",
    "probe": "setup-nix/probe-substituters.sh",
    "probe-test": "setup-nix/tests/probe-substituters-test.sh",
    "install": "setup-nix/install-nix-resilience.sh",
    "install-test": "setup-nix/tests/install-nix-resilience-test.sh",
    "pinned": "setup-nix/pinned-nix.sh",
    "pinned-test": "setup-nix/tests/pinned-nix-test.sh",
}
SHARED = ("probe", "probe-test", "install", "install-test", "pinned", "pinned-test")

# Where each side reads the Nix pin. There is one pin, in
# metacraft-github-actions: that action reads it from its own checkout, and
# this one reads it at the metacraft-github-actions revision this
# repository's flake.lock locks (read-locked-nix-pin.sh), so neither states a
# Nix version of its own.
PIN_SOURCES = {
    "metacraft-github-actions": re.compile(r"^\$\{\{ github\.action_path \}\}/\.\./pins/nix\.json$"),
    "devops-modules": re.compile(r"^\$\{\{ steps\.([A-Za-z0-9_-]+)\.outputs\.file \}\}$"),
}
PIN_SOURCE_SCRIPT = {"devops-modules": "read-locked-nix-pin.sh"}

# Installer `with:` inputs the two actions set differently on purpose.
INTENTIONAL_WITH_DIFFERENCES = {
    "extra-conf": (
        "devops-modules adds allow-symlinked-store when the runner's /nix is a "
        "symlink; metacraft-github-actions has no such case"
    ),
}

# Keys the two actions set differently on purpose. Each needs a reason; adding
# a key here is a decision that half the org should behave differently.
INTENTIONAL_DIFFERENCES = {
    "experimental-features": (
        "devops-modules REPLACES the feature list from its experimental-features "
        "input and then verifies it took effect"
    ),
    "extra-experimental-features": (
        "metacraft-github-actions APPENDS, because it skips the installer when "
        "Nix is preinstalled and must keep the system's own features"
    ),
    "accept-flake-config": (
        "setup-dev-env consumers rely on their flakes' nixConfig; devops-modules "
        "callers pass caches explicitly"
    ),
    "access-tokens": (
        "devops-modules takes optional GitHub/GitLab tokens as inputs; "
        "metacraft-github-actions always installs its required gh-token"
    ),
}

# Compared after removing caller-supplied interpolations.
BASE_COMPARED = (
    "substituters",
    "trusted-public-keys",
    # Both actions APPEND to the host's lists (a replacing `substituters =`
    # dropped a runner host's own cache), so these are the keys now written.
    "extra-substituters",
    "extra-trusted-public-keys",
)

HEREDOC_START = 'cat << EOF > "$HOME/.config/nix/nix.conf"'
TERNARY = re.compile(
    r"^\$\{\{\s*inputs\.([A-Za-z0-9_-]+)\s*==\s*'([^']*)'\s*&&\s*'([^']*)'"
    r"\s*\|\|\s*'([^']*)'\s*\}\}$"
)


def input_default(action: str, name: str) -> str | None:
    block = re.search(
        rf"\n  {re.escape(name)}:\n((?:    .*\n|\s*\n)+)", action
    )
    if not block:
        return None
    default = re.search(r"^    default:\s*(.*)$", block.group(1), re.M)
    if not default:
        return None
    return default.group(1).strip().strip("'\"")


def nix_conf(action: str, label: str, problems: list[str]) -> dict[str, str]:
    if action.count(HEREDOC_START) != 1:
        problems.append(f"{label}: expected exactly one nix.conf heredoc")
        return {}
    body = action.split(HEREDOC_START, 1)[1]
    body = re.split(r"\n\s*EOF\s*\n", body, maxsplit=1)[0]
    # Drop multi-line `${{ ... }}` blocks (devops-modules' access-tokens).
    body = re.sub(r"\$\{\{(?:(?!\}\}).)*\}\}", lambda m: "" if "\n" in m.group(0) else m.group(0), body, flags=re.S)
    settings: dict[str, str] = {}
    for raw in body.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = re.match(r"^([A-Za-z0-9-]+)\s*=\s*(.*)$", line)
        if not match:
            continue
        key, value = match.group(1), match.group(2).strip()
        ternary = TERNARY.match(value)
        if ternary:
            name, compare, then, otherwise = ternary.groups()
            default = input_default(action, name)
            if default is None:
                problems.append(f"{label}: {key} depends on input {name!r}, which has no default")
            value = then if default == compare else otherwise
        if key in settings:
            problems.append(f"{label}: nix.conf sets {key} twice")
        settings[key] = value
    return settings


def strip_interpolations(value: str) -> str:
    value = re.sub(r"\$\{\{[^}]*\}\}", "", value)
    value = re.sub(r"\$[A-Z_][A-Z0-9_]*", "", value)
    return " ".join(value.split())


def preflight(action: str, label: str, problems: list[str]) -> str | None:
    default = input_default(action, "substituter-preflight")
    if default is None:
        problems.append(f"{label}: no substituter-preflight input with a default")
    marker = "    - name: Probe binary caches\n"
    if action.count(marker) != 1:
        problems.append(f"{label}: expected exactly one 'Probe binary caches' step")
        return default
    step = action.split(marker, 1)[1].split("\n    - name: ", 1)[0]
    if "probe-substituters.sh" not in step:
        problems.append(f"{label}: the 'Probe binary caches' step does not run probe-substituters.sh")
    if "inputs.substituter-preflight" not in step:
        problems.append(f"{label}: the probe step ignores the substituter-preflight input")
    if "SETUP_NIX_PROBE_NIX_CONF=" not in step:
        problems.append(f"{label}: the probe step is not handed nix.conf to prune")
    netrc = max(action.find("write-netrc.sh"), action.find("write-nix-netrc.sh"))
    if netrc < 0 or action.index(marker) < netrc:
        problems.append(f"{label}: the probe runs before the netrc is written")
    return default


# How a step gets the Nixpkgs it takes a package from.
LOCKED_NIXPKGS = 'nixpkgs="$(bash "${{ github.action_path }}/pinned-nix.sh" nixpkgs)"'

INSTALLER_USES = re.compile(
    r"^      uses: (DeterminateSystems/nix-installer-action@\S+)(?:[ \t]+#[ \t]*(\S+))?[ \t]*$", re.M
)
SHA = re.compile(r"^[0-9a-f]{40}$")

# The commit each installer-action tag resolved to when a side pinned it, read
# from GitHub's `git/ref/tags/<tag>` (a lightweight tag: the object it names is
# the commit) and confirmed by a run log's "Download action repository
# 'DeterminateSystems/nix-installer-action@v22' (SHA:ef8a1480...)". Recorded
# here rather than resolved at check time because the offline half of this
# check (checks.setup-nix-alignment) has no network. Moving a pin to a new tag
# adds its commit here in the same reviewed change.
INSTALLER_TAG_COMMITS = {
    "v22": "ef8a148080ab6020fd15196c2084a2eea5ff2d25",  # resolved 2026-12-21
}


def installer_tag(ref: str, comment: str | None, label: str, problems: list[str]) -> str | None:
    """The tag an installer ref stands for: the tag itself, or a commit's `# <tag>`."""
    rev = ref.split("@", 1)[1]
    if not SHA.match(rev):
        return rev
    if comment is None:
        problems.append(f"{label}: the installer action is pinned to commit {rev} with no `# <tag>` comment,"
                        " so it cannot be compared with the other side; add the tag it was resolved from")
        return None
    recorded = INSTALLER_TAG_COMMITS.get(comment)
    if recorded is None:
        problems.append(f"{label}: the installer action's comment names {comment!r}, which has no recorded"
                        " commit in INSTALLER_TAG_COMMITS")
        return None
    if recorded != rev:
        problems.append(f"{label}: the installer action is pinned to commit {rev}, but {comment} is recorded"
                        f" as {recorded} (INSTALLER_TAG_COMMITS)")
        return None
    return comment


def steps(action: str) -> list[str]:
    """The action's steps, whatever key each starts with, without comment lines."""
    body = action.split("\n  steps:\n", 1)[-1]
    kept = "".join(line for line in body.splitlines(keepends=True) if not line.lstrip().startswith("#"))
    return re.split(r"^(?=    - )", kept, flags=re.M)[1:]


def field(step: str, key: str) -> str | None:
    """A one-line value of the step's own mapping, or None without that key."""
    match = re.search(rf"^    (?:- |  ){re.escape(key)}:[ \t]*(.*?)[ \t]*$", step, re.M)
    return match.group(1) if match else None


def exact_step(step: str, what: str, command: str, condition: str | None, label: str, problems: list[str]) -> None:
    """The step runs exactly this command, on this condition, and its failure counts."""
    want = 'bash "${{ github.action_path }}/%s' % command
    if field(step, "run") != want:
        problems.append(f"{label}: the {what} step does not run exactly {want}")
    if field(step, "continue-on-error") is not None:
        problems.append(f"{label}: the {what} step sets continue-on-error, which hides its failure")
    if condition is not None and field(step, "if") != condition:
        problems.append(f"{label}: the {what} step's condition is {field(step, 'if')!r}, not {condition!r}")


def install_retry(action: str, label: str, problems: list[str]) -> str | None:
    """Check the wait / install / recover / install sequence; return the installer ref."""
    installs = [i for i, s in enumerate(steps(action)) if INSTALLER_USES.search(s)]
    all_steps = steps(action)
    if len(installs) != 2:
        problems.append(f"{label}: expected two nix-installer-action steps (an install and its one retry), found {len(installs)}")
        return None
    first, second = (all_steps[i] for i in installs)
    if len(re.findall(r"nix-installer-action@", "".join(all_steps), re.I)) != 2:
        problems.append(f"{label}: a step besides the install and its retry names the installer action")
    if sum("install-nix-resilience.sh" in s for s in all_steps) != 2:
        problems.append(f"{label}: install-nix-resilience.sh must run in two steps, one wait and one recover")
    uses = {INSTALLER_USES.search(s).groups() for s in (first, second)}
    if len(uses) != 1:
        problems.append(f"{label}: the install and its retry use different installer actions: {sorted(map(str, uses))}")
    if "continue-on-error: true" not in first:
        problems.append(f"{label}: the first install step lacks continue-on-error: true, so its retry never runs")
    id_match = re.search(r"^      id: (\S+)$", first, re.M)
    before = all_steps[: installs[0]]
    between = all_steps[installs[0] + 1 : installs[1]]
    wait = [s for s in before if 'install-nix-resilience.sh" wait' in s]
    if not wait:
        problems.append(f"{label}: no install-nix-resilience.sh wait step before the Nix install")
    else:
        exact_step(wait[0], "wait", 'install-nix-resilience.sh" wait', field(first, "if"), label, problems)
    recover = [s for s in between if 'install-nix-resilience.sh" recover' in s]
    if not recover:
        problems.append(f"{label}: no install-nix-resilience.sh recover step between the install and its retry")
    else:
        exact_step(recover[0], "recover", 'install-nix-resilience.sh" recover', field(second, "if"), label, problems)
    if not id_match:
        problems.append(f"{label}: the first install step has no id for the retry to test")
    else:
        outcome = f"steps.{id_match.group(1)}.outcome == 'failure'"
        for name, step in (("recover", recover[0] if recover else ""), ("retry", second)):
            if outcome not in step:
                problems.append(f"{label}: the {name} step does not run only when the first install failed ({outcome})")
        if "continue-on-error" in second:
            problems.append(f"{label}: the retry must not continue-on-error: a second failure fails the job")
    tags = {installer_tag(ref, comment, label, problems) for ref, comment in uses}
    if None in tags or len(tags) != 1:
        return None
    return "DeterminateSystems/nix-installer-action@" + tags.pop()


def step_block(step: str, name: str) -> dict[str, str]:
    """The `name:` mapping (`with:` or `env:`) of a step, as key to raw value.

    A single-quoted value is returned in double quotes: the two repositories'
    formatters quote differently. A key with no value stays apart from `""`.
    """
    block = re.search(rf"^      {name}:\n((?:        .*(?:\n|$)|[ \t]*\n)+)", step, re.M)
    if not block:
        return {}
    pairs = re.findall(r"^        ([A-Za-z0-9_-]+):[ \t]*(.*?)[ \t]*$", block.group(1), re.M)
    return {key: re.sub(r"^'([^'\"\\]*)'$", r'"\1"', value) for key, value in pairs}


def pinned_nix(action: str, label: str, problems: list[str]) -> list[dict[str, str]]:
    """Check the pinned-Nix wiring; return the installer steps' `with:` inputs."""
    all_steps = steps(action)
    installs = [i for i, s in enumerate(all_steps) if INSTALLER_USES.search(s)]
    withs = [step_block(all_steps[i], "with") for i in installs]

    def running(mode: str) -> list[int]:
        # The whole mode: `fetch` is not `fetch-installer`.
        mode_re = re.compile(rf'pinned-nix\.sh" {re.escape(mode)}(?![\w-])')
        return [i for i, s in enumerate(all_steps) if mode_re.search(s)]

    fetch, check, report = running("fetch"), running("check"), running("report")
    fetch_installer = running("fetch-installer")
    condition = field(all_steps[installs[0]], "if") if installs else None
    for mode, found, when in (
        ("fetch", fetch, condition),
        ("fetch-installer", fetch_installer, condition),
        ("check", check, condition),
        ("report", report, condition and condition.replace("!=", "==")),
    ):
        for i in found:
            exact_step(all_steps[i], f"pinned-nix.sh {mode}", f'pinned-nix.sh" {mode}', when, label, problems)
    if installs and condition is None:
        problems.append(f"{label}: the first install step has no condition, so it runs on a runner that has Nix")
    for i, inputs in zip(installs, withs):
        for key, value in inputs.items():
            if value[:1] in ("|", ">"):
                problems.append(f"{label}: an installer step's {key} is a block, which this check does not read")
        if re.search(r"access-tokens|github\.token|secrets\.", all_steps[i]):
            problems.append(f"{label}: an installer step names a token")
    for line in "".join(all_steps).splitlines():
        if re.match(r"\s*nixpkgs=", line) and line.strip() != LOCKED_NIXPKGS:
            problems.append(f"{label}: nixpkgs is not the pin's locked one: {line.strip()}")
        if re.search(r"(?<!\$)\bnixpkgs(?:[/?][^\s\"'#]*)?#", line, re.I):
            problems.append(f"{label}: a package comes from an unlocked nixpkgs: {line.strip()}")
    if len(fetch) != 1:
        problems.append(f"{label}: expected exactly one pinned-nix.sh fetch step, found {len(fetch)}")
    else:
        if installs and fetch[0] > installs[0]:
            problems.append(f"{label}: the pinned Nix is downloaded after the install")
        fetch_id = re.search(r"^      id: (\S+)$", all_steps[fetch[0]], re.M)
        if not fetch_id:
            problems.append(f"{label}: the pinned-nix.sh fetch step has no id for the install to read")
        else:
            want = "${{ steps.%s.outputs.path }}" % fetch_id.group(1)
            for name, inputs in zip(("install", "retry"), withs):
                if inputs.get("nix-package-url") != want:
                    problems.append(f"{label}: the {name} step does not install the pinned tarball"
                                    f" (nix-package-url: {want})")
    if len(fetch_installer) != 1:
        problems.append(f"{label}: expected exactly one pinned-nix.sh fetch-installer step, found {len(fetch_installer)}")
    else:
        if installs and fetch_installer[0] > installs[0]:
            problems.append(f"{label}: the pinned nix-installer is downloaded after the install")
        installer_id = re.search(r"^      id: (\S+)$", all_steps[fetch_installer[0]], re.M)
        if not installer_id:
            problems.append(f"{label}: the pinned-nix.sh fetch-installer step has no id for the install to read")
        else:
            output = "${{ steps.%s.outputs.%s }}"
            want = output % (installer_id.group(1), "root")
            for name, inputs in zip(("install", "retry"), withs):
                if inputs.get("local-root") != want:
                    problems.append(f"{label}: the {name} step does not run the pinned nix-installer (local-root: {want})")
            for step in all_steps:
                if 'install-nix-resilience.sh" recover' not in step:
                    continue
                env = step_block(step, "env")
                for key, name in (("SETUP_NIX_INSTALLER", "installer"), ("SETUP_NIX_INSTALLER_SHA256", "installer-sha256")):
                    want = output % (installer_id.group(1), name)
                    if env.get(key) != want:
                        problems.append(f"{label}: the recover step is not given the pinned nix-installer ({key}: {want})")
    if len(check) != 1 or (installs and check[0] < installs[-1]):
        problems.append(f"{label}: no single pinned-nix.sh check step after the install and its retry")
    if len(report) != 1:
        problems.append(f"{label}: no single pinned-nix.sh report step for a runner that already has Nix")

    sources = {step_block(all_steps[i], "env").get("SETUP_NIX_NIX_PIN") for i in fetch + fetch_installer + check + report}
    if len(sources) > 1:
        problems.append(f"{label}: the pinned-nix.sh steps read different pins: {sorted(map(str, sources))}")
    source = next(iter(sources)) if len(sources) == 1 else None
    if sources and len(sources) == 1:
        match = PIN_SOURCES[label].match(source or "")
        if not match:
            problems.append(f"{label}: the pinned-nix.sh steps read the pin from {source!r}, not from"
                            f" {PIN_SOURCES[label].pattern}")
        elif label in PIN_SOURCE_SCRIPT:
            reader = [i for i, s in enumerate(all_steps)
                      if re.search(rf"^      id: {re.escape(match.group(1))}$", s, re.M)]
            if not reader or PIN_SOURCE_SCRIPT[label] not in all_steps[reader[0]]:
                problems.append(f"{label}: the pin comes from step {match.group(1)!r}, which does not"
                                f" run {PIN_SOURCE_SCRIPT[label]}")
            elif any(reader[0] > i for i in fetch + fetch_installer):
                problems.append(f"{label}: the pin is read after a download that needs it")
    return withs


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def compare(devops_root: Path, mga_root: Path) -> list[str]:
    problems: list[str] = []
    paths = {}
    for side, root, files in (("devops-modules", devops_root, DEVOPS_FILES), ("metacraft-github-actions", mga_root, MGA_FILES)):
        for kind, rel in files.items():
            path = root / rel
            if not path.is_file():
                problems.append(f"{side}: missing {rel}")
            paths[(side, kind)] = path
    if not (paths[("devops-modules", "action")].is_file() and paths[("metacraft-github-actions", "action")].is_file()):
        return problems

    devops_action = paths[("devops-modules", "action")].read_text()
    mga_action = paths[("metacraft-github-actions", "action")].read_text()
    devops_conf = nix_conf(devops_action, "devops-modules", problems)
    mga_conf = nix_conf(mga_action, "metacraft-github-actions", problems)

    for key in sorted(set(devops_conf) | set(mga_conf)):
        if key in INTENTIONAL_DIFFERENCES:
            continue
        if key not in devops_conf or key not in mga_conf:
            only = "devops-modules" if key in devops_conf else "metacraft-github-actions"
            value = (devops_conf if key in devops_conf else mga_conf)[key]
            problems.append(f"nix.conf: {key} = {value} is set only in {only}")
            continue
        left, right = devops_conf[key], mga_conf[key]
        if key in BASE_COMPARED:
            left, right = strip_interpolations(left), strip_interpolations(right)
        if left != right:
            problems.append(f"nix.conf: {key} differs: devops-modules {left!r}, metacraft-github-actions {right!r}")

    devops_mode = preflight(devops_action, "devops-modules", problems)
    mga_mode = preflight(mga_action, "metacraft-github-actions", problems)
    if devops_mode is not None and mga_mode is not None and devops_mode != mga_mode:
        problems.append(f"substituter-preflight default differs: devops-modules {devops_mode!r}, metacraft-github-actions {mga_mode!r}")

    devops_installer = install_retry(devops_action, "devops-modules", problems)
    mga_installer = install_retry(mga_action, "metacraft-github-actions", problems)
    if devops_installer and mga_installer and devops_installer != mga_installer:
        problems.append(f"installer action differs: devops-modules {devops_installer}, metacraft-github-actions {mga_installer}")

    devops_with = pinned_nix(devops_action, "devops-modules", problems)
    mga_with = pinned_nix(mga_action, "metacraft-github-actions", problems)
    for label, pair in (("devops-modules", devops_with), ("metacraft-github-actions", mga_with)):
        if len(pair) == 2:
            for key in sorted(INTENTIONAL_WITH_DIFFERENCES):
                if pair[0].get(key) != pair[1].get(key):
                    problems.append(f"{label}: the install and its retry set {key} differently:"
                                    f" {pair[0].get(key)!r}, {pair[1].get(key)!r}")
    for name, left, right in zip(("install", "retry"), devops_with, mga_with):
        for key in sorted(set(left) | set(right)):
            if key in INTENTIONAL_WITH_DIFFERENCES:
                continue
            if left.get(key) != right.get(key):
                problems.append(f"installer {name} step: {key} differs: devops-modules {left.get(key)!r},"
                                f" metacraft-github-actions {right.get(key)!r}")

    for kind in SHARED:
        left, right = paths[("devops-modules", kind)], paths[("metacraft-github-actions", kind)]
        if not (left.is_file() and right.is_file()):
            continue
        if digest(left) != digest(right):
            problems.append(f"{left.name} differs between {DEVOPS_FILES[kind]} and {MGA_FILES[kind]}; copy one over the other")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--devops-root", type=Path, required=True)
    parser.add_argument("--mga-root", type=Path, required=True)
    args = parser.parse_args()
    problems = compare(args.devops_root, args.mga_root)
    for problem in problems:
        print(f"setup-nix drift: {problem}")
    if problems:
        print(f"setup-nix alignment: {len(problems)} difference(s). Change BOTH actions, or record an intentional difference with its reason.")
        return 1
    print("setup-nix alignment: devops-modules and metacraft-github-actions agree.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
