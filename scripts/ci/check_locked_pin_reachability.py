#!/usr/bin/env python3
"""Refuse a flake.lock whose tool pins are not on an organisation branch.

This repository reaches the fleet's tool pins through one input,
metacraft-labs/metacraft-github-actions, and Reprobuild through the
`pins/reprobuild.json` that input carries (flake.nix, `builtins.getFlake
pins.reprobuild.flakeRef`). A github input is fetched by owner, repo and rev,
and GitHub serves every commit of a fork network under the parent's name, so a
lock can name metacraft-labs/metacraft-github-actions at a commit that exists
only on someone's fork. Lock review covers that case; this check makes it
mechanical. For every lock it is given it asserts:

  (a) each locked metacraft-github-actions node is exactly
      metacraft-labs/metacraft-github-actions at a full revision, and that
      revision is reachable from that repository's `dev` or `agents`;
  (b) the `pins/reprobuild.json` at that revision names exactly
      metacraft-labs/reprobuild at a full revision reachable from
      reprobuild's `dev` or `agents`;
  (c) that file's `derived.runquota-src`, the RunQuota source setup-dev-env
      builds the pinned client from, is exactly
      `github:metacraft-labs/runquota/<rev>?narHash=sha256-<hash>` (the shape
      pins/pin.schema.json gives a derived value), and rev is reachable from
      runquota's `dev` or `agents`. The entry is required: the schema leaves
      `derived` optional, but metacraft-github-actions' tools/check-pins.py
      requires exactly this key in the reprobuild pin, so a pin without it
      cannot be one that repository accepts. Any other key under `derived`
      is refused too: that check refuses keys it does not list, so a new one
      means a new derived pin, which this check must be extended to verify
      rather than pass unread;
  (d) any node locking reprobuild directly obeys the same rules as (b).

Reachability is asked of the REST compare API:
`GET /repos/{owner}/{repo}/compare/{branch}...{rev}` answers `behind` or
`identical` exactly when rev is an ancestor of, or equal to, the branch tip.
`ahead` and `diverged` (a fork commit, an unmerged PR branch) and a 404 are
not reachable. Any other answer, after retries, fails the check: it never
passes on an error.

Usage: check_locked_pin_reachability.py [--scan LOCK]... LOCK...

Each positional LOCK must lock metacraft-github-actions; a `--scan` LOCK is
checked for whatever such nodes it has. GITHUB_TOKEN authenticates the API
calls when set (read access to public repositories is enough), GITHUB_API_URL
overrides https://api.github.com, and LOCK_PIN_API_ATTEMPTS (default 3) and
LOCK_PIN_API_DELAY (seconds, default 5, doubled per retry) bound the retries.
Exit 0 when every pin is reachable, 1 when one is not or cannot be checked,
2 on a usage error.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

OWNER = "metacraft-labs"
MGA = "metacraft-github-actions"
REPROBUILD = "reprobuild"
RUNQUOTA = "runquota"
RUNQUOTA_KEY = "runquota-src"
RUNQUOTA_FIELD = f"derived.{RUNQUOTA_KEY}"
# The derived keys this check verifies; any other is refused, not skipped.
DERIVED_KEYS = (RUNQUOTA_KEY,)
BRANCHES = ("dev", "agents")
REACHABLE = ("behind", "identical")
PIN_FILE = "pins/reprobuild.json"

REV_RE = re.compile(r"[0-9a-f]{40}")
# The one shape accepted for derived.runquota-src: pin.schema.json's derived
# value pattern with the owner and repo fixed. No other query, path or ref.
RUNQUOTA_REF_RE = re.compile(rf"github:{OWNER}/{RUNQUOTA}/([0-9a-f]{{40}})\?narHash=sha256-[A-Za-z0-9+/]{{43}}=")
# A node name gets `_<n>` appended when a lock holds several nodes of one name.
NODE_SUFFIX_RE = re.compile(r"_[0-9]+$")
# A url naming either repository as a path segment: a git url, or a tarball
# such as github.com/<owner>/<repo>/archive/<rev>.tar.gz.
URL_REPO_RE = re.compile(r"/(metacraft-github-actions|reprobuild)(?:\.git)?(?:[/?#]|$)", re.IGNORECASE)


class ApiError(Exception):
    pass


class Api:
    def __init__(self, base: str, token: str | None, attempts: int, delay: float) -> None:
        self.base = base.rstrip("/")
        self.token = token
        self.attempts = attempts
        self.delay = delay
        self.cache: dict[str, tuple[int, bytes]] = {}

    def get(self, path: str, accept: str) -> tuple[int, bytes]:
        """(status, body) for a 200 or a 404; ApiError for anything else."""
        if path in self.cache:
            return self.cache[path]
        headers = {"Accept": accept, "User-Agent": "devops-modules-lock-pin-check", "X-GitHub-Api-Version": "2022-11-28"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        delay = self.delay
        last = ""
        for attempt in range(1, self.attempts + 1):
            try:
                with urllib.request.urlopen(urllib.request.Request(self.base + path, headers=headers), timeout=30) as resp:
                    result = (resp.status, resp.read())
                    self.cache[path] = result
                    return result
            except urllib.error.HTTPError as err:
                if err.code == 404:
                    result = (404, b"")
                    self.cache[path] = result
                    return result
                last = f"HTTP {err.code}"
            except (urllib.error.URLError, OSError) as err:
                last = f"{type(err).__name__}: {getattr(err, 'reason', err)}"
            print(f"attempt {attempt} of {self.attempts}: GET {path} failed ({last})", file=sys.stderr)
            if attempt < self.attempts:
                time.sleep(delay)
                delay *= 2
        raise ApiError(f"GET {path} failed after {self.attempts} attempts ({last})")


def reachability(api: Api, repo: str, rev: str) -> tuple[str | None, list[str]]:
    """The first branch `rev` is reachable from, and what each branch tried said."""
    tried = []
    for branch in BRANCHES:
        path = f"/repos/{OWNER}/{repo}/compare/{branch}...{rev}?per_page=1"
        try:
            status, body = api.get(path, "application/vnd.github+json")
        except ApiError as err:
            tried.append(f"{branch}: API error, {err}")
            continue
        if status == 404:
            tried.append(f"{branch}: not found (404)")
            continue
        try:
            answer = json.loads(body).get("status")
        except (ValueError, AttributeError):
            answer = None
        if not isinstance(answer, str):
            tried.append(f"{branch}: unreadable compare answer")
            continue
        if answer in REACHABLE:
            return branch, tried + [f"{branch}: {answer}"]
        tried.append(f"{branch}: {answer}")
    return None, tried


def candidate_repo(name: str, node: dict) -> str | None:
    """The pinned repository a node locks, judged by its name and its refs."""
    stem = NODE_SUFFIX_RE.sub("", name)
    if stem in (MGA, REPROBUILD):
        return stem
    for ref in (node.get("locked") or {}, node.get("original") or {}):
        repo = ref.get("repo")
        if isinstance(repo, str) and repo.lower() in (MGA, REPROBUILD):
            return repo.lower()
        url = ref.get("url")
        if isinstance(url, str):
            match = URL_REPO_RE.search(url)
            if match:
                return match.group(1).lower()
    return None


def locked_github_rev(where: str, locked: object, repo: str) -> tuple[str | None, str | None]:
    """(rev, None) when a lock's `locked` is exactly github.com OWNER/repo at a full rev, else (None, problem)."""
    if not isinstance(locked, dict) or locked.get("type") != "github" or locked.get("host") not in (None, "github.com"):
        return None, f"{where} is not a locked github.com input: {locked!r}"
    return pinned_rev(where, locked, repo)


def pinned_rev(where: str, ref: dict, repo: str) -> tuple[str | None, str | None]:
    """(rev, None) when `ref` names exactly OWNER/repo at a full rev, else (None, problem)."""
    owner, name, rev = ref.get("owner"), ref.get("repo"), ref.get("rev")
    if owner != OWNER or name != repo:
        return None, f"{where} is {owner}/{name}, not {OWNER}/{repo}: refused"
    if not isinstance(rev, str) or not REV_RE.fullmatch(rev):
        return None, f"{where} has rev {rev!r}, not 40 lowercase hex digits: refused"
    return rev, None


def check_reachable(api: Api, where: str, repo: str, rev: str) -> str | None:
    branch, tried = reachability(api, repo, rev)
    if branch:
        print(f"ok: {where}: {OWNER}/{repo} {rev} is reachable from {branch}")
        return None
    return (
        f"{where}: {OWNER}/{repo} {rev} is not reachable from {' or '.join(BRANCHES)} "
        f"(tried {'; '.join(tried)}). A commit that is only on a fork or an unmerged "
        f"branch is served under {OWNER}/{repo} too; relock to a commit on {' or '.join(BRANCHES)}"
    )


def check_mga_pin(api: Api, where: str, mga_rev: str) -> list[str]:
    pin_where = f"{where}: {PIN_FILE} at {MGA} {mga_rev}"
    path = f"/repos/{OWNER}/{MGA}/contents/{PIN_FILE}?ref={mga_rev}"
    try:
        status, body = api.get(path, "application/vnd.github.raw+json")
    except ApiError as err:
        return [f"{pin_where}: cannot read it: {err}"]
    if status == 404:
        return [f"{pin_where}: not found (404)"]
    try:
        pin = json.loads(body)
    except ValueError as err:
        return [f"{pin_where}: not JSON: {err}"]
    if not isinstance(pin, dict):
        return [f"{pin_where}: not a JSON object"]
    problems = []
    rev, problem = pinned_rev(pin_where, pin, REPROBUILD)
    if not problem:
        problem = check_reachable(api, pin_where, REPROBUILD, rev)
    if problem:
        problems.append(problem)
    problems += check_derived(api, pin_where, pin)
    return problems


def check_derived(api: Api, pin_where: str, pin: dict) -> list[str]:
    derived = pin.get("derived")
    if not isinstance(derived, dict):
        return [f"{pin_where}: {RUNQUOTA_FIELD} is missing (derived is {derived!r}); the reprobuild pin must carry it: refused"]
    problems = [
        f"{pin_where}: derived key {key!r} is not one this check verifies ({', '.join(DERIVED_KEYS)}): refused; "
        f"extend {os.path.basename(__file__)} to check it"
        for key in sorted(set(derived) - set(DERIVED_KEYS))
    ]
    problem = check_runquota_src(api, pin_where, derived)
    if problem:
        problems.append(problem)
    return problems


def check_runquota_src(api: Api, pin_where: str, derived: dict) -> str | None:
    where = f"{pin_where}: {RUNQUOTA_FIELD}"
    if RUNQUOTA_KEY not in derived:
        return f"{where} is missing (derived is {derived!r}); the reprobuild pin must carry it: refused"
    ref = derived[RUNQUOTA_KEY]
    match = RUNQUOTA_REF_RE.fullmatch(ref) if isinstance(ref, str) else None
    if not match:
        return f"{where} is {ref!r}, not github:{OWNER}/{RUNQUOTA}/<40 lowercase hex>?narHash=sha256-<hash>: refused"
    return check_reachable(api, where, RUNQUOTA, match.group(1))


def check_lock(api: Api, path: str, required: bool) -> list[str]:
    try:
        with open(path, encoding="utf-8") as f:
            lock = json.load(f)
        nodes = lock["nodes"]
        root = lock["root"]
        assert isinstance(nodes, dict)
    except (OSError, ValueError, KeyError, TypeError, AssertionError) as err:
        return [f"{path}: cannot read it as a flake lock: {err}"]
    problems = []
    seen_mga = False
    for name in sorted(nodes):
        node = nodes[name]
        if name == root or not isinstance(node, dict):
            continue
        repo = candidate_repo(name, node)
        if repo is None:
            continue
        where = f"{path}: node '{name}'"
        rev, problem = locked_github_rev(where, node.get("locked"), repo)
        if problem:
            problems.append(problem)
            continue
        problem = check_reachable(api, where, repo, rev)
        if problem:
            problems.append(problem)
        if repo == MGA:
            seen_mga = True
            problems += check_mga_pin(api, where, rev)
    if required and not seen_mga and not problems:
        problems.append(f"{path}: no node locks {OWNER}/{MGA}, so there is no pin to check: refused")
    return problems


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("locks", nargs="*", metavar="LOCK", help="a lock that must lock metacraft-github-actions")
    parser.add_argument("--scan", action="append", default=[], metavar="LOCK", help="a lock checked for whatever pin nodes it has")
    args = parser.parse_args(argv)
    if not args.locks and not args.scan:
        parser.error("no lock to check")
    try:
        attempts = int(os.environ.get("LOCK_PIN_API_ATTEMPTS", "3"))
        delay = float(os.environ.get("LOCK_PIN_API_DELAY", "5"))
    except ValueError as err:
        print(f"bad retry setting: {err}", file=sys.stderr)
        return 2
    if attempts < 1:
        print("LOCK_PIN_API_ATTEMPTS must be at least 1", file=sys.stderr)
        return 2
    api = Api(os.environ.get("GITHUB_API_URL") or "https://api.github.com", os.environ.get("GITHUB_TOKEN") or None, attempts, delay)
    problems = []
    for path in args.locks:
        problems += check_lock(api, path, required=True)
    for path in args.scan:
        problems += check_lock(api, path, required=False)
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
