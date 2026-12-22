# Git hooks

The Metacraft Labs pre-commit hooks, in two layers and two forms.

## Two layers

**Layer 1 — the individual hooks**, each usable on its own. A consumer that
wants exactly one hook takes exactly one hook.

- `hooks.nix` — for flake consumers. A function from configuration to a set of
  `git-hooks.nix` hook definitions, one attribute per hook.
- `../.pre-commit-hooks.yaml` — the same layer, portable. It makes this
  repository a **pre-commit hook repository**, so any repo on any OS can name a
  hook by id with no flake and no `/nix/store`.

**Layer 2 — the MCL Standard Hook Set, named `mcl-standard-hooks`**: the
opinionated set our repos run in every project. A repo adopts it **by naming
it**, never by copying the membership, so adding a hook to the set reaches every
repo without an edit in any of them.

- `standard-hooks.nix` — for flake consumers. Installed by
  `../checks/pre-commit.nix`, which is what
  `nixos-modules.modules.flake.git-hooks` exports.
- `mcl-standard-hooks.yaml` — the same set, portable.

`metacraft-dev-guidelines/policies/repo-requirements.md` § 4 requires layer 2 by
name, for all three workspaces these modules serve.

## Installing from a devShell

Put `config.mcl.gitHooks.installationScript` in the devShell's `shellHook`, not
upstream's `config.pre-commit.installationScript`:

```nix
shellHook = ''
  # ... your own setup ...
'' + config.mcl.gitHooks.installationScript;
```

It runs upstream's installer only when the shell is entered from the flake's own
repository (`../lib/git-hooks-repo-guard.nix`), then hands the hook slots back
to Reprobuild where a Reprobuild hook dispatcher is installed
(`../lib/git-hooks-reprobuild-handoff.nix`): prek moves a dispatcher it finds to
`<hook>.legacy`, and the handoff puts it back and chains prek's shim as
`<hook>.repro-local`. It also writes `core.hooksPath` as an absolute path, since
upstream's relative `.git/hooks` resolves to nothing in a linked worktree. In a
repository without Reprobuild it changes nothing about how prek's hooks are
installed or run.

## Installing without a devShell

Every flake that imports `nixos-modules.modules.flake.git-hooks` also exports
its generated configuration as `packages.<system>.pre-commit-config`. One
build then gives a checkout its commit-time hooks, with no devShell to
evaluate:

```bash
nix build .#pre-commit-config -o .pre-commit-config.yaml
prek install
# In a Reprobuild-managed checkout, hand the hook slots back to Reprobuild with
# the pinned Reprobuild (`nixos-modules.reprobuild`), then confirm the anchor:
repro hooks ensure --vcs --re-anchor --no-write-report <checkout>
hooks-anchor-check <checkout>   # must print OK
```

`-o` makes `.pre-commit-config.yaml` the build's own garbage-collector root.
The file is the derivation both shells link, `devShells.pre-commit` and
upstream's installer inside `config.mcl.gitHooks.installationScript`, built
from the flake's full `pre-commit.settings`: the standard set plus the
consumer's own hooks and options. In this repository
`checks.<system>.pre-commit-config-output` asserts that it is byte-identical
to what both shells link, and `checks.<system>.pre-commit-config-output-red`
proves that check fails on a mutated configuration.

`prek install` moves a Reprobuild dispatcher it finds to `<hook>.legacy`; the
re-anchor puts the dispatchers back and chains prek's shim as
`<hook>.repro-local`. In a repository without Reprobuild, stop after
`prek install`.

## Two forms, and why both exist

**Pre-commit configuration is generally managed outside flakes here, because
flakes are not supported on Windows.** A hook set that exists only as a Nix
module is unavailable to every Windows developer, which makes it not actually
mandatory. Measured over the 159 directories of the reference workspace: 99
repos carry a `flake.nix`; **4** carry a real committed
`.pre-commit-config.yaml` (`agent-harbor`, `codetracer-engine-godot`,
`reprobuild-cmake`, `reprobuild-specs`); **15** carry one as a **symlink into
`/nix/store`** generated at devShell entry, which on Windows produces nothing at
all.

`agent-harbor` is the reference pattern and its config header states the design:
**the flake provides the tools, the committed config provides the rules**.

**Membership must be identical between the two forms.** Two expressions of one
list that disagree are worse than one expression that is awkward for half the
fleet, because neither reader can tell which is the rule. If you add a hook to
one, add it to the other in the same commit.

## The hook implementations

`mcl_git_hooks/ban_added_paths.py` is the mechanism behind
`ban-added-ct-recordings`: standard library only, no bash, no `/nix/store`, so
the _same_ implementation backs both forms. Read its docstring before changing
it — it documents why the rule is scoped to paths a commit **adds** (a copy or
rename onto a banned path included, a move of an already-banned path not) and
why it is Python rather than a shell one-liner.

`check-added-large-files` is not reimplemented. It already exists, maintained,
in `pre-commit/pre-commit-hooks`, and a second implementation of a rule is
exactly what we spend our time removing.

```bash
python3 git-hooks/test_ban_added_paths.py     # real git repos, no mocks
```

Every rule in that suite has both a planted defect that must be refused and a
legitimate case that must be accepted. A ban that never fires satisfies every
"must not commit" requirement ever written, so the pair is the test; either half
alone is not.
