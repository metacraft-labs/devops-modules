# `services.gosti-serve` — declarative `gosti serve` deployment

> **Names.** The option path is `services.gosti-serve`, the default package is
> `packages.gosti` (`bin/gosti`), and the units are `gosti-serve.service`,
> `gosti-serve-healthcheck.*` and `gosti-serve-inventory.*`, run as the
> `gosti-serve` user and group from `/var/lib/gosti-serve`. On darwin the
> launchd jobs are `launchd.daemons.gosti-serve*` with label
> `org.metacraft-labs.gosti-serve` and state in `/private/var/lib/gosti-serve`.
> Units export `GOSTI_EPHEMERAL_LABEL_DIR`.
>
> **State migration.** `gosti-serve-migrate-state.service` (darwin: the
> activation script) moves each `services.gosti-serve.stateMigrations` entry
> before any serve unit starts. The defaults cover the module's own
> directories under their names before the product rename; append any
> consumer-owned directory, such as a libvirt image pool. The serve units
> require the migration, so a host whose old state could not be moved does not
> start the daemon on an empty state dir (which would mint a new enrollment
> keyId).
> Gates: `t_gosti_serve_identity`, `t_gosti_serve_migrate_state`.

Campaign: _CI Runner Fleet — gosti Remoting, Central GARM, Capability
Pools_ · milestone **RA2** (Linux/incus serve deployment).

`services.gosti-serve` runs the RA1 [`gosti
serve`](https://github.com/metacraft-labs/gosti/blob/agents/docs/contributors/serve.md)
remoting daemon as a hardened systemd service. It is the **uniform network
access point** that lets ONE central GARM's incus providers drive every Linux
host's containers remotely (campaign Phase B) — replacing the per-host GARM and
the `eph-linux-x64` capacity band-aid.

This is the GENERAL, company-agnostic machinery: it bakes in no host list, IPs,
or credentials. The concrete Metacraft instantiation (which hosts, which overlay
IPs, the agenix token ciphertext) lives in the private `infra` repo and only
consumes these options.

## What it provides

- A `gosti-serve.service` systemd unit running `gosti serve` as a
  dedicated system user (`gosti-serve`), in the `incus-admin` group so it
  can reach the incus socket, under the same hardening profile as the
  `services.garm` incus-strict posture (`ProtectSystem=strict`,
  `NoNewPrivileges`, empty capability bounding set, a `@system-service` syscall
  filter, `AF_INET`/`AF_INET6`/`AF_UNIX` only, …).
- The bearer token delivered out of the world-readable Nix store via systemd
  `LoadCredential` (`--auth-token-file %d/token`), sourced from an
  agenix-decrypted file.
- **Overlay-only reachability, enforced two ways at once:**
  1. the listener binds a single overlay (NetBird) address — never `0.0.0.0`
     (an assertion rejects the wildcard); and
  2. the port is opened on the overlay interface's firewall zone ONLY
     (`networking.firewall.interfaces.<iface>`), never the global firewall.
- Idle-cheap / scale-to-zero-friendly: one acceptor thread plus a small bounded
  pool of request handlers, all parked in a blocking wait when idle — an idle
  daemon costs ~nothing.
- **A listener health watchdog (MA12), enabled by default.** A periodic probe
  restarts the daemon when it stops ANSWERING, which is a state nothing else on
  either platform can observe: the process is alive, every thread is present,
  the port is `LISTEN`ing, and `systemctl is-active` reports no problem. That
  is exactly how the daemon went silently deaf twice in production
  (high-mem-server, gpu-server-001), once for nineteen hours, with `ss -lnt`
  showing a full accept backlog (`Recv-Q 4097` against `Send-Q 4096`) and
  callers timing out rather than being refused.

  On Linux it is a `systemd.timer` + oneshot that `systemctl restart`s the
  unit; on darwin a launchd `StartInterval` job that `launchctl kickstart -k`s
  it, because launchd's `KeepAlive` reacts only to the process EXITING and has
  no `WatchdogSec` equivalent. Both restart only after
  `healthcheck.failureThreshold` CONSECUTIVE failures and never more often than
  `healthcheck.minRestartInterval`, so a busy daemon is never restarted and a
  systemically wedged one is never restart-stormed.

  The probe is an UNAUTHENTICATED `GET /v1/info`, whose healthy answer is
  `401` — producing it still requires accept → dispatch → read → respond, but
  costs the daemon nothing, and needs no bearer token in a root-run unit. A
  `503` (every handler busy) and a timeout both count as failures. Probing the
  endpoint AUTHENTICATED would be the wrong instrument: it sweeps every
  registered hypervisor backend synchronously — measured 2026-09-18 at 16.7 s
  authenticated versus 5 ms unauthenticated.

- **Surviving a dependency blip.** The daemon needs incus only per request (it
  shells out to the CLI), so it depends on `incus.service` with `Wants=`, not
  `Requires=`. A failed incus start therefore can't fail the serve start job
  ("Dependency failed"), and an incus restart doesn't stop the daemon. The unit
  restarts on failure with no start limit (`StartLimitIntervalSec=0`,
  `RestartSec=5`). The GARM incus convergence oneshots
  (`garm-incus-storage-network`, `garm-incus-image-import`) do the same: they
  `Want` incus and retry every 10 s until it is back.

  The watchdog is the second layer. When the listener does not answer and the
  unit is inactive, the watchdog starts the unit if its latest start failed on
  a dependency. It does NOT rely on `Result=dependency`, which systemd doesn't
  record for a failed start job: the Result field keeps its previous value. It
  checks the unit's journal for a `Dependency failed for` line since the unit
  last went inactive. A deliberate `systemctl stop` is still left alone. The
  watchdog's state-file writes are best-effort, so a write failure is logged
  and can't abort the run.

  Incidents behind this: gpu-server-002 (serve down 17 h after incus
  core-dumped and restarted) and gpu-server-001 on 2026-10-14 (a deploy stopped
  serve at 21:04, the restart at 21:14 hit a 3 s incus blip, and serve stayed
  down until restarted by hand at 01:41). Gate:
  `t_gosti_serve_survives_incus_blip`.

- **Ownership records for kept GARM instances.** The remote GARM provider
  records which pool owns each instance it creates (`gosti
ephemeral-label`) and lists a pool's instances with `ephemeral-list --label
garm-pool=<id>`. The records live in `GOSTI_EPHEMERAL_LABEL_DIR`, which the
  unit sets to `/var/lib/gosti-serve/ephemeral-labels` (inside its
  StateDirectory, the only writable state under `ProtectSystem=strict`; the
  darwin module uses `<stateDir>/ephemeral-labels`). A pool must see only its
  own instances: GARM's scale-set reconciler deletes any listed instance it has
  no record of.
- **An opt-in kept-instance inventory exporter** (`inventoryExporter.enable`,
  `inventoryExporter.backends = [ "incus" ]` / `[ "libvirt" ]`). A timer runs
  `ephemeral-list` as the serve user and writes node-exporter textfile metrics
  `gosti_ephemeral_instances{backend,state,attributed}` and
  `gosti_ephemeral_list_success{backend}`. The snapshot is rendered into the
  serve user's own `0750` state directory and installed into
  `inventoryExporter.textfileDir` (default
  `/var/lib/prometheus-node-exporter/textfile`, which must match node-exporter's
  `--collector.textfile.directory`) by a privileged `ExecStartPost`, so that
  directory stays `root:root 0755`. The host is the only party that can
  see an orphan — an instance GARM has forgotten is absent from GARM — so the
  `garm-fleet-alerts` library alerts from these on sustained STOPPED instances
  (`GostiEphemeralStoppedOrphans`), runner-named instances no pool owns
  (`GostiEphemeralUnattributedInstances`) and a host that cannot enumerate
  (`GostiEphemeralInventoryFailing`).

The daemon's single `gosti` binary already contains `serve`; the module
defaults `package` to this flake's vendored `gosti` package
(`packages/gosti`).

## Minimal use

```nix
{ config, ... }:
{
  imports = [ inputs.nixos-modules.modules.nixos.gosti-serve ];

  services.gosti-serve = {
    enable = true;
    listenAddress = "100.83.180.254";                        # this host's overlay IP
    authTokenFile = config.age.secrets."gosti-serve/token".path;
    backend = "incus";
    # overlayInterface defaults to "nb-default"; extraPackages/extraGroups
    # default to the incus package + incus-admin when incus is enabled.
  };
}
```

The host also needs a converged incus (bridge, storage pool, default profile,
the runner base image) — use `services.garm-incus-runner-host` for that.

## Minting the bearer token (agenix)

The token is a per-host agenix secret (same $TOKEN the central GARM's per-host
provider config uses). On the Metacraft hosts the declaration is
`mcl.secrets.services.gosti-serve.secrets.token`, whose ciphertext path
auto-derives to `machines/server/<host>/secrets/gosti-serve/token.age`:

```sh
nix eval --json --apply 'c: c.mcl.secrets.services.gosti-serve.recipients' \
  ".#nixosConfigurations.<host>.config" | jq -r '.[]' > recipients.txt
printf '%s' "$TOKEN" | age -R recipients.txt \
  -o machines/server/<host>/secrets/gosti-serve/token.age
```

Recipients are the host key plus the `devops` group (`mcl.secrets.extraKeys`),
so the ciphertext must be minted once per host.

## Named callers

The single bearer token above gives every client the same routes. A gosti whose
`serve` has `--caller` (gosti docs/contributors/serve.md, "Callers and scopes")
accepts one token per client instead, each with a scope and a name that every
access-log line carries:

| Scope      | Routes                                                                  |
| ---------- | ----------------------------------------------------------------------- |
| `info`     | `GET /v1/info`                                                          |
| `manifest` | + `GET /v1/manifest`                                                    |
| `provider` | + `POST /v1/exec`, limited to the argv shapes garm-provider-gosti sends |
| `operator` | + `POST /v1/exec` under the full policy, + `POST /v1/shutdown`          |

```nix
services.gosti-serve = {
  callers.garm-central = {
    scope = "provider";
    tokenFile = config.age.secrets."gosti-serve/caller-garm-central".path;
  };
  # During a migration only: keep the old token working beside the callers.
  authTokenFile = config.age.secrets."gosti-serve/token".path;
  legacyToken = "on";
};
```

Each caller's token reaches the unit as its own `LoadCredential`
(`caller-<name>`); on darwin the daemon reads `tokenFile` directly.
`legacyToken` is `auto` by default: gosti then accepts the legacy token only
while no caller is configured, so setting `callers` without
`legacyToken = "on"` cuts every client still using the old token (the module
warns). `legacyTokenScope` narrows the legacy token during the migration.

A `tokenFile` must be a file outside the Nix store (a decrypted agenix
secret), given as a string: a Nix path or a store path is refused at
evaluation, because the token would sit in the world-readable store. The
same for `authTokenFile` is a warning, so configurations that evaluate
today keep evaluating.

With none of these options set the unit is unchanged, and a gosti without
`--caller` keeps working. Setting any of them needs a gosti that has the
flags.

Migration: (1) roll out a gosti with `--caller` to every host; (2) mint caller
tokens and set `callers` with `legacyToken = "on"`; (3) move each client to its
caller token and confirm the daemon logs no `caller=legacy` requests; (4) drop
`authTokenFile` (or set `legacyToken = "off"`) and retire the old token.

The provider's side is pinned by `remote_serve_scope_test.go` in
`packages/garm-provider-gosti`: every argv it forwards must stay inside the
`provider` scope. A change there that needs a new flag goes to gosti's provider
scope first and reaches every host before the provider sends it.

`checks/gosti-serve-callers.nix` (**`t_gosti_serve_callers`**) pins the
rendering by pure evaluation, on both platforms.

## Gate

`checks/gosti-serve-linux-deploy.nix` builds the nixosTest
**`t_gosti_serve_linux_deploy`**: it boots a host with the module + in-guest
incus and a second controller node, then proves the deployment end to end — a
remote controller drives a real ephemeral incus container roundtrip
(launch → probe → destroy, no residue) over the authenticated endpoint; a
wrong/missing token is rejected; and the port is bound to the overlay address
only and is unreachable on the host's second (non-overlay) network.

```sh
nix build .#checks.x86_64-linux.t_gosti_serve_linux_deploy   # no infra repo needed
```
