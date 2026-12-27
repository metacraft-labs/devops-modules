# Deployment Pull Agent

This module provides the opt-in target-side deployment path for NixOS and
nix-darwin. It is production-capable, but importing the generic module never
enables deployment by itself: the consuming infrastructure repository owns
target selection, manifest publication, trust roots, credentials, lifecycle
hooks, health policy, and rollout approval. Metacraft's production enablement
and operator runbook live in the `metacraft-labs/infra` repository.

## Architecture

The selected shape is publisher plus pull agent:

- CI or another publisher remains responsible for building closures, pushing
  them to an authenticated binary cache, creating signed desired-state
  manifests, and publishing only the manifests a target is allowed to read.
- The target-side `mcl-deploy-agent` service polls configured manifest files,
  directories, or HTTP(S) URLs and applies the latest signed manifest for its
  own target.
- No persistent central controller is required. A persistent service
  can still be added later if full-topology rehearsals prove that the simpler
  publisher plus pull-agent model is insufficient.

This keeps the target-side behavior small and preserves the signed manifest and
`deploy-apply` format. The agent does not define a second desired
state protocol. Cache selection is intentionally consumer-owned; the Metacraft
production integration uses private Attic and has no Cachix Deploy fallback.

## Target Rules

The agent is intentionally strict:

- Every manifest loaded from its configured sources must target the agent's
  configured `targetName`; a manifest for any other target is non-retryable.
- Every manifest must verify against the configured OpenSSH allowed-signers
  file or trusted public key before any state change or apply attempt.
- A target's sequence is its monotonic high-water mark, independently of
  `deploymentId`. A lower sequence is a mutation-free superseded no-op. At an
  equal sequence, only the exact same trusted signed manifest bytes are
  idempotent; any different payload (including one that reuses the same
  `deploymentId`) is a non-retryable `manifest_sequence_conflict`.
- A higher sequence is accepted even when it legitimately reuses the same
  `deploymentId`. Retry accounting and convergence evidence include the
  sequence and desired system path, so evidence from the older sequence cannot
  satisfy or exhaust the newer one.
- Only the highest valid sequence is applied.

Publishers should therefore expose per-target manifest paths or pre-filtered
directories. A shared mixed-target directory is rejected by design.

## State And Reporting

The pull agent reuses the M4 deployment state directory and event stream:

- Desired/current/failed/superseded/converged state stays under
  `/var/lib/mcl/deployments` on NixOS or the canonical
  `/private/var/lib/mcl/deployments` path on Darwin.
- Agent status is written only to
  `<stateDir>/agent-status/<target>.json`.
- `targets/<target>.json` is the complete signed desired-state manifest and is
  replaced atomically with mode `0640`. Before its deployment identity or
  sequence is used as a high-water mark, the agent binds the exact durable
  bytes in memory, validates required identity fields, confirms the target,
  and verifies the full payload against the configured manifest trust roots.
  The bound bytes and values are carried into `deploy-apply`; they are not
  reread for a later high-water or supersession decision. A path replacement
  between validation and recording fails closed before desired/current state,
  events, attempts, lifecycle hooks, activation, or rollback can change.
  Malformed, mismatched, unsigned, or tampered durable state likewise fails as
  `invalid_durable_state` without consuming an attempt or entering
  `deploy-apply`.
- Sequence refusal is decided before desired/current/superseded state or
  deployment events are written. A stale or equal-sequence conflicting
  manifest therefore cannot regress the durable target bytes, convergence
  evidence, agent status/attempts, lifecycle hooks, profile, or activation.
  The direct apply command returns `76` for an equal-sequence conflict; the
  pull agent reports the stable non-retryable error code
  `manifest_sequence_conflict` on stdout without overwriting durable status.
- Target-side deployment events are emitted by the existing `deploy-apply`
  path with `target.transport = "pull-agent"` and
  `backend.controller = "mcl-deploy-agent"`.

The current reporter coverage is the M4 event stream: restore, switch,
healthcheck, rollback, and complete events. Dedicated journald extraction and
more detailed switch progress capture are deferred until the full-topology
rehearsal defines the operator artifact format.

## Locking And Retries

The NixOS and nix-darwin modules wrap scheduled polls in `flock -n` using a
per-target runtime lock file, so an overlapping timer invocation exits without
starting another poll. Independently of those wrappers, `mcl-devops deploy-agent`,
`mcl-devops deploy-apply`, and desired-state recording take a shared internal
per-target state lock under `stateDir/locks`. The internal lock is held from
durable snapshot validation through the state transition, activation, events,
and final status. Direct CLI callers therefore cannot bypass serialization,
and a stale signed writer that began first but acquires the lock after a newer
writer is reclassified against the newer signed high-water state instead of
overwriting it.

The application-owned `stateDir/locks` directory must be owned by the
effective deployment user with exact mode `0700`; existing `0750`, `0500`, or
otherwise mismatched directories are rejected rather than silently accepted
or repaired. Lock leaves must be regular, singly-linked, same-owner files with
exact mode `0600`.

Before a direct CLI invocation creates a missing state directory, it walks and
pins every ancestor with no-follow directory descriptors. Ancestors must be
owned by root or the effective deployment user and must not be group- or
world-writable; root-owned sticky shared directories such as `/tmp` are the
only exception. Darwin's fixed `/var` and `/tmp` aliases are normalized to
their `/private` paths before the walk. Any other symlink or unsafe ancestor
fails before the filesystem is mutated.

On NixOS, the service's `ExecStartPre` is the sole upgrade migration boundary:
inside the declaratively protected root-owned state directory it creates an
absent `locks` child as `root:root` mode `0700`, or narrows a legitimate
root-owned legacy `0750`/`0755` directory to `0700`. It binds the child with
no-follow directory descriptors, refuses symlinks, non-directories, unexpected
owners/groups or modes, and revalidates the inode after migration before `mcl-devops`
can execute. Generic CLI callers remain fail-closed and never repair unsafe
existing state.

Retry handling is bounded:

- Source read or fetch failures are retryable.
- Apply failures are retryable until `maxAttempts` is reached.
- A closure restore that fails transiently (the `agent-restore` event's
  `cache_restore_failed` error is `retryable`: HTTP 5xx, a timeout, a
  connection reset) does not increment `attempts`. The agent records
  `deferred` with error code `cache_restore_backoff` and adds `retryAt` (Unix
  seconds), `backoffSeconds` and `restoreFailures` (consecutive transient
  failures) to its status. Runs before `retryAt` do not touch the cache. The
  delay starts at two minutes and doubles per consecutive transient failure up
  to one hour, plus up to the same again in jitter derived from the target and
  the failure time, so hosts that miss the cache together retry apart. There is
  no transient budget: a cache that stays broken keeps the host `deferred` and
  retrying about hourly, and every failed restore still emits
  `cache_restore_failed` (`mcl_deployment_cache_restore_failures_total`) for
  alerting. The backoff is kept per target in
  `<stateDir>/cache-restore-backoff/<target>.json`, so a newer manifest waits
  for it too. A successful restore or a non-retryable restore failure (HTTP
  4xx, unrecognised output) clears it; the latter is an ordinary failed attempt.
  A direct `deploy-apply` run has no retry loop: a transient restore failure
  fails it with exit 1, as before.
- A pre-switch readiness hook that exits with status 75 records `deferred`,
  remains retryable, and does not increment `attempts`. Other hook failures are
  ordinary apply failures and consume an attempt.
- A higher authenticated sequence whose desired system path is already the
  selected current generation is durably accepted with zero new transaction
  attempts. A lifecycle-enabled deployment must first run its dedicated
  `--already-current-recovery-hook`: exit zero certifies clean lifecycle state
  or completes retained recovery, while failure remains retryable without
  falsely recording convergence or consuming another activation attempt. Only
  then is the identity marked `succeeded`. Closure restore, ordinary pre/post
  hooks, profile selection, activation, health checks, and rollback are all
  skipped. This recovery-only path remains available when the transaction
  retry budget is exhausted, but only after an authenticated, lock-held check
  proves that the selected generation exactly equals the desired generation.
  The apply engine repeats that equality check at the final boundary before
  restore and ordinary lifecycle/activation work, so a concurrent profile
  change cannot turn the recovery exception into another transaction. Exact
  replay then uses the ordinary byte-identical convergence shortcut.
- Wrong target, invalid manifest signature, invalid durable state, ambiguous
  source sequence, conflicting durable sequence identity, and exhausted retry
  budget are explicit non-retryable states.
- Already converged deployments short-circuit without another apply attempt.
- NixOS: a switch that failed after activation had already selected the
  desired generation is not "already current". See
  [Incomplete NixOS Switches](#incomplete-nixos-switches).

## Platform Activation And Lifecycle Hooks

`mcl-devops deploy-apply` and `mcl-devops deploy-agent` default to
`--activation-mode nixos`. That mode retains the existing detached
`systemd-run` invocation of `switch-to-configuration`; existing callers do not
need new arguments.

`--activation-mode nix-darwin` uses the native nix-darwin transaction:

1. After authenticating and durably accepting the monotonic manifest identity,
   resolve the generation currently selected by `--system-profile` (default
   `/nix/var/nix/profiles/system`).
2. If it already equals the desired generation, invoke only the configured
   recovery probe and require it to certify clean or recovered lifecycle state.
   Lifecycle-enabled callers that omit this hook fail closed. A successful
   probe marks the new identity converged without restore, ordinary pre/post
   hooks, profile mutation, activation, health checks, or rollback.
3. Otherwise, restore the desired closure and atomically select it with
   `nix-env --profile ... --set`. The restore is
   `nix-store --realise <path> --add-root <state-dir>/gcroots/<target>`, never
   a bare `nix copy`: substitution holds every closure path as a temporary GC
   root, including those already present, and the indirect root keeps the
   closure live until activation has written the profile. It is removed when
   the transaction ends. A bare `nix copy` skips the paths already present
   without rooting them, so a concurrent GC could delete one before its
   referrers were registered; m3 runs below `min-free` and collects during
   almost every store addition, and failed with `path '...' is not valid`
   (2026-10-30). `checks.<system>.deployment-restore-gc-race` reproduces it.
   **Requirement (operator decision, 2026-11-08): the agent passes the root
   netrc to its own restore.** When `--netrc-file <path>` (or
   `MCL_DEPLOY_NETRC_FILE`) names a file that exists, the restore command gains
   `--option netrc-file <path>`, and only the restore does. On nix-darwin hosts
   `services.mcl-deploy-agent.netrcFile` sets it; infra points it at
   `/etc/nix/netrc`, the root-only (0600) file that
   `services/attic-substituter` renders. There is no built-in default, so
   NixOS hosts and m3 build the same command as before. Reason: Determinate Nix
   ships `/etc/nix/nix.conf` with `!include nix.custom.conf` followed by its own
   `netrc-file = /nix/var/determinate/netrc`, which overrides the
   `netrc-file` infra writes into `nix.custom.conf`; the daemon then presents no
   credential and every restore fails with `HTTP error 401` on the private cache
   (m1, 2026-11-07, deployment `gh-42378786421-e714a5f-m1`). Rejected
   alternatives: Determinate's `authentication.additionalNetrcSources`, which
   merges the token into Determinate's world-readable (0644) netrc where
   sandboxed CI jobs could read it, and whose daemon refuses to start while a
   listed file is missing; and reinstalling m1 with stock Nix. A missing file
   adds nothing to the command line, so the failure stays the substituter's own
   401 rather than a new error class.
4. Execute the desired generation's `activate` directly, without
   `systemd-run`.
5. If activation fails, atomically restore the previous profile and execute
   the previous generation's `activate` before reporting failure. Automatic
   health-check rollback uses the same pair of operations. One activation
   failure is classified on its own; see
   [Full Disk Access Refusals](#full-disk-access-refusals-nix-darwin).

This ordering was hardened after an m3 incident where a newly published
revision and sequence retained the exact current system store path. Entering
the pre-switch hook for that non-transaction stopped CI resources even though
there was no generation to activate. The equality decision therefore remains
before closure restore and the pre-switch hook, while signature validation and
durable high-water acceptance remain before the equality decision.

A second m3 incident exposed the inverse edge: activation had selected the
desired generation, but post-switch CI restoration failed and retained its
authenticated recovery journal. An identical retry therefore observed the
desired path as current even though host lifecycle state was not clean. The
generic engine cannot infer a host's recovery format, so
`--already-current-recovery-hook` is a separate executable contract called only
on equality, with `DESIRED_GENERATION CURRENT_GENERATION`. It must validate or
complete retained state without beginning a new deployment transaction. It is
not the pre-switch hook: invoking normal preparation on a clean equality would
recreate the first incident.

This repository provides the engine and nix-darwin option, not m3's
host-specific recovery implementation. The infra consumer must provide a
dedicated `m3-phase deploy-recover` executable (or an equivalent recovery-only
command) and set `alreadyCurrentRecoveryHook` to it before enabling m3's
lifecycle hooks; the module assertion deliberately rejects that configuration
when the recovery hook is missing.

The optional lifecycle hooks are executable paths, not shell fragments. The
agent invokes them with separate arguments so generation values cannot be
reinterpreted as shell syntax:

```text
PRE_SWITCH_HOOK  DESIRED_GENERATION PREVIOUS_GENERATION
POST_SWITCH_HOOK DESIRED_GENERATION PREVIOUS_GENERATION OUTCOME
ALREADY_CURRENT_RECOVERY_HOOK DESIRED_GENERATION CURRENT_GENERATION
```

The pre-switch hook runs after closure restoration and generation discovery,
but before any profile or system switch. Exit 75 means “not ready yet” and is
the only deferred result. Once readiness succeeds, the post-switch hook runs
after success, activation failure, health-check failure, and rollback. Its
`OUTCOME` is one of `succeeded`, `switch-failed`, `healthcheck-failed`, or
`rolled-back`. A failed post-switch hook prevents a successful deployment from
being marked converged.

Lifecycle events remain within the checked-in deployment event schema: hook
execution uses the existing `switch` phase and distinguishes `pre-switch` from
`post-switch` with `metadata.lifecycleStage`. Readiness deferral uses command
status `skipped`, exit code 75, error code `deployment_deferred`, and
`error.retryable = true`; it does not introduce a new phase or status value.
Both the hook's `switch` event and the terminal `complete` event record the
hook's stderr summary in `error.details.stderrSummary`, so the outcome itself
names the readiness condition that failed. The durable deployment state
message carries the same reason. A readiness hook should therefore print one
specific reason line on stderr when it defers.
Darwin activation events report target kind `darwin`.

Both hooks accept a timeout (`--pre-switch-hook-timeout-seconds`,
`--post-switch-hook-timeout-seconds`; 0, the CLI default, means none). The hook
then runs under coreutils `timeout`, which terminates its whole process group
and kills it 30 seconds later if it is still alive; a timed-out hook is a
failed hook with error code `pre_switch_hook_timeout` /
`post_switch_hook_timeout`. `--pre-switch-hook-failure abort|continue` decides
what a failed or timed-out pre-switch hook does: `abort` (the default) fails the
apply before any switch, retryable and counted against `maxAttempts`;
`continue` records the failed hook event with `metadata.continuedAfterFailure`
and switches anyway. Exit 75 always defers, whatever the policy.

### Full Disk Access Refusals (nix-darwin)

**Requirement.** A nix-darwin activation refused for want of Full Disk Access
is rolled back like any failed activation. When the rollback is verified, it
is reported as that condition and not retried while the desired generation is
unchanged. Nothing runs before or besides the normal transaction to detect
it: there is no pre-check of a generation.

There is no pre-check because nix-darwin offers no side-effect-free one.
Its `activate` starts with `#!/usr/bin/env -i <shell>`, so the caller's
environment never reaches it, and the `checkActivation` early exit in
`modules/system/checks.nix` never fires. `checkActivation=1 <gen>/activate`
(and upstream `darwin-rebuild check`, which does the same) is a full
activation. Even invoked so that the variable does arrive, `activate` runs
the generation's `preActivation` as root before `system.checks`.

The condition is nix-darwin's users module refusing to create or delete an
account. The write it probes is guarded by TCC (Full Disk Access) even for
root, and outside an `Aqua` session it aborts the activation in
`system.checks`, before any later activation step. A launchd daemon is never
an `Aqua` session, so retrying cannot succeed until the cause is fixed at the
host.

**What qualifies.** Only nix-darwin's exact message, once colour codes are
stripped (nix-darwin `modules/users/default.nix`, `ensurePerms`):

- a line that is exactly `error: users cannot be <create|delete> over SSH
without Full Disk Access, aborting activation`;
- one `The user <name> could not be <create|delete> as ...` line per account.

Anything else, a lookalike included, is an ordinary activation failure:
retryable, and an attempt is spent, exactly as before.

**When it is classified.** The failed activation's stderr carries that
message, AND the rollback is verified:

- `nix-env --profile ... --set <previous>` and the previous generation's
  `activate` both succeed;
- the profile reads back as the previous generation;
- `--current-system-link` (default `/run/current-system`) resolves to it;
- the post-switch hook succeeds.

A failed or unverifiable rollback is never classified. It keeps the ordinary
path: the `rollback_failed` event, the retry, and the alerts on a failed
deployment. Nothing is recorded that would suppress a retry.

**What is reported.**

- The `complete` event: error code `needs_full_disk_access`,
  `retryable = false`, and `metadata.reason`
  `needs-full-disk-access:<accounts, sorted, comma-separated>`.
- `deploy-apply` exits 78.
- `deploy-agent` reports `currentState` `non-retryable` with the same error
  code, and does not spend an attempt. It records the generation in
  `<state-dir>/<target>.full-disk-access-refused.json`. Only the agent's root
  context writes the state directory.

**The back-off.** While the desired generation is the recorded one, later
polls report the same status and run NOTHING: no restore, no hook, no profile
write, no activation. It ends when one of these happens:

- the desired generation changes;
- the host already runs it (for example, after an operator's switch at the
  Mac);
- an operator clears the record after fixing the cause, with
  `mcl-devops deploy-agent --target <target> --clear-full-disk-access-refusal`
  (`--state-dir` if not the default). It takes the target's state lock,
  removes the record, prints what it removed, and the next poll deploys
  again.

A manual `deploy-apply` never reads the record.

**Cost.** One activation and rollback per desired generation while the cause
remains, instead of one per poll.

**`preActivation` must be safe to run for a generation that is then rolled
back.** Every real activation, including one that is refused and rolled back,
runs the desired generation's `preActivation` as root before `system.checks`.
Code in `preActivation` must therefore be idempotent, and must leave the host
correct for the previous generation. Things that may run first, then be
undone by the previous generation's activation, include:

- creating directories;
- refreshing a credential file both generations read.

Moving or rewriting state that only the new generation understands is not
safe there. It belongs in a later activation script, after `system.checks`.

Reason: on two hosts, nix-darwin refused every activation that had to create
a new service account, because the agent runs without Full Disk Access. The
agent switched, failed, rolled back and tried again every poll for about two
weeks. That left hundreds of generations, a CI cordon per attempt on one
host, and only "Deployment did not converge" as the reported cause. How such
accounts should be created is a separate host decision. This only makes the
refusal named, bounded and quiet.

## Incomplete NixOS Switches

`switch-to-configuration` selects the new generation (`/run/current-system`)
during activation, before it reloads systemd and restarts units. When it fails
after that point the host is half-applied: the new system is current, but
changed services still run the old code and new units have not started.
(macbook-2012, 2026-11-21: a 54-minute activation script, then `systemd daemon
reload failed, timeout after 180s`. The retry two seconds later reported
`Desired system generation was already current.` and would never have finished
the switch; a manual `switch-to-configuration switch` did.)

The engine therefore records every NixOS switch as started before it runs it,
in `<state-dir>/switch-incomplete/<target>.json` (desired and previous
generation, deployment, boot id, failure count, last failure time), and
removes the record only when `switch-to-configuration` exits 0. The detached
`systemd-run` unit removes it itself after a successful switch, so a switch that
restarts the agent unit before the agent can record the outcome still confirms
its completion. A failed switch that the inhibitor check refused before
activation (`reboot-required`) removes it too.

When a later run finds the desired generation current and the record names
that generation, it does not take the already-current shortcut. It emits a
failed `switch` event with error code `switch_incomplete`, then runs a full
transaction for the same generation: restore (a no-op for a present closure),
the pre-switch hook (with `DESIRED == PREVIOUS`), `switch-to-configuration`,
health checks and the post-switch hook. Each such retry consumes one of
`maxAttempts`. Retries back off exponentially from
`--incomplete-switch-backoff-seconds` (default 300; doubled per failure, capped
at four hours; 0 disables): a run inside the window records `deferred` with
`switch_incomplete_backoff` without consuming an attempt. Once the budget is
exhausted the agent stops switching, but every later run still emits the failed
`switch_incomplete` event and a failed `complete` event and records
`non-retryable` / `switch_incomplete_retry_budget_exhausted`, so
`mcl_deployment_phase_failures_total{error_code="switch_incomplete"}` keeps
rising until an operator completes the switch.

A record from an earlier boot is discarded: booting a generation starts all of
its units, so a reboot completes whatever the interrupted switch left undone.
An unreadable record matches any generation (it fails towards re-switching).
The record is written before the switch rather than after a failure, so it also
covers an agent killed by the unit's `TimeoutStartSec` mid-switch. Detecting a
half-applied host without the record (for example from `systemctl list-jobs`
or unit-file timestamps) was rejected: no such signal reliably distinguishes
"switch interrupted" from "switch finished, some unit later failed".

## NixOS Module

The generic module is `flake.modules.nixos.deployment-pull-agent` and exposes
`services.mcl-deploy-agent`.

Example:

```nix
{
  imports = [ inputs.nixos-modules.modules.nixos.deployment-pull-agent ];

  services.mcl-deploy-agent = {
    enable = true;
    targetName = config.networking.hostName;
    manifestPublicKeys = [ "ssh-ed25519 ..." ];
    manifestSources = [ "https://example.invalid/deployments/${config.networking.hostName}/latest.json" ];
    interval = "15min";
    jitter = "5min";
    maxAttempts = 3;

    # Optional: run before switch-to-configuration while the old generation
    # still serves, e.g. an online database backup.
    preSwitchHook = pkgs.writeShellScript "pre-switch" "...";
    preSwitchHookTimeoutSeconds = 1200; # inside the unit's TimeoutStartSec
    preSwitchHookFailurePolicy = "abort"; # or "continue"
    alreadyCurrentRecoveryHook = "${pkgs.coreutils}/bin/true";
  };
}
```

`preSwitchHook` runs as root after the desired closure is restored and before
`switch-to-configuration`, with `DESIRED CURRENT` system paths as arguments.
`postSwitchHook` and `alreadyCurrentRecoveryHook` follow the contracts in
[Platform Activation And Lifecycle Hooks](#platform-activation-and-lifecycle-hooks);
as on nix-darwin, a module assertion requires `alreadyCurrentRecoveryHook`
whenever a lifecycle hook is set (a no-op is fine for a hook that retains no
state). Keep hook work out of activation scripts: those run inside the switch,
where a long one delays every later phase and a failure half-applies the host.

Production integrations should wire private source URLs, trust material, target
selection, and any approval policy in the infrastructure repository. The
generic module should remain opt-in.

## nix-darwin Module

The opt-in Darwin module is
`flake.modules.darwin.deployment-pull-agent`. It uses the same
`services.mcl-deploy-agent` target, manifest trust, source, state, event,
timeout, and retry options where their platform semantics match. Darwin uses
`intervalSeconds` for launchd's integer `StartInterval`, and adds
`systemProfile`, `preSwitchHook`, `postSwitchHook`, `standardOutLog`, and
`standardErrorLog`. An optional `runtimePrerequisite` executable runs before
each poll and fails closed before manifest retrieval or closure restoration;
infrastructure integrations can use it to require runtime-only credentials
without embedding those credentials in the Nix store.

The module installs a root LaunchDaemon with `RunAtLoad` and periodic polling.
Its plist executes a small immutable Nix-store launcher whose derivation is
independent of the configured agent package and host arguments. On a true first
enable, nix-darwin may load the job before advancing `/run/current-system`; the
launcher waits up to 120 seconds for
`/run/current-system/sw/bin/mcl-deploy-agent`, reports a diagnostic, and exits
75 if that bounded activation window expires. Once available, that stable
wrapper resolves the current generation's `mcl-devops`, trust file, and lifecycle
hooks. Agent-package changes therefore leave the plist and launcher identical,
so an agent can activate its own replacement without launchd unloading it.

Every invocation takes a non-blocking `flock` supplied by the wrapper's Darwin
runtime closure and applies umask `0027`. Darwin uses canonical
`/private/var/lib/mcl/deployments`, `/private/var/log/mcl/deployments`, and a
nested `/private/var/run/mcl/deployments/<target>.lock` by default; spelling
these paths through `/var` would traverse macOS's `/var` symlink and is rejected.
Launchd stdout and stderr use durable files beside the event log.

The pre-activation fragment invokes a dedicated path-preparation executable
before launchd loads the daemon. It rejects non-normalized or non-dedicated
configuration, refuses every symlink component and linked/non-regular log,
never chmods or chowns `/private/var`, `/private/var/{lib,log,run}`, or another
shared root, and post-verifies exact root:wheel ownership with 0750 directories
and 0640 logs. Preparation is transactional: after validating the complete
existing set, it records each pre-existing inode's identity and original mode
and separately records every inode it creates. A later create, ownership,
revalidation, or chmod failure restores original modes and removes only
identity-stable invocation-created objects, child-first. A replaced, linked,
remoded, or otherwise raced object is preserved and makes rollback explicitly
incomplete and nonzero. Production roots and UID/GID are fixed by module
assertions; deterministic failure seams are selected only while evaluating the
module's test configuration and their variable names are absent from production
scripts. No `sudo` or passwordless privilege rule is involved: launchd runs the
system daemon directly as `root:wheel`.

Example:

```nix
{
  imports = [ inputs.nixos-modules.modules.darwin.deployment-pull-agent ];

  services.mcl-deploy-agent = {
    enable = true;
    targetName = config.networking.hostName;
    manifestPublicKeys = [ "ssh-ed25519 ..." ];
    manifestSources = [ "https://example.invalid/deployments/m3/latest.json" ];
    intervalSeconds = 15 * 60;
    maxAttempts = 3;
    preSwitchHook = pkgs.writeShellScript "deployment-ready" ''
      # Exit 75 to defer without spending an attempt.
    '';
    postSwitchHook = pkgs.writeShellScript "deployment-cleanup" ''
      # Receives DESIRED PREVIOUS OUTCOME.
    '';
  };
}
```

Like the NixOS module, importing the Darwin module does not enable it.

## Verification

Current automated coverage:

- Focused D unit tests for latest-only selection, wrong-target rejection,
  retry budget behavior, authenticated durable high-water validation, and
  dry-run isolation from every activation lifecycle surface.
- Static NixOS module rendering check for service, timer, source, lock,
  pre-execution lock migration, and retry options.
- NixOS VM test proving the agent applies only the latest signed manifest for
  its own host.
- NixOS VM test proving wrong-target and invalid-signature manifests are
  rejected without restore or switch.
- NixOS VM test proving the service-held lock rejects a concurrent contender
  and releases after the service exits.
- NixOS VM test proving absent and legitimate legacy lock directories become
  exact `root:root` `0700` before `mcl-devops`, while symlink, non-directory,
  hardlinked, wrong-owner, and wrong-group objects fail closed without mutation
  or deployment.
- Darwin activation integration populates every restore, generation, lifecycle
  hook, profile/activation, health, and rollback surface with fatal markers and
  proves `deploy-apply --dry-run` reaches none of them; the equivalent non-dry
  override configuration fails before creating state or events.
- Darwin module contract checks for its root LaunchDaemon, immutable bounded
  launcher, delayed first-enable entrypoint availability and timeout, stable
  self-update semantics,
  polling interval, canonical dedicated paths, root:wheel preparation commands,
  transactional late-failure rollback, exact original-mode restoration,
  invocation-created cleanup, rollback-time race preservation, mode repair,
  wrong-owner rejection, symlink refusal, shared-root invariance, real
  activation arguments, and retry bound.
- Darwin public-entrypoint integration coverage for a trusted activation,
  unavailable desired state, wrong-target and invalid-signature rejection,
  parse/type/shape/target/signature durable-state corruption, recovery of a
  later authentic deployment, a higher revision/sequence that is already the
  selected profile, injected recovery-only failure without false convergence,
  successful retained-state recovery, a separate clean-state probe, zero
  restore/ordinary-hook/profile/activation/health mutations and zero new
  attempts, exact replay, JSON-schema-valid events, and non-destructive lock
  contention.

## Consumer Integration Boundary

Before enabling a new production target, the consumer must test the complete
publisher/cache/target topology, including an unreachable target, reconnection,
latest-only selection, activation failure and rollback. Sensitive-target
approval belongs at manifest publication; the generic target agent cannot
infer organizational policy. A consumer must also provide monitoring for both
the agent's durable desired/actual state and its structured event log—a healthy
binary-cache request is not proof that the target activated the closure.
