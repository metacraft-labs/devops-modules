#!/usr/bin/env python3
"""Contract: the sensitive-change gate fires only for plans that change resources.

The `sensitive_change_label` records that a person read a plan that can alter
infrastructure. A plan whose only change is an output value
(`Changes to Outputs: ~ some_count = 282 -> 281`) exits 2 under
`tofu plan -detailed-exitcode`, but it adds, changes, destroys, moves and
imports nothing; asking for the label there trains reviewers to apply it
without reading.

So the gate keys on the resource counts the Plan step publishes (`to_add`,
`to_change`, `to_destroy`, `to_move`, `to_import`), like the destroy gate,
while `-detailed-exitcode` (`changes`) keeps answering "is there anything to
apply", which the apply path still needs for outputs-only plans.

The test runs the Plan step's own counting script, taken verbatim from the
workflow, on fixture plans, then evaluates the gate's `if:` expression against
the outputs it wrote, the way the runner does. Each case also states the
`-detailed-exitcode` result tofu gives that plan.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github/workflows/reusable-terraform-ci.yml"
PLAN_JOB = "credentialed-plan"
PLAN_STEP = "Plan"
GATE_STEP = "Sensitive-change gate"
LABEL = "sensitive-change"
COUNT_KEYS = ("to_add", "to_change", "to_destroy", "to_move", "to_import")


def resource(address: str, actions: list[str], **extra: object) -> dict:
    change: dict = {"actions": actions, "before": {}, "after": {}}
    change.update(extra.pop("change", {}))  # type: ignore[arg-type]
    entry = {
        "address": address,
        "mode": "managed",
        "type": address.split(".")[0],
        "name": address.split(".")[1],
        "change": change,
    }
    entry.update(extra)
    return entry


def plan(resource_changes: list[dict], output_changes: dict | None = None) -> dict:
    return {
        "format_version": "1.2",
        "terraform_version": "1.10.0",
        "resource_changes": resource_changes,
        "output_changes": output_changes or {},
    }


UNCHANGED_REPO = resource("github_repository.app", ["no-op"])

# (name, plan JSON, tofu -detailed-exitcode result, gate must fire)
CASES: list[tuple[str, dict, int, bool]] = [
    (
        # The reproducer: the whole plan is one output value; every resource
        # is a no-op and tofu still exits 2.
        "outputs-only plan",
        plan(
            [UNCHANGED_REPO],
            {
                "security_updates_count": {
                    "actions": ["update"],
                    "before": 282,
                    "after": 281,
                }
            },
        ),
        2,
        False,
    ),
    ("no changes", plan([UNCHANGED_REPO]), 0, False),
    ("add", plan([resource("github_repository.new", ["create"])]), 2, True),
    ("change", plan([resource("github_repository.app", ["update"])]), 2, True),
    ("destroy", plan([resource("github_repository.old", ["delete"])]), 2, True),
    (
        "replace",
        plan([resource("github_repository.app", ["delete", "create"])]),
        2,
        True,
    ),
    (
        # A moved block with no attribute diff is a no-op action that still
        # rewrites state; it must keep needing the label.
        "move only",
        plan(
            [
                resource(
                    "github_repository.renamed",
                    ["no-op"],
                    previous_address="github_repository.app",
                )
            ]
        ),
        2,
        True,
    ),
    (
        # An import block with no attribute diff is also a no-op action.
        "import only",
        plan(
            [
                resource(
                    "github_repository.adopted",
                    ["no-op"],
                    change={"importing": {"id": "adopted"}},
                )
            ]
        ),
        2,
        True,
    ),
    (
        "data source read",
        plan([{**resource("github_user.me", ["read"]), "mode": "data"}]),
        2,
        True,
    ),
    (
        "resource change alongside an output change",
        plan(
            [resource("github_repository.app", ["update"])],
            {"count": {"actions": ["update"], "before": 1, "after": 2}},
        ),
        2,
        True,
    ),
]


# --- GitHub Actions expression evaluation (the subset the gate uses) ---------

TOKEN_RE = re.compile(
    r"\s*(?:(?P<str>'(?:[^']|'')*')|(?P<num>\d+(?:\.\d+)?)"
    r"|(?P<op>&&|\|\||==|!=|>=|<=|>|<|!|\(|\))"
    r"|(?P<ident>[A-Za-z_][A-Za-z0-9_.-]*))"
)


def tokenize(expression: str) -> list[tuple[str, str]]:
    tokens = []
    position = 0
    expression = expression.strip()
    while position < len(expression):
        match = TOKEN_RE.match(expression, position)
        assert match and match.end() > position, (
            f"unsupported syntax in gate condition at {expression[position:]!r}"
        )
        kind = match.lastgroup
        assert kind is not None
        tokens.append((kind, match.group(kind)))
        position = match.end()
        while position < len(expression) and expression[position].isspace():
            position += 1
    return tokens


def to_number(value: object) -> float:
    if isinstance(value, bool):
        return 1.0 if value else 0.0
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if text == "":
        return 0.0
    try:
        return float(text)
    except ValueError:
        return float("nan")


def truthy(value: object) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    return value not in ("", None)


def compare(op: str, left: object, right: object) -> bool:
    if isinstance(left, str) and isinstance(right, str):
        a: object = left.lower()
        b: object = right.lower()
    else:
        a, b = to_number(left), to_number(right)
    return {
        "==": a == b,
        "!=": a != b,
        ">": a > b,  # type: ignore[operator]
        ">=": a >= b,  # type: ignore[operator]
        "<": a < b,  # type: ignore[operator]
        "<=": a <= b,  # type: ignore[operator]
    }[op]


def evaluate(expression: str, context: dict[str, str]) -> bool:
    tokens = tokenize(expression)
    position = 0

    def peek() -> tuple[str, str] | None:
        return tokens[position] if position < len(tokens) else None

    def take() -> tuple[str, str]:
        nonlocal position
        token = tokens[position]
        position += 1
        return token

    def primary() -> object:
        token = take()
        kind, value = token
        if kind == "op" and value == "(":
            result = disjunction()
            assert take() == ("op", ")"), "unbalanced parentheses in gate condition"
            return result
        if kind == "op" and value == "!":
            return not truthy(primary())
        if kind == "str":
            return value[1:-1].replace("''", "'")
        if kind == "num":
            return float(value)
        if kind == "ident":
            assert value in context, f"gate condition reads unknown context {value!r}"
            return context[value]
        raise AssertionError(f"unexpected token {value!r} in gate condition")

    def comparison() -> object:
        left = primary()
        token = peek()
        if (
            token
            and token[0] == "op"
            and token[1] in ("==", "!=", ">", ">=", "<", "<=")
        ):
            take()
            return compare(token[1], left, primary())
        return left

    def conjunction() -> object:
        result = comparison()
        while peek() == ("op", "&&"):
            take()
            right = comparison()
            result = right if truthy(result) else result
        return result

    def disjunction() -> object:
        result = conjunction()
        while peek() == ("op", "||"):
            take()
            right = conjunction()
            result = result if truthy(result) else right
        return result

    result = disjunction()
    assert position == len(tokens), "trailing tokens in gate condition"
    return truthy(result)


# --- Workflow extraction -------------------------------------------------------


def step(workflow: dict, name: str) -> dict:
    steps = [s for s in workflow["jobs"][PLAN_JOB]["steps"] if s.get("name") == name]
    assert len(steps) == 1, f"{PLAN_JOB}: expected one {name!r} step, got {len(steps)}"
    return steps[0]


def counting_script(plan_step: dict) -> str:
    match = re.search(r"<<'PY'\n(.*?)\nPY\n", plan_step["run"], re.DOTALL)
    assert match, "Plan step has no counting heredoc"
    return match.group(1) + "\n"


def plan_outputs(script: str, plan_json: dict, exit_code: int) -> dict[str, str]:
    """Run the Plan step's counting script the way the step does."""
    with tempfile.TemporaryDirectory() as tmp:
        plan_path = Path(tmp, "plan.json")
        output_path = Path(tmp, "github_output")
        plan_path.write_text(json.dumps(plan_json), encoding="utf-8")
        # The step writes `changes` from -detailed-exitcode before counting.
        output_path.write_text(
            f"changes={'true' if exit_code == 2 else 'false'}\n", encoding="utf-8"
        )
        subprocess.run(
            [sys.executable, "-", str(plan_path), str(output_path)],
            input=script,
            text=True,
            check=True,
            timeout=60,
        )
        outputs: dict[str, str] = {}
        for line in output_path.read_text(encoding="utf-8").splitlines():
            key, _, value = line.partition("=")
            outputs[key] = value
    return outputs


def gate_fires(condition: str, outputs: dict[str, str], label_input: str) -> bool:
    context = {f"steps.plan.outputs.{key}": value for key, value in outputs.items()}
    context["inputs.sensitive_change_label"] = label_input
    for key in (
        "changes",
        "json_plan_path",
        "plan_path",
        "text_plan_path",
        *COUNT_KEYS,
    ):
        context.setdefault(f"steps.plan.outputs.{key}", "")
    return evaluate(condition, context)


def validate(workflow_text: str, verbose: bool = False) -> None:
    workflow = yaml.safe_load(workflow_text)
    plan_step = step(workflow, PLAN_STEP)
    gate = step(workflow, GATE_STEP)

    # The apply-relevant "anything to apply" signal stays on the exit code.
    assert "-detailed-exitcode" in plan_step["run"], (
        "Plan step must keep -detailed-exitcode for the changes output"
    )
    assert 'echo "changes=true" >> "$GITHUB_OUTPUT"' in plan_step["run"], (
        "Plan step must keep publishing changes=true for exit code 2"
    )

    condition = str(gate.get("if", ""))
    script = counting_script(plan_step)
    failures = []
    for name, plan_json, exit_code, must_fire in CASES:
        outputs = plan_outputs(script, plan_json, exit_code)
        for key in COUNT_KEYS:
            assert key in outputs, f"{name}: Plan step did not publish {key}"
        fired = gate_fires(condition, outputs, LABEL)
        counts = ", ".join(f"{k}={outputs[k]}" for k in COUNT_KEYS)
        if verbose:
            print(
                f"  {name}: exit={exit_code} changes={outputs['changes']} {counts}"
                f" -> gate {'fires' if fired else 'skipped'}"
            )
        if fired != must_fire:
            failures.append(
                f"{name}: gate {'fired' if fired else 'did not fire'}, expected it "
                f"{'to fire' if must_fire else 'not to fire'} ({counts}, "
                f"changes={outputs['changes']}; if: {condition})"
            )
        # An empty input disables the gate whatever the plan says.
        assert not gate_fires(condition, outputs, ""), (
            f"{name}: gate fired with sensitive_change_label disabled"
        )
    assert not failures, "\n".join(failures)


def expect_failure(name: str, workflow_text: str, fragment: str) -> None:
    try:
        validate(workflow_text)
    except AssertionError as error:
        assert fragment in str(error), (
            f"{name}: rejected by the wrong guard; expected {fragment!r}, got {error}"
        )
        return
    raise AssertionError(f"{name}: weakened workflow was accepted")


def main() -> None:
    workflow_text = WORKFLOW_PATH.read_text(encoding="utf-8")
    validate(workflow_text, verbose=True)

    # Hostile mutations the contract must reject.
    gate_if_re = re.compile(
        r"(      - name: "
        + re.escape(GATE_STEP)
        + r"\n        if: )(.*?)(\n        env:)",
        re.DOTALL,
    )
    assert gate_if_re.search(workflow_text), "cannot locate the gate's if: for mutation"
    expect_failure(
        "gate keyed on the exit code",
        gate_if_re.sub(
            r"\1inputs.sensitive_change_label != '' && steps.plan.outputs.changes == 'true'\3",
            workflow_text,
            count=1,
        ),
        "outputs-only plan: gate fired",
    )
    expect_failure(
        "gate keyed on destroys only",
        gate_if_re.sub(
            r"\1inputs.sensitive_change_label != '' && steps.plan.outputs.to_destroy > 0\3",
            workflow_text,
            count=1,
        ),
        "add: gate did not fire",
    )
    expect_failure(
        "moves not counted",
        workflow_text.replace(
            '              if change.get("previous_address"):\n',
            "              if False:\n",
            1,
        ),
        "move only: gate did not fire",
    )
    expect_failure(
        "exit code dropped",
        workflow_text.replace("            -detailed-exitcode \\\n", "", 1),
        "-detailed-exitcode",
    )
    print("reusable Terraform sensitive-change gate contract: PASS")


if __name__ == "__main__":
    os.environ.setdefault("PYTHONDONTWRITEBYTECODE", "1")
    try:
        main()
    except AssertionError as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
