#!/usr/bin/env python3
"""Contract tests for scripts/ci/check_locked_pin_reachability.py.

Offline: the checker talks to a stub of the GitHub REST API on 127.0.0.1
(GITHUB_API_URL), which answers the compare and contents endpoints from a
table each case sets up and records every request. Every negative case names
the one rule it exercises and asserts the checker fails with a message naming
it, so a checker with that rule removed cannot pass this suite.

LOCK_PIN_CHECKER runs the suite against another copy of the checker (used to
prove each case fails when its check is removed).

    python3 scripts/tests/test_locked_pin_reachability.py
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

REPO_ROOT = Path(__file__).resolve().parents[2]
CHECKER = Path(os.environ.get("LOCK_PIN_CHECKER") or REPO_ROOT / "scripts/ci/check_locked_pin_reachability.py")
REPO_LOCKS = [REPO_ROOT / "flake.lock", REPO_ROOT / "packages/mcl-devops/src/mcl/utils/test/nix/shard-matrix-ok/flake.lock"]

MGA_REV = "1a" * 20
RB_REV = "2b" * 20
OTHER_REV = "3c" * 20
RQ_REV = "4d" * 20
NAR = "sha256-" + "A" * 43 + "="
RQ_REF = f"github:metacraft-labs/runquota/{RQ_REV}?narHash={NAR}"


class Stub:
    """compare[(repo, branch, rev)] is a compare `status` string or an HTTP
    code; contents[rev] is the pins/reprobuild.json body (dict, str or HTTP
    code). Anything not in the tables answers 404."""

    def __init__(self) -> None:
        self.compare: dict[tuple[str, str, str], object] = {}
        self.contents: dict[str, object] = {}
        self.default_compare: object = None
        self.requests: list[str] = []
        stub = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:
                pass

            def do_GET(self) -> None:
                stub.requests.append(self.path)
                url = urlparse(self.path)
                parts = url.path.split("/")
                answer: object = 404
                # /repos/<owner>/<repo>/compare/<base>...<head>
                if len(parts) == 6 and parts[1] == "repos" and parts[4] == "compare" and parts[2] == "metacraft-labs":
                    base, _, head = parts[5].partition("...")
                    answer = stub.compare.get((parts[3], base, head), stub.default_compare or 404)
                    if isinstance(answer, str):
                        answer = {"status": answer}
                # /repos/<owner>/metacraft-github-actions/contents/pins/reprobuild.json?ref=<rev>
                elif url.path == "/repos/metacraft-labs/metacraft-github-actions/contents/pins/reprobuild.json":
                    answer = stub.contents.get(parse_qs(url.query).get("ref", [""])[0], 404)
                if isinstance(answer, int):
                    self.send_response(answer)
                    self.end_headers()
                    return
                body = answer.encode() if isinstance(answer, str) else json.dumps(answer).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(body)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


def pin(rev: str = RB_REV, owner: str = "metacraft-labs", repo: str = "reprobuild", runquota_src: object = RQ_REF) -> dict:
    return {"schema": 1, "tool": "reprobuild", "owner": owner, "repo": repo, "rev": rev, "version": "0.0.0", "derived": {"runquota-src": runquota_src}}


def lock(nodes: dict) -> dict:
    root_inputs = {name: name for name in nodes}
    return {"nodes": {"root": {"inputs": root_inputs}, **nodes}, "root": "root", "version": 7}


def gh(repo: str, rev: str, owner: str = "metacraft-labs") -> dict:
    return {"locked": {"type": "github", "owner": owner, "repo": repo, "rev": rev, "narHash": "sha256-x"}, "original": {"type": "github", "owner": owner, "repo": repo}}


def good_stub() -> Stub:
    stub = Stub()
    stub.compare[("metacraft-github-actions", "dev", MGA_REV)] = "behind"
    stub.compare[("reprobuild", "dev", RB_REV)] = "identical"
    stub.compare[("runquota", "dev", RQ_REV)] = "behind"
    stub.contents[MGA_REV] = pin()
    return stub


def run(stub: Stub, *args: str) -> subprocess.CompletedProcess[str]:
    env = {**os.environ, "GITHUB_API_URL": stub.url, "LOCK_PIN_API_ATTEMPTS": "2", "LOCK_PIN_API_DELAY": "0"}
    env.pop("GITHUB_TOKEN", None)
    return subprocess.run([sys.executable, str(CHECKER), *args], capture_output=True, text=True, check=False, env=env)


def run_lock(stub: Stub, content: dict, scan: bool = False) -> subprocess.CompletedProcess[str]:
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "flake.lock"
        path.write_text(json.dumps(content))
        return run(stub, *(["--scan"] if scan else []), str(path))


FAILURES: list[str] = []


def case(name: str):
    def wrap(fn):
        try:
            fn()
            print(f"ok   {name}")
        except AssertionError as err:
            print(f"FAIL {name}: {err}")
            FAILURES.append(name)
        return fn

    return wrap


def expect(result: subprocess.CompletedProcess[str], rc: int, *needles: str) -> None:
    out = result.stdout + result.stderr
    assert result.returncode == rc, f"expected rc={rc}, got rc={result.returncode}\n{out}"
    for needle in needles:
        assert needle in out, f"expected {needle!r} in:\n{out}"


def main() -> int:
    mga_lock = lock({"metacraft-github-actions": gh("metacraft-github-actions", MGA_REV)})

    @case("reachable from dev: the mga rev and its reprobuild pin pass")
    def _():
        stub = good_stub()
        try:
            expect(
                run_lock(stub, mga_lock), 0,
                f"metacraft-labs/metacraft-github-actions {MGA_REV} is reachable from dev",
                f"metacraft-labs/reprobuild {RB_REV} is reachable from dev",
                f"derived.runquota-src: metacraft-labs/runquota {RQ_REV} is reachable from dev",
            )
        finally:
            stub.close()

    @case("reachable from agents only passes, after asking dev")
    def _():
        stub = good_stub()
        stub.compare[("metacraft-github-actions", "dev", MGA_REV)] = "diverged"
        stub.compare[("metacraft-github-actions", "agents", MGA_REV)] = "behind"
        stub.compare[("reprobuild", "dev", RB_REV)] = "ahead"
        stub.compare[("reprobuild", "agents", RB_REV)] = "identical"
        try:
            expect(
                run_lock(stub, mga_lock), 0,
                f"metacraft-github-actions {MGA_REV} is reachable from agents",
                f"reprobuild {RB_REV} is reachable from agents",
            )
        finally:
            stub.close()

    @case("a fork commit (diverged on dev, ahead on agents) is refused, naming lock, rev and branches")
    def _():
        stub = good_stub()
        stub.compare[("metacraft-github-actions", "dev", MGA_REV)] = "diverged"
        stub.compare[("metacraft-github-actions", "agents", MGA_REV)] = "ahead"
        try:
            expect(
                run_lock(stub, mga_lock), 1,
                "flake.lock: node 'metacraft-github-actions': metacraft-labs/metacraft-github-actions " + MGA_REV,
                "is not reachable from dev or agents (tried dev: diverged; agents: ahead)",
            )
        finally:
            stub.close()

    @case("a reprobuild pin on a fork commit is refused")
    def _():
        stub = good_stub()
        stub.compare[("reprobuild", "dev", RB_REV)] = "diverged"
        stub.compare[("reprobuild", "agents", RB_REV)] = "diverged"
        try:
            expect(
                run_lock(stub, mga_lock), 1,
                f"pins/reprobuild.json at metacraft-github-actions {MGA_REV}: metacraft-labs/reprobuild {RB_REV} is not reachable",
                "tried dev: diverged; agents: diverged",
            )
        finally:
            stub.close()

    @case("a commit the network does not have (404) is refused")
    def _():
        stub = good_stub()
        del stub.compare[("metacraft-github-actions", "dev", MGA_REV)]
        try:
            expect(run_lock(stub, mga_lock), 1, "tried dev: not found (404); agents: not found (404)")
        finally:
            stub.close()

    @case("an API error fails closed after retrying")
    def _():
        stub = good_stub()
        stub.compare[("metacraft-github-actions", "dev", MGA_REV)] = 502
        stub.compare[("metacraft-github-actions", "agents", MGA_REV)] = 403
        try:
            expect(run_lock(stub, mga_lock), 1, "dev: API error", "HTTP 502", "agents: API error", "HTTP 403", "not reachable from dev or agents")
            tries = [r for r in stub.requests if f"/compare/dev...{MGA_REV}" in r]
            assert len(tries) == 2, f"expected 2 attempts on dev, saw {len(tries)}"
        finally:
            stub.close()

    @case("an unreadable pins/reprobuild.json fails closed")
    def _():
        stub = good_stub()
        stub.contents[MGA_REV] = 500
        try:
            expect(run_lock(stub, mga_lock), 1, f"pins/reprobuild.json at metacraft-github-actions {MGA_REV}: cannot read it", "HTTP 500")
        finally:
            stub.close()

    @case("a malformed locked rev is refused before any API call")
    def _():
        stub = good_stub()
        try:
            bad = lock({"metacraft-github-actions": gh("metacraft-github-actions", MGA_REV.upper())})
            expect(run_lock(stub, bad), 1, "not 40 lowercase hex digits")
            bad = lock({"metacraft-github-actions": gh("metacraft-github-actions", "../../x")})
            expect(run_lock(stub, bad), 1, "not 40 lowercase hex digits")
            assert not stub.requests, f"API called for a malformed rev: {stub.requests}"
        finally:
            stub.close()

    @case("a fork owner under the input's name is refused")
    def _():
        stub = good_stub()
        stub.compare.clear()
        stub.default_compare = "identical"
        try:
            bad = lock({"metacraft-github-actions": gh("metacraft-github-actions", MGA_REV, owner="someone")})
            expect(run_lock(stub, bad), 1, "is someone/metacraft-github-actions, not metacraft-labs/metacraft-github-actions")
            bad = lock({"metacraft-github-actions": gh("other-actions", MGA_REV)})
            expect(run_lock(stub, bad), 1, "is metacraft-labs/other-actions, not metacraft-labs/metacraft-github-actions")
            bad = lock({"actions": gh("metacraft-github-actions", MGA_REV, owner="someone")})
            expect(run_lock(stub, bad), 1, "node 'actions' is someone/metacraft-github-actions")
        finally:
            stub.close()

    @case("a non-github input under the name is refused")
    def _():
        stub = good_stub()
        try:
            bad = lock({"metacraft-github-actions": {"locked": {"type": "git", "url": "https://example.org/metacraft-github-actions", "rev": MGA_REV}}})
            expect(run_lock(stub, bad), 1, "is not a locked github.com input")
        finally:
            stub.close()

    @case("a github input on another host is refused")
    def _():
        stub = good_stub()
        try:
            bad = gh("metacraft-github-actions", MGA_REV)
            bad["locked"]["host"] = "github.example.org"
            expect(run_lock(stub, lock({"metacraft-github-actions": bad})), 1, "is not a locked github.com input")
            assert not stub.requests, f"API called for an input on another host: {stub.requests}"
        finally:
            stub.close()

    # Each detection route on its own, in a scanned lock so that the required
    # lock's "no node locks it" refusal cannot stand in for it.
    @case("a node found only by its name is checked")
    def _():
        stub = good_stub()
        try:
            bad = lock({"reprobuild_3": {"locked": {"type": "path", "path": "/nix/store/x-source"}, "original": {"type": "path", "path": "/x"}}})
            expect(run_lock(stub, bad, scan=True), 1, "node 'reprobuild_3' is not a locked github.com input")
        finally:
            stub.close()

    @case("a node found only by its url is checked (git url and tarball)")
    def _():
        stub = good_stub()
        try:
            for url in (
                "https://github.com/someone/metacraft-github-actions.git",
                f"https://github.com/someone/metacraft-github-actions/archive/{MGA_REV}.tar.gz",
            ):
                bad = lock({"actions": {"locked": {"type": "git" if url.endswith(".git") else "tarball", "url": url}, "original": {"type": "git", "url": url}}})
                expect(run_lock(stub, bad, scan=True), 1, "node 'actions' is not a locked github.com input")
        finally:
            stub.close()

    @case("a pins/reprobuild.json with a malformed rev is refused")
    def _():
        stub = good_stub()
        stub.default_compare = "identical"
        try:
            for bad_rev in ("v0.2.38", RB_REV[:39], RB_REV.upper(), None):
                stub.contents[MGA_REV] = pin(rev=bad_rev)
                expect(run_lock(stub, mga_lock), 1, f"pins/reprobuild.json at metacraft-github-actions {MGA_REV} has rev", "not 40 lowercase hex digits")
            stub.contents[MGA_REV] = "not json"
            expect(run_lock(stub, mga_lock), 1, "not JSON")
        finally:
            stub.close()

    @case("a pins/reprobuild.json naming another repository is refused")
    def _():
        stub = good_stub()
        stub.default_compare = "identical"
        try:
            stub.contents[MGA_REV] = pin(owner="someone")
            expect(run_lock(stub, mga_lock), 1, "is someone/reprobuild, not metacraft-labs/reprobuild")
        finally:
            stub.close()

    rq_where = f"pins/reprobuild.json at metacraft-github-actions {MGA_REV}: derived.runquota-src"

    @case("runquota-src reachable from agents only passes, after asking dev")
    def _():
        stub = good_stub()
        stub.compare[("runquota", "dev", RQ_REV)] = "ahead"
        stub.compare[("runquota", "agents", RQ_REV)] = "identical"
        try:
            expect(run_lock(stub, mga_lock), 0, f"{rq_where}: metacraft-labs/runquota {RQ_REV} is reachable from agents")
            assert any(f"/repos/metacraft-labs/runquota/compare/dev...{RQ_REV}" in r for r in stub.requests), "dev was not asked"
        finally:
            stub.close()

    @case("a runquota-src on an unmerged branch (diverged) is refused, naming lock, mga rev, field, rev and answers")
    def _():
        stub = good_stub()
        stub.compare[("runquota", "dev", RQ_REV)] = "diverged"
        stub.compare[("runquota", "agents", RQ_REV)] = "ahead"
        try:
            expect(
                run_lock(stub, mga_lock), 1,
                f"flake.lock: node 'metacraft-github-actions': {rq_where}: metacraft-labs/runquota {RQ_REV} is not reachable from dev or agents",
                "tried dev: diverged; agents: ahead",
            )
        finally:
            stub.close()

    @case("a runquota-src commit the network does not have (404) is refused")
    def _():
        stub = good_stub()
        del stub.compare[("runquota", "dev", RQ_REV)]
        try:
            expect(run_lock(stub, mga_lock), 1, f"{rq_where}: metacraft-labs/runquota {RQ_REV} is not reachable", "tried dev: not found (404); agents: not found (404)")
        finally:
            stub.close()

    @case("a runquota-src API error fails closed after retrying")
    def _():
        stub = good_stub()
        stub.compare[("runquota", "dev", RQ_REV)] = 502
        stub.compare[("runquota", "agents", RQ_REV)] = 502
        try:
            expect(run_lock(stub, mga_lock), 1, f"{rq_where}: metacraft-labs/runquota {RQ_REV} is not reachable", "dev: API error", "HTTP 502")
            tries = [r for r in stub.requests if f"/runquota/compare/dev...{RQ_REV}" in r]
            assert len(tries) == 2, f"expected 2 attempts on dev, saw {len(tries)}"
        finally:
            stub.close()

    @case("a malformed runquota-src is refused, naming the field and value, before any runquota API call")
    def _():
        stub = good_stub()
        stub.default_compare = "identical"
        try:
            for bad in (
                f"github:someone/runquota/{RQ_REV}?narHash={NAR}",
                f"github:metacraft-labs/runquota-fork/{RQ_REV}?narHash={NAR}",
                f"github:metacraft-labs/reprobuild/{RQ_REV}?narHash={NAR}",
                f"github:Metacraft-Labs/runquota/{RQ_REV}?narHash={NAR}",
                f"github:metacraft-labs/runquota/{RQ_REV[:39]}?narHash={NAR}",
                f"github:metacraft-labs/runquota/{RQ_REV.upper()}?narHash={NAR}",
                f"github:metacraft-labs/runquota/dev?narHash={NAR}",
                f"github:metacraft-labs/runquota/x/{RQ_REV}?narHash={NAR}",
                f"github:metacraft-labs/runquota/{RQ_REV}/x?narHash={NAR}",
                f"github:metacraft-labs/runquota/{RQ_REV}?narHash={NAR}&ref=dev",
                f"github:metacraft-labs/runquota/{RQ_REV}?ref=dev",
                f"github:metacraft-labs/runquota/{RQ_REV}",
                f"git+https://github.com/metacraft-labs/runquota?rev={RQ_REV}&narHash={NAR}",
                f" github:metacraft-labs/runquota/{RQ_REV}?narHash={NAR}",
                f"github:metacraft-labs/runquota/{RQ_REV}?narHash={NAR}\n",
                {"owner": "metacraft-labs", "repo": "runquota", "rev": RQ_REV},
                None,
            ):
                stub.requests.clear()
                stub.contents[MGA_REV] = pin(runquota_src=bad)
                expect(run_lock(stub, mga_lock), 1, f"{rq_where} is {bad!r}, not github:metacraft-labs/runquota/")
                assert not any("/runquota/" in r for r in stub.requests), f"runquota API called for {bad!r}: {stub.requests}"
        finally:
            stub.close()

    @case("a reprobuild pin without derived.runquota-src is refused")
    def _():
        stub = good_stub()
        try:
            for derived in ({}, None, "x"):
                content = pin()
                if derived is None:
                    del content["derived"]
                else:
                    content["derived"] = derived
                stub.contents[MGA_REV] = content
                expect(run_lock(stub, mga_lock), 1, f"{rq_where} is missing", "must carry it")
        finally:
            stub.close()

    @case("an unknown key under derived is refused, naming it, and runquota-src is still checked")
    def _():
        stub = good_stub()
        content = pin()
        content["derived"]["nix-src"] = f"github:metacraft-labs/nix/{OTHER_REV}?narHash={NAR}"
        stub.contents[MGA_REV] = content
        try:
            expect(
                run_lock(stub, mga_lock), 1,
                f"pins/reprobuild.json at metacraft-github-actions {MGA_REV}: derived key 'nix-src' is not one this check verifies (runquota-src): refused",
                f"{rq_where}: metacraft-labs/runquota {RQ_REV} is reachable from dev",
            )
            content["derived"] = {"nix-src": content["derived"]["nix-src"]}
            expect(run_lock(stub, mga_lock), 1, "derived key 'nix-src' is not one this check verifies", f"{rq_where} is missing")
        finally:
            stub.close()

    @case("a runquota-src problem is reported alongside a reprobuild one")
    def _():
        stub = good_stub()
        stub.contents[MGA_REV] = pin(owner="someone", runquota_src="github:someone/runquota/x")
        try:
            expect(run_lock(stub, mga_lock), 1, "is someone/reprobuild, not metacraft-labs/reprobuild", f"{rq_where} is 'github:someone/runquota/x'")
        finally:
            stub.close()

    @case("a direct reprobuild node is checked against reprobuild's branches")
    def _():
        stub = good_stub()
        stub.compare[("reprobuild", "dev", OTHER_REV)] = "diverged"
        stub.compare[("reprobuild", "agents", OTHER_REV)] = "diverged"
        try:
            content = lock({"metacraft-github-actions": gh("metacraft-github-actions", MGA_REV), "reprobuild_2": gh("reprobuild", OTHER_REV)})
            expect(run_lock(stub, content), 1, f"node 'reprobuild_2': metacraft-labs/reprobuild {OTHER_REV} is not reachable")
            stub.compare[("reprobuild", "agents", OTHER_REV)] = "behind"
            expect(run_lock(stub, content), 0, f"node 'reprobuild_2': metacraft-labs/reprobuild {OTHER_REV} is reachable from agents")
        finally:
            stub.close()

    @case("a required lock without the mga input is refused; a scanned one passes")
    def _():
        stub = good_stub()
        try:
            empty = lock({"nixpkgs": gh("nixpkgs", OTHER_REV, owner="NixOS")})
            expect(run_lock(stub, empty), 1, "no node locks metacraft-labs/metacraft-github-actions")
            expect(run_lock(stub, empty, scan=True), 0)
        finally:
            stub.close()

    @case("this repository's locks have the shape the check reads")
    def _():
        stub = Stub()
        stub.default_compare = "identical"
        try:
            for path in REPO_LOCKS:
                mga = json.loads(path.read_text())["nodes"]["metacraft-github-actions"]["locked"]["rev"]
                stub.contents[mga] = pin()
            result = run(stub, *map(str, REPO_LOCKS))
            expect(result, 0, *(f"{path}: node 'metacraft-github-actions': metacraft-labs/metacraft-github-actions" for path in REPO_LOCKS))
            expect(result, 0, "pins/reprobuild.json at metacraft-github-actions")
            expect(result, 0, "derived.runquota-src: metacraft-labs/runquota")
        finally:
            stub.close()

    if FAILURES:
        print(f"{len(FAILURES)} case(s) failed: {', '.join(FAILURES)}")
        return 1
    print("all cases passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
