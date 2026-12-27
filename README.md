# Nixos-Modules

This repository contains a collection of Nix packages and NixOS modules, commonly used by the Metacraft Labs development team.

## Documentation

- [Shard Splitting Architecture](docs/shard-splitting-architecture.md) — Distributed CI/CD evaluation with the `shardSplit` flake module

## GitHub Workflows

### CI Workflow

To use this repo's CI workflow, add the following to your repository:

```yml
jobs:
  call-ci:
    uses: metacraft-labs/devops-modules/.github/workflows/ci.yml@dev
    secrets: inherit
```

### Reusable Workflows

The following reusable workflows are available in `.github/workflows/`:

#### [`reusable-flake-checks-ci-matrix.yml`](.github/workflows/reusable-flake-checks-ci-matrix.yml)

Runs flake checks with shard-based parallelization. See [Shard Splitting Architecture](docs/shard-splitting-architecture.md).

```yml
jobs:
  ci:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-flake-checks-ci-matrix.yml@dev
    secrets:
      # Read access for every run; the push token only on a protected-branch push.
      ATTIC_PULL_TOKEN: ${{ secrets.ATTIC_PULL_TOKEN }}
      ATTIC_TOKEN: ${{ github.event_name == 'push' && github.ref == 'refs/heads/main' && github.ref_protected && secrets.ATTIC_TOKEN || '' }}
    with:
      runners: | # json
        {
          "x86_64-linux": ["self-hosted", "nixos", "x86-64-v3", "bare-metal"],
          "aarch64-darwin": ["self-hosted", "macOS", "aarch64-darwin"]
        }
      # JSON-encoded runner for Final Results and deploy orchestration.
      # Defaults to the off-target GitHub-hosted runner "ubuntu-latest".
      results-runner: '"ubuntu-latest"'
```

#### [`reusable-lint.yml`](.github/workflows/reusable-lint.yml)

Runs pre-commit hooks for linting and formatting checks. Before the hooks run
it initializes git submodules (`submodules: auto`) and materializes the repo's
reprobuild develop set — the sibling repos its committed `repro.lock` pins, at
the pinned revisions, placed where `repro develop` would place them
(`develop-set: auto`). Set either input to `off` to skip it.

```yml
jobs:
  lint:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-lint.yml@dev
    secrets:
      NIX_GITHUB_TOKEN: ${{ secrets.NIX_GITHUB_TOKEN }}
```

#### [`reusable-merge.yml`](.github/workflows/reusable-merge.yml)

Merges a source branch into a target branch with `--no-ff` and pushes the result.

```yml
jobs:
  promote:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-merge.yml@dev
    with:
      source_branch: main
      target_branch: testnet
```

#### [`reusable-nix-diff.yml`](.github/workflows/reusable-nix-diff.yml)

On pull requests, builds every machine under a flake attribute on both the PR and a synthetic base branch and comments the derivation diff.

```yml
jobs:
  nix-diff:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-nix-diff.yml@dev
    secrets:
      NIX_GITHUB_TOKEN: ${{ secrets.NIX_GITHUB_TOKEN }}
    with:
      # Flake attribute to enumerate machines (must be an attrset of derivations)
      machines-attr: legacyPackages.x86_64-linux.bareMetalMachines
```

#### [`reusable-recorder-ci.yml`](.github/workflows/reusable-recorder-ci.yml)

Shared lint-and-test CI for the CodeTracer recorder fleet: `setup-dev-env`, an optional recorder-specific `just` prep recipe (`prepare-recipe`), then `just lint` / `just test`, with failure logs uploaded to GitHub and mirrored to the S3 artifact store. For a public repository, Linux arm64 runs as a job of its own on a GitHub-hosted runner; it names no secret, reads its siblings and flake inputs anonymously and does not mirror its logs.

```yml
jobs:
  ci:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-recorder-ci.yml@dev
    secrets: inherit
```

The CI token can read only the repositories in the `repositories` input, by default `codetracer-trace-format` and `codetracer-trace-format-nim`. A recorder whose setup clones another private repository passes the full list, one name per line. The token serves the setup steps only; it does not reach the prepare recipe, `just lint` and `just test`.

A recorder whose `just lint` or `just test` calls `repro` passes `install-repro: true`; the workflow then installs the CLI before both. It is off by default, because on linux-arm64 and macOS the install can take 16 to 44 minutes.

#### [`reusable-terraform-ci.yml`](.github/workflows/reusable-terraform-ci.yml)

Terraform/OpenTofu CI for a single root, in one of three modes: `pr` (offline checks + plan), `apply` (apply on merge), `drift` (scheduled drift check). It has a large input surface (backends, credential modes, Checkov, smoke tests); see [`terraform/ci/README.md`](terraform/ci/README.md) for the root `metadata.json` contract and the `terraform-ci-matrix` generator that feeds it.

```yml
jobs:
  terraform:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-terraform-ci.yml@dev
    secrets:
      AGENIX_CI_PRIVATE_KEY: ${{ secrets.AGENIX_CI_PRIVATE_KEY }}
      NIX_GITHUB_TOKEN: ${{ secrets.NIX_GITHUB_TOKEN }}
    with:
      mode: pr
      working_directory: cloudflare
```

Large Nix closures can opt into `reclaim_hosted_runner_disk: true` when the
selected runner is standard GitHub-hosted Linux. Before installing or invoking
Nix, Setup Nix removes only its fixed preinstalled-tool allowlist and fails if
the runner identity is different or less than 20 GiB remains. The input
defaults to `false`; do not enable it for self-hosted or non-Linux runners.

#### [`reusable-update-flake-lock.yml`](.github/workflows/reusable-update-flake-lock.yml)

Updates `flake.lock` and creates a PR. Supports GPG-signed commits.

```yml
jobs:
  update-flake-lock:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-update-flake-lock.yml@dev
    secrets:
      CREATE_PR_APP_ID: ${{ secrets.APP_ID }}
      CREATE_PR_APP_PRIVATE_KEY: ${{ secrets.APP_PRIVATE_KEY }}
      NIX_GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
      GIT_GPG_SIGNING_SECRET_KEY: ${{ secrets.GIT_GPG_SIGNING_SECRET_KEY }}
    with:
      runner: '["self-hosted", "Linux", "x86-64-v2"]'
      sign-commits: true
```

#### [`reusable-update-flake-packages.yml`](.github/workflows/reusable-update-flake-packages.yml)

Updates individual flake packages using [`nix-update-action`](https://github.com/metacraft-labs/nix-update-action) and creates PRs.

```yml
jobs:
  update-packages:
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-update-flake-packages.yml@dev
    secrets:
      CREATE_PR_APP_ID: ${{ secrets.APP_ID }}
      CREATE_PR_APP_PRIVATE_KEY: ${{ secrets.APP_PRIVATE_KEY }}
```

## Local builds and RunQuota

The one heavy local build in the `Justfile`, building the `ci-image` closure for
`just image` (and so `just exec` and `just act`), takes a lease from the host's
RunQuota budget and runs at the width it is granted: the `nix` adapter of
`runquota run` adds `--max-jobs 1 --cores N` after `build`, and every other
argument passes through unchanged. Where `runquota` is not installed the command
runs as before. The adapter bounds `nix build` but not `nix run`, so the recipe
is a leased `nix build --no-link` followed by the unchanged `nix run`, which then
finds the closure built and only runs the copy script.

- `RQ= just image` runs without the lease; `RQ="runquota run --width 4 --" just image`
  pins the width.
- `--max-jobs 1` and `--cores N` limit LOCAL builds only; builds offloaded to
  remote builders are not counted against them.
- `just test-runquota-bridge` checks the bound against a private `runquotad` and
  a stub `nix`; `--mutate` shows the check fails when the bridge is removed.

## MCL CLI Tool

The `mcl-devops` tool is a Swiss-knife CLI for managing NixOS deployments. For development best practices, see [packages/mcl-devops/AGENTS.md](packages/mcl-devops/AGENTS.md).

### Available Commands

| Command             | Description                                                                                                              |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| `host-info`         | Returns system information (OS, BIOS, CPU, GPU, RAM, disks) as JSON                                                      |
| `hosts`             | Remote host management and network scanning                                                                              |
| `ci`                | Evaluates packages and compares to cached versions                                                                       |
| `ci-matrix`         | Print a table of the cache status of each package                                                                        |
| `print-table`       | Print a table of the cache status of each package                                                                        |
| `merge-ci-matrices` | Merge downloaded `matrix-pre.json` artifacts and emit GitHub outputs                                                     |
| `shard-matrix`      | Splits packages into shards for distributed CI. See [Shard Splitting Architecture](docs/shard-splitting-architecture.md) |
| `cache`             | Operate on deployment cache backends                                                                                     |
| `deploy-spec`       | Deploys machine specs to Cachix                                                                                          |
| `deploy-plan`       | Create a signed desired-state deployment manifest                                                                        |
| `deploy-apply`      | Target-side signed deployment apply wrapper                                                                              |
| `deploy-agent`      | Target-side pull agent for signed desired-state manifests                                                                |
| `deploy-reconcile`  | Converge signed desired-state deployments with latest-only semantics                                                     |
| `deploy-ssh`        | Direct one-target SSH deployment backed by `deploy-reconcile`                                                            |
| `deploy-status`     | Inspect deployment event logs                                                                                            |
| `machine`           | Create and manage NixOS machine configurations                                                                           |
| `config`            | Manage NixOS machine configurations (system, home, VM)                                                                   |
| `secret`            | Manage age-encrypted secrets for NixOS machines                                                                          |

Run `mcl-devops --help` or `mcl-devops <command> --help` for usage details, subcommands, and environment variables.

## Explicit hook installation

A development shell may intentionally leave Git hooks untouched. In that case,
expose the shared `lib/git-hooks-explicit-install.nix` function as an explicit
app instead of copying installation or ownership logic into the consumer. Pass
`pkgs`, the native `preCommit` configuration and the evaluated SHA256 of the
consumer's `flake.nix`. The function derives intended Git stages from the native
configuration and composes the same-repository guard with the native/Repro
handoff. Importing it does not change a shell hook. Pass the matching `repro`
package as `repro` to export `REPROBUILD_REPRO` to it; without that argument the
installer exports the caller's `REPROBUILD_REPRO`, or the `repro` on `PATH`, as
an absolute path. An unresolved constructor refuses installation.

Installation refuses unknown active hooks, unresolved legacy chains, foreign
hook paths and unknown configuration before native installation. Existing
managed hooks require the matching `REPROBUILD_REPRO` CLI. Its real constructor
runs in an owned Git fixture only to obtain canonical dispatcher bytes; the
exact checked-out `repro.lock`, when present, supplies its existing certificate
policy selector. Synthetic managed bodies are never used as authority. Existing
dispatcher and managed bytes must remain unchanged across installation.

Disabled `.sample` files are preserved unchanged, rather than compared with one
Git package's template catalogue. Their packaged interpreter paths can differ
from the Git version that created the checkout. The explicit app fails if its
post-installation native/managed inventory is incomplete or unexpected; it does
not turn a preservation conflict into a successful hook installation.

The owner regression has two enrolled layers. The pure
`checks.<system>.git-hooks-explicit-install` verifies construction, protocol,
refusal, preservation and native-only Git firing. The own-repository native
pre-commit gate also runs `test-git-hooks-explicit-integration`, exercising real
Git, unchanged managed hooks and native checks on the host. The existing
`pre-commit.check.enable = false` keeps that host gate out of pure Nix checks;
the independent pure regression does not inherit the host hook configuration.
The normal reusable lint workflow reaches the same native gate through the
pre-commit development shell. No missing-tool skip or canonical-byte rewriting
is used to make a builder impersonate that host environment.
