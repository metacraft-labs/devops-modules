"""Run the real `Final Results` / `Print CI Matrix` step when `compute-mcl-ref`
did not succeed.

`results` runs under `!cancelled()`, so it also runs when `Compute MCL
Reference` failed, was skipped or never left the queue. Its
`mcl_flake_cmd` output is then empty. The step's script is taken from the
workflow, its `${{ }}` expressions are rendered the way GitHub renders them
before the shell starts, and it runs in a real Bash process. GitHub's
expression service is hosted, so a narrow double renders the expressions this
step uses (needs references, `&&`, `||`, `==`); the existing cancellation test
uses the same kind of double for the job guards.

When `compute-mcl-ref` succeeded, `mcl_flake_cmd` points at a stub: the real
command evaluates a flake. The stub records its arguments and writes the
`comment.md` that `print-table` writes.
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml


WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/reusable-flake-checks-ci-matrix.yml"
if len(sys.argv) > 1:
    WORKFLOW = Path(sys.argv.pop(1))
JOBS = yaml.safe_load(WORKFLOW.read_text())["jobs"]
RESULTS = JOBS["results"]
STEP = next(step for step in RESULTS["steps"] if step.get("name") == "Print CI Matrix")
VERDICT = next(step for step in RESULTS["steps"] if step.get("run") == "exit 1")
BASH = os.environ.get("BASH_BIN") or shutil.which("bash")

EMPTY = '{"include":[]}'
NONEMPTY = '{"include":[{"name":"package","system":"x86_64-linux"}]}'
COMPUTE_JOB = JOBS["compute-mcl-ref"]["name"]

STUB = """set -euo pipefail
printf '%s\\n' "$*" > "$STUB_LOG"
cat "${PRECALC_MATRIX#@}" > "$STUB_MATRIX"
printf 'table\\n' > comment.md
"""

REFERENCE = re.compile(r"needs\.[\w-]+\.(?:outputs\.[\w-]+|result)|needs\.\*\.result|"
                       r"inputs\.[\w-]+|vars\.[\w-]+|secrets\.[\w-]+")


def evaluate(text, context):
    """Render one expression: references, string literals, ==, !=, &&, ||."""
    text = REFERENCE.sub(lambda match: repr(context.get(match.group(), "")), text.strip())
    text = text.replace("&&", " and ").replace("||", " or ")
    text = re.sub(r"!(?!=)", " not ", text)
    # Parenthesised so a multi-line expression stays one Python expression.
    return eval(f"({text})", {"__builtins__": {}}, {
        "contains": lambda values, value: value in values,
    })


def render(text, context):
    def value(match):
        result = evaluate(match.group(1), context)
        if isinstance(result, bool):
            return "true" if result else "false"
        return str(result)
    return re.sub(r"\$\{\{(.*?)\}\}", value, text, flags=re.S)


def context(compute_result, mcl_cmd, matrix):
    return {
        "needs.compute-mcl-ref.result": compute_result,
        "needs.compute-mcl-ref.outputs.mcl_flake_cmd": mcl_cmd,
        "needs.merge-matrices.result": "skipped",
        "needs.merge-matrices.outputs.full_matrix": "",
        "needs.merge-matrices.outputs.build_matrix": "",
        "needs.shard-matrix.outputs.full_matrix": matrix,
        "needs.shard-matrix.outputs.build_matrix": matrix,
        "inputs.push-deployment-caches": False,
        "needs.*.result": [compute_result, "success", "success", "skipped", "skipped"],
    }


class ResultsWithoutMclRef(unittest.TestCase):
    def run_step(self, ctx):
        work = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, work, True)
        runner_temp = work / "runner-temp"
        runner_temp.mkdir()
        checkout = work / "checkout"
        checkout.mkdir()
        log, matrix = work / "stub.log", work / "stub-matrix.json"
        stub = work / "mcl-stub"
        stub.write_text(f"#!{BASH}\n" + STUB)
        stub.chmod(0o755)
        ctx = dict(ctx)
        if ctx["needs.compute-mcl-ref.outputs.mcl_flake_cmd"] == "STUB":
            ctx["needs.compute-mcl-ref.outputs.mcl_flake_cmd"] = str(stub)
        env = {key: render(str(value), ctx) for key, value in STEP.get("env", {}).items()}
        env.update({
            # No `print-table` on PATH: an empty command must not find one.
            "PATH": os.environ["PATH"],
            "RUNNER_TEMP": str(runner_temp),
            "STUB_LOG": str(log),
            "STUB_MATRIX": str(matrix),
        })
        result = subprocess.run([BASH, "--noprofile", "--norc", "-eo", "pipefail", "-c", render(STEP["run"], ctx)], cwd=checkout,
                                env=env, capture_output=True, text=True)
        return result, checkout, log, matrix

    def test_failed_or_missing_compute_job_is_reported_not_executed(self):
        # infra PR #2284 ci-darwin: compute-mcl-ref never left the queue.
        for compute_result in ("failure", "cancelled", "skipped", ""):
            for matrix in (EMPTY, NONEMPTY):
                with self.subTest(compute_result=compute_result, matrix=matrix):
                    result, checkout, log, _ = self.run_step(context(compute_result, "", matrix))
                    output = result.stdout + result.stderr
                    self.assertEqual(result.returncode, 0, output)
                    self.assertNotIn("command not found", output)
                    self.assertFalse(log.exists(), "no mcl command may run")
                    self.assertIn("::warning", result.stdout)
                    self.assertIn(COMPUTE_JOB, result.stdout)
                    self.assertIn("compute-mcl-ref", result.stdout)
                    if compute_result:
                        self.assertIn(compute_result, result.stdout)
                    # The sticky-comment step that follows reads comment.md.
                    comment = (checkout / "comment.md").read_text()
                    self.assertIn(COMPUTE_JOB, comment)
                    self.assertIn("compute-mcl-ref", comment)

    def test_success_still_prints_the_table(self):
        for matrix in (EMPTY, NONEMPTY):
            with self.subTest(matrix=matrix):
                result, checkout, log, seen = self.run_step(context("success", "STUB", matrix))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(log.read_text().split(), ["print-table"])
                self.assertEqual(seen.read_text().strip(), matrix)
                self.assertEqual((checkout / "comment.md").read_text(), "table\n")
                self.assertNotIn("::warning", result.stdout)

    def test_verdict_rule_is_unchanged_when_compute_job_did_not_succeed(self):
        # An empty matrix stays green; a non-empty one fails on the needs.
        for compute_result in ("failure", "cancelled", "skipped"):
            for matrix in (EMPTY, NONEMPTY):
                with self.subTest(compute_result=compute_result, matrix=matrix):
                    selected = evaluate(VERDICT["if"], context(compute_result, "", matrix))
                    expected = matrix != EMPTY and compute_result in ("failure", "cancelled")
                    self.assertEqual(selected, expected)


if __name__ == "__main__":
    unittest.main()
