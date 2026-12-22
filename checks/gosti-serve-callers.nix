top@{ ... }:
{
  # gate: t_gosti_serve_callers
  #
  # Pure evaluation. Pins how `services.gosti-serve.callers`,
  # `legacyToken` and `legacyTokenScope` reach the daemon, on Linux (systemd)
  # and darwin (launchd):
  #
  #   * unset (the default), the unit is the one this module rendered before
  #     callers existed: `--auth-token-file %d/token` in its old position, one
  #     `token` credential, no `--caller` / `--legacy-token*`. A host can keep
  #     a gosti that predates `--caller`;
  #   * each caller becomes `--caller <name>:<scope>=%d/caller-<name>` plus a
  #     `caller-<name>` LoadCredential (Linux), or
  #     `--caller <name>:<scope>=<tokenFile>` (darwin, no LoadCredential);
  #   * callers without a legacy token drop `--auth-token-file` and its
  #     credential entirely;
  #   * `legacyToken = "on"` / `legacyTokenScope` render their flags;
  #   * no credential, a bad caller name, `on` without a token, `off` without
  #     callers, and a caller token in the store (a store path or a Nix path)
  #     are refused at evaluation; callers + a legacy token under `auto`, and
  #     a legacy token in the store, evaluate with a warning.
  #
  # No mocks: real module evaluation.
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      flake = top.config.flake;

      evalLinux =
        extra:
        (lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            flake.modules.nixos.gosti-serve
            {
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "none";
                fsType = "tmpfs";
              };
              system.stateVersion = "24.05";
              services.gosti-serve = {
                enable = true;
                listenAddress = "10.10.10.1";
                backend = "incus";
                overlayInterface = null;
              }
              // extra;
            }
          ];
        }).config;

      evalDarwin =
        extra:
        (top.inputs.nix-darwin.lib.darwinSystem {
          system = "aarch64-darwin";
          modules = [
            flake.modules.darwin.gosti-serve
            {
              networking.hostName = "gosti-serve-callers-fixture";
              system.stateVersion = 6;
              services.gosti-serve = {
                enable = true;
                listenAddress = "100.64.0.9";
                backend = "tart-macos";
              }
              // extra;
            }
          ];
        }).config;

      legacy = {
        authTokenFile = "/run/gosti-secrets/token";
      };
      twoCallers = {
        callers = {
          garm-central = {
            scope = "provider";
            tokenFile = "/run/gosti-secrets/caller-garm-central";
          };
          ops = {
            scope = "operator";
            tokenFile = "/run/gosti-secrets/caller-ops";
          };
        };
      };

      unit = cfg: cfg.systemd.services.gosti-serve.serviceConfig;
      words = cfg: lib.splitString " " (unit cfg).ExecStart;
      creds = cfg: map toString (lib.toList ((unit cfg).LoadCredential or [ ]));
      asserted = cfg: map toString (cfg.systemd.services.gosti-serve.unitConfig.AssertPathExists or [ ]);
      plistArgs = cfg: cfg.launchd.daemons.gosti-serve.serviceConfig.ProgramArguments;
      # The darwin job wraps its argv for launchd's /nix/store race; the serve
      # words are the tail after `serve`.
      darwinWords = cfg: lib.concatStringsSep " " (map toString (plistArgs cfg));

      failedMessages =
        cfg: map (a: a.message) (builtins.filter (a: !a.assertion) (cfg.assertions or [ ]));
      refusedWith =
        evalFn: extra: fragment:
        let
          f = failedMessages (evalFn extra);
        in
        f != [ ] && lib.any (m: lib.hasInfix fragment m) f;

      hasSeq =
        needle: hay:
        let
          n = builtins.length needle;
          go = i: i + n <= builtins.length hay && (lib.sublist i n hay == needle || go (i + 1));
        in
        go 0;

      # The ExecStart the module rendered before callers existed, for the
      # legacy-only configuration. Pinned literally: this is the
      # byte-identical guarantee.
      legacyOnly = evalLinux legacy;
      legacyHead = [
        "--listen"
        "10.10.10.1:8873"
        "--backend"
        "incus"
        "--auth-token-file"
        "%d/token"
        "--port-file"
        "/run/gosti-serve/port"
      ];

      withCallers = evalLinux twoCallers;
      migration = evalLinux (
        legacy
        // twoCallers
        // {
          legacyToken = "on";
          legacyTokenScope = "provider";
        }
      );
      forgotOn = evalLinux (legacy // twoCallers);

      darwinLegacy = evalDarwin legacy;
      darwinCallers = evalDarwin twoCallers;

      failures =
        # ---- default: byte-identical ----
        lib.optional (
          !hasSeq legacyHead (words legacyOnly)
        ) "legacy-only ExecStart changed: ${(unit legacyOnly).ExecStart}"
        ++ lib.optional (lib.any (w: lib.hasPrefix "--caller" w || lib.hasPrefix "--legacy-token" w) (
          words legacyOnly
        )) "legacy-only ExecStart carries caller flags: ${(unit legacyOnly).ExecStart}"
        ++ lib.optional (
          creds legacyOnly != [ "token:/run/gosti-secrets/token" ]
        ) "legacy-only LoadCredential changed: ${toString (creds legacyOnly)}"
        ++ lib.optional (
          asserted legacyOnly != [ "/run/gosti-secrets/token" ]
        ) "legacy-only AssertPathExists changed: ${toString (asserted legacyOnly)}"
        ++ lib.optional (
          failedMessages legacyOnly != [ ] || legacyOnly.warnings != [ ]
        ) "legacy-only config raised: ${toString (failedMessages legacyOnly ++ legacyOnly.warnings)}"
        # ---- callers only ----
        ++ lib.optional (
          !hasSeq [ "--caller" "garm-central:provider=%d/caller-garm-central" ] (words withCallers)
          || !hasSeq [ "--caller" "ops:operator=%d/caller-ops" ] (words withCallers)
        ) "callers did not render as --caller flags: ${(unit withCallers).ExecStart}"
        ++ lib.optional (lib.elem "--auth-token-file" (words withCallers)) "callers without a legacy token still pass --auth-token-file"
        ++ lib.optional (
          lib.sort lib.lessThan (creds withCallers) != [
            "caller-garm-central:/run/gosti-secrets/caller-garm-central"
            "caller-ops:/run/gosti-secrets/caller-ops"
          ]
        ) "caller credentials wrong: ${toString (creds withCallers)}"
        ++ lib.optional (
          lib.sort lib.lessThan (asserted withCallers) != [
            "/run/gosti-secrets/caller-garm-central"
            "/run/gosti-secrets/caller-ops"
          ]
        ) "caller token files not asserted: ${toString (asserted withCallers)}"
        ++ lib.optional (
          failedMessages withCallers != [ ] || withCallers.warnings != [ ]
        ) "callers-only config raised: ${toString (failedMessages withCallers ++ withCallers.warnings)}"
        # ---- migration window ----
        ++ lib.optional (
          !hasSeq [ "--legacy-token" "on" ] (words migration)
          || !hasSeq [ "--legacy-token-scope" "provider" ] (words migration)
          || !lib.elem "--auth-token-file" (words migration)
        ) "migration flags missing: ${(unit migration).ExecStart}"
        ++ lib.optional (
          builtins.length (creds migration) != 3
        ) "migration needs the token and both caller credentials: ${toString (creds migration)}"
        ++ lib.optional (
          failedMessages migration != [ ] || migration.warnings != [ ]
        ) "migration config raised: ${toString (failedMessages migration ++ migration.warnings)}"
        # ---- callers + legacy under auto: allowed, with a warning ----
        ++ lib.optional (
          failedMessages forgotOn != [ ]
        ) "callers + legacy under auto was refused: ${toString (failedMessages forgotOn)}"
        ++ lib.optional (
          !(
            builtins.length forgotOn.warnings == 1
            && lib.hasInfix "REFUSES the legacy token" (lib.head forgotOn.warnings)
          )
        ) "callers + legacy under auto did not warn exactly once: ${toString forgotOn.warnings}"
        # ---- refusals ----
        ++ lib.optional (!refusedWith evalLinux { } "needs a credential") "no credential was not refused"
        ++ lib.optional (
          !refusedWith evalLinux {
            callers.Garm = {
              scope = "provider";
              tokenFile = "/t";
            };
          } "caller name"
        ) "an upper-case caller name was not refused"
        ++ lib.optional (
          !refusedWith evalLinux {
            callers.legacy = {
              scope = "provider";
              tokenFile = "/t";
            };
          } "caller name"
        ) "the reserved caller name was not refused"
        ++ lib.optional (
          !refusedWith evalLinux (twoCallers // { legacyToken = "on"; }) "needs authTokenFile"
        ) "legacyToken = on without a token was not refused"
        ++ lib.optional (
          !refusedWith evalLinux (legacy // { legacyToken = "off"; }) "accepts no"
        ) "legacyToken = off without callers was not refused"
        ++ lib.optional (
          !refusedWith evalLinux {
            callers.garm = {
              scope = "provider";
              tokenFile = "${builtins.storeDir}/00000000000000000000000000000000-token";
            };
          } "outside the Nix"
        ) "a caller token in the store was not refused"
        ++ lib.optional (
          !refusedWith evalLinux {
            callers.garm = {
              scope = "provider";
              tokenFile = ./gosti-serve-callers.nix;
            };
          } "outside the Nix"
        ) "a caller token given as a Nix path was not refused"
        ++ lib.optional (
          !lib.any (lib.hasInfix "world-readable store")
            (evalLinux {
              authTokenFile = "${builtins.storeDir}/00000000000000000000000000000000-token";
            }).warnings
        ) "a legacy token in the store did not warn"
        ++ lib.optional ((builtins.tryEval (
          builtins.deepSeq (words (evalLinux {
            callers.x = {
              scope = "root";
              tokenFile = "/t";
            };
          })) true
        )).success
        ) "an unknown scope was accepted"
        # ---- darwin ----
        ++ lib.optional (
          !lib.hasInfix "--auth-token-file /run/gosti-secrets/token --port-file" (darwinWords darwinLegacy)
        ) "darwin legacy-only arguments changed: ${darwinWords darwinLegacy}"
        ++ lib.optional (lib.hasInfix "--caller" (darwinWords darwinLegacy)) "darwin legacy-only arguments carry --caller"
        ++ lib.optional (
          !lib.hasInfix "--caller garm-central:provider=/run/gosti-secrets/caller-garm-central" (
            darwinWords darwinCallers
          )
          || lib.hasInfix "--auth-token-file" (darwinWords darwinCallers)
        ) "darwin callers did not render: ${darwinWords darwinCallers}"
        ++ lib.optional (
          failedMessages darwinCallers != [ ]
        ) "darwin callers config raised: ${toString (failedMessages darwinCallers)}"
        ++ lib.optional (
          !refusedWith evalDarwin { } "needs a credential"
        ) "darwin: no credential was not refused";
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_gosti_serve_callers =
          assert lib.assertMsg (failures == [ ]) (lib.concatStringsSep "\n" failures);
          pkgs.runCommand "t_gosti_serve_callers" { } "touch $out";
      };
    };
}
