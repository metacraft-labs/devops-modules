{ lib, inputs, ... }:
{
  perSystem =
    {
      inputs',
      self',
      pkgs,
      ...
    }:
    let
      inherit (lib) optionalAttrs versionAtLeast;
      inherit (pkgs.stdenv.hostPlatform) system isLinux;
    in
    let
      nix = pkgs.nix-eval-jobs.passthru.nix;
      overrideNix = pkg: pkg.override { inherit nix; };
    in
    rec {
      legacyPackages = {
        inputs = {
          nixpkgs = rec {
            inherit (pkgs) nix-eval-jobs;
            # NOTE: Do not override `nix` here — hercules-ci-cnix-store (a
            # transitive dep) is compiled against nixpkgs' default Nix and the
            # C++ ABI breaks when a different version is spliced in.
            cachix = pkgs.haskell.lib.justStaticExecutables pkgs.haskellPackages.cachix;
            inherit nix;
            nixos-rebuild-ng = overrideNix pkgs.nixos-rebuild-ng;
            nix-fast-build = pkgs.nix-fast-build.override { inherit nix-eval-jobs; };
          };
          agenix = inputs'.agenix.packages;
          devenv = inputs'.devenv.packages;
          disko = inputs'.disko.packages // {
            default = overrideNix inputs'.disko.packages.default;
          };
          dlang-nix = inputs'.dlang-nix.packages;
          ethereum-nix = inputs'.ethereum-nix.packages;
          fenix = inputs'.fenix.packages;
          git-hooks-nix = inputs'.git-hooks-nix.packages;
          microvm = inputs'.microvm.packages;
          nix-fast-build = inputs'.nix-fast-build.packages;
          nixos-anywhere = inputs'.nixos-anywhere.packages // {
            default = overrideNix inputs'.nixos-anywhere.packages.default;
          };
          terranix = inputs'.terranix.packages;
          treefmt-nix = inputs'.treefmt-nix.packages;
        };

        rustToolchain =
          with inputs'.fenix.packages;
          with latest;
          combine [
            cargo
            clippy
            rust-analyzer
            rust-src
            rustc
            rustfmt
            targets.wasm32-wasi.latest.rust-std
          ];
      };

      packages = {
        attic-migrate-flake = pkgs.writeShellApplication {
          name = "attic-migrate-flake";
          runtimeInputs = [ pkgs.python3 ];
          text = ''
            exec python3 ${../scripts/attic-migrate-flake} "$@"
          '';
        };
        cachix-deploy-metrics = pkgs.callPackage ./cachix-deploy-metrics { };
        # Cross-repo sealer for the fleet-alerting receiver secrets (ntfy topic +
        # token, Healthchecks ping URL). Shared by every Metacraft infra repo per
        # policies/alerting-methodology.md. Operates on the consumer repo's flake.
        seal-alerting-secrets = pkgs.writeShellApplication {
          name = "seal-alerting-secrets";
          runtimeInputs = [
            pkgs.age
            pkgs.jq
            pkgs.nix
          ];
          text = ''
            exec bash ${../scripts/seal-alerting-secrets.sh} "$@"
          '';
        };
        # Google Workspace Admin API access through a service account with
        # domain-wide delegation: project, APIs, service account, sealed key and
        # verification in one tool (docs/Google-Workspace-Admin-API-Access.md).
        google-workspace-dwd = pkgs.writeShellApplication {
          name = "google-workspace-dwd";
          runtimeInputs = [
            pkgs.age
            pkgs.coreutils
            pkgs.gawk
            pkgs.gnugrep
            pkgs.google-cloud-sdk
            pkgs.jq
            (pkgs.python3.withPackages (p: [
              p.google-auth
              p.requests
            ]))
          ];
          text = ''
            exec bash ${../scripts/google-workspace-dwd.sh} "$@"
          '';
        };
        # Google Workspace DKIM: validate the key the Admin console generates,
        # publish it through the consumer's Terraform data + PR, wait for DNS
        # (docs/Google-Workspace-DKIM.md). The data side is
        # terraform/cloudflare/mail-auth.nix.
        google-workspace-dkim = pkgs.writeShellApplication {
          name = "google-workspace-dkim";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.dnsutils
            pkgs.gawk
            pkgs.gh
            pkgs.git
            pkgs.gnugrep
            pkgs.gnused
            pkgs.jq
            pkgs.openssl
          ]
          ++ lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.xdg-utils;
          text = ''
            export GOOGLE_WORKSPACE_TOOLS_LIB=${../scripts/lib}
            exec ${pkgs.runtimeShell} ${../scripts/google-workspace-dkim.sh} "$@"
          '';
        };
        # Google Workspace domains: add a domain as a secondary domain or a
        # domain alias, verify it through DNS and switch its MX/SPF/DMARC/TLS-RPT,
        # each DNS change through the consumer's Terraform data + PR; the users'
        # addresses and send-as; the DMARC report group; the delegation scopes;
        # the registrar debris a transferred-in zone carries
        # (docs/Onboard-A-Domain.md, docs/Google-Workspace-Domains.md).
        google-workspace-domains = pkgs.writeShellApplication {
          name = "google-workspace-domains";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.curl
            pkgs.dnsutils
            pkgs.gawk
            pkgs.gh
            pkgs.git
            pkgs.gnugrep
            pkgs.gnused
            pkgs.jq
          ];
          text = ''
            export GOOGLE_WORKSPACE_TOOLS_LIB=${../scripts/lib}
            export GOOGLE_WORKSPACE_DOMAINS_API="${
              pkgs.python3.withPackages (p: [
                p.google-auth
                p.requests
              ])
            }/bin/python3 ${../scripts/google-workspace-domains-api.py}"
            exec ${pkgs.runtimeShell} ${../scripts/google-workspace-domains.sh} "$@"
          '';
        };
        # The setup over the two tools above, in two phases: an interactive one
        # that collects every console value and decision and opens one batch
        # PR, and a background one that lands it, waits for DNS, has Google
        # verify and opens the next batch (docs/Google-Workspace-Domains.md).
        # gcloud enables a disabled Google API when a step finds one.
        google-workspace-setup = pkgs.writeShellApplication {
          name = "google-workspace-setup";
          runtimeInputs = [
            self'.packages.google-workspace-domains
            self'.packages.google-workspace-dkim
            pkgs.google-cloud-sdk
            pkgs.coreutils
            pkgs.dnsutils
            pkgs.gawk
            pkgs.gh
            pkgs.git
            pkgs.gnugrep
            pkgs.gnused
            pkgs.jq
          ];
          text = ''
            export GOOGLE_WORKSPACE_TOOLS_LIB=${../scripts/lib}
            export GOOGLE_WORKSPACE_DOMAINS_API="${
              pkgs.python3.withPackages (p: [
                p.google-auth
                p.requests
              ])
            }/bin/python3 ${../scripts/google-workspace-domains-api.py}"
            exec ${pkgs.runtimeShell} ${../scripts/google-workspace-setup.sh} "$@"
          '';
        };
        # The Workspace administration tools as one bundle, for consumer dev
        # shells: `packages = [ inputs'.nixos-modules.packages.workspace-admin-tools ]`
        # puts gcloud and the helpers on PATH, so a consumer's recipes call them
        # directly instead of `nix run`.
        workspace-admin-tools = pkgs.symlinkJoin {
          name = "workspace-admin-tools";
          paths = [
            self'.packages.google-workspace-dwd
            self'.packages.google-workspace-dkim
            self'.packages.google-workspace-domains
            self'.packages.google-workspace-setup
            pkgs.google-cloud-sdk
          ];
        };
        consumer-flake-cachix-inventory-tool = pkgs.writeShellApplication {
          name = "consumer-flake-cachix-inventory";
          runtimeInputs = [ pkgs.python3 ];
          text = ''
            exec python3 ${../scripts/consumer-flake-cachix-inventory} "$@"
          '';
        };
        consumer-flake-no-cachix-residual-tool = pkgs.writeShellApplication {
          name = "consumer-flake-no-cachix-residual";
          runtimeInputs = [ pkgs.python3 ];
          text = ''
            exec python3 ${../scripts/consumer-flake-no-cachix-residual} "$@"
          '';
        };
        # environment-domains-and-dev-certificates.md §4 — the org's DEVELOPMENT
        # certificate minting tooling, "parametric over root, domains and
        # validity". It lives here rather than in a consumer `infra` repo because
        # that section has metacraft-labs, agent-harbor and blocksense each
        # running their own root CA under one shared scheme; the tool therefore
        # names no org and takes everything from a JSON spec (the consumer repo's
        # `lib/dev-certificates.nix`, evaluated).
        #
        # It does NOT seal anything: sealing needs the consumer repo's agenix
        # recipient set, which is an evaluation of THAT flake, and reaching for
        # it here would make this package depend on a tree it cannot see.
        mint-dev-certificates = pkgs.writeShellApplication {
          name = "mint-dev-certificates";
          runtimeInputs = [
            pkgs.openssl
            pkgs.jq
            pkgs.coreutils
          ];
          text = ''
            exec bash ${../scripts/mint-dev-certificates.sh} "$@"
          '';
        };
        lido-withdrawals-automation = pkgs.callPackage ./lido-withdrawals-automation { };
        pyroscope = pkgs.callPackage ./pyroscope { };
        random-alerts = pkgs.callPackage ./random-alerts { };
        mcl-devops = pkgs.callPackage ./mcl-devops {
          dCompiler = inputs'.dlang-nix.packages."ldc-binary-1_38_0";
          inherit (legacyPackages.inputs.nixpkgs) cachix nix nix-eval-jobs;
        };

        # metacraft-cli.md §2.5, supporting rule 1 — "the old package attribute
        # throws rather than resolves."
        #
        # The failing `bin/mcl` stub shipped by `mcl-devops` only catches
        # invocations that go through PATH. Roughly a quarter of the call sites
        # measured for this rename reach the tool by Nix attribute instead
        # (`pkgs.mcl`, `config.packages.mcl`, `#mcl`) and never touch a shell.
        # This attribute is what catches those: it fails at evaluation, with a
        # message, instead of silently resolving to a different program once the
        # name `mcl` is rebound to the end-user client.
        #
        # It is deliberately NOT a `lib.warn` alias and NOT a pointer to
        # `mcl-devops`: an alias that resolves is the forwarding shim §2.5
        # rejects, one level up.
        #
        # REMOVE THIS ATTRIBUTE together with the `bin/mcl` stub, before the new
        # `mcl` client is published.
        mcl = throw (
          "The package attribute `mcl` no longer exists: the Metacraft devops tool "
          + "was renamed to `mcl-devops`. Use `mcl-devops` (binary `bin/mcl-devops`). "
          + "The name `mcl` is being reused by the forthcoming end-user Metacraft CLI, "
          + "so this attribute fails rather than forwarding — see "
          + "metacraft-specs/infrastructure/metacraft-cli.md section 2.5."
        );
      }
      # The RunQuota CLI and daemon (`runquota`, `runquotad`) at the revision
      # the pinned Reprobuild locks as `runquota-src`, built by runquota's own
      # `packages.default`. Taken from the pin rather than from a runquota input
      # of this flake, so the organisation still has ONE pin: the runquota a
      # consumer's shell or CI gets here is the one the pinned `repro` was
      # built and tested against. The RunQuota bridge tests of this repository
      # and its consumers (`tests/test_runquota_bridge.sh`) need both binaries
      # on PATH; consumers add `inputs'.nixos-modules.packages.runquota` to the
      # shell their CI enters.
      // optionalAttrs (inputs.reprobuild.inputs.runquota-src.packages ? ${system}) {
        runquota = inputs.reprobuild.inputs.runquota-src.packages.${system}.default;
      }
      // optionalAttrs (system == "x86_64-linux" || system == "aarch64-darwin") {
        aztec = pkgs.callPackage ./aztec { };
      }
      // optionalAttrs (isLinux || system == "aarch64-darwin") {
        # Ephemeral-Windows-Runners-GARM M0 — the GARM control-plane package
        # (garm daemon + garm-cli), consumed by `services.garm` and its VM gate.
        garm = pkgs.callPackage ./garm { };
        # Ephemeral-Windows-Runners-GARM M1 — the stateless external provider
        # `garm-provider-gosti` (env+stdin/stdout JSON protocol; shells to
        # virsh/gosti). Wired into `services.garm` as an optional provider.
        garm-provider-gosti = pkgs.callPackage ./garm-provider-gosti { };
        # Sovereign-CI-Fleet AH3 — `garm-provider-agentharbor`: ephemeral runners
        # as agent-harbor sandbox jobs over ah's REST direct-sandbox-launch API.
        # Same Go module as garm-provider-gosti (shared JIT templates).
        garm-provider-agentharbor = pkgs.callPackage ./garm-provider-agentharbor { };
        # Runner-Fleet-Capability-Pools-And-Remote-Driving RE3/RE4 — the AWS
        # burst provider `garm-provider-aws` (cloudbase's EC2 external provider)
        # + a Metacraft Labs Apache-2.0 spot/InstanceMarketOptions patch. Wired
        # into `services.garm` as an optional `backend = "aws"` provider; drives
        # the queue-driven burst tier with an always-warm floor.
        garm-provider-aws = pkgs.callPackage ./garm-provider-aws { };
        # Runner-Fleet-Capability-Pools-And-Remote-Driving RA2 — the gosti
        # CLI/daemon binary. Its single binary includes `gosti serve` (the
        # RA1 remoting daemon), which `services.gosti-serve` packages into a
        # hardened systemd unit. Vendored (like garm-provider-gosti) to keep
        # this repo's flake.lock free of gosti's own input tree.
        gosti = pkgs.callPackage ./gosti { };
      }
      // optionalAttrs (system == "x86_64-linux") {
        # Callers targeting a remote host override nix with that host's package.
        garm-shared-nix-client = pkgs.callPackage ./garm-shared-nix-client { };
      }
      // optionalAttrs isLinux {
        deployment-event-metrics = pkgs.callPackage ./deployment-event-metrics { };
        folder-size-metrics = pkgs.callPackage ./folder-size-metrics { };
        ci-image = pkgs.callPackage ./ci-image {
          inherit (inputs'.nix2container.packages) nix2container;
        };
        yaml-automation-runner = pkgs.callPackage ./vm-automation { };
      };
    };
}
