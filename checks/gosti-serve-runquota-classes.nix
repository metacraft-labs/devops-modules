top@{ ... }:
{
  # gate: t_gosti_serve_runquota_classes
  #
  # Pure evaluation. Pins how `services.gosti-serve.allowRunquotaClasses`
  # reaches the daemon:
  #
  #   * unset (the default), the unit carries no
  #     `GOSTI_SERVE_ALLOW_RUNQUOTA_CLASSES`, so serve keeps its own default:
  #     callers may forward a container only to the RunQuota daemon's shared
  #     endpoint, never to a class socket;
  #   * set, the unit exports the classes comma-separated, in order, through
  #     the environment (a gosti that predates the variable ignores it, so the
  #     option is safe to set before a host's gosti pin moves);
  #   * allowing a class without the `runquota` group in `extraGroups` is
  #     refused, since the daemon could not enter the rendezvous directory;
  #   * a name gosti would refuse at start (it holds characters outside ASCII
  #     letters, digits, `_` and `-`, or is longer than 64 bytes) is refused
  #     at evaluation instead of leaving the unit crash-looping.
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

      evalWith =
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
                authTokenFile = "/run/gosti-secrets/token";
              }
              // extra;
            }
          ];
        }).config;

      envOf =
        cfg: map toString (lib.toList (cfg.systemd.services.gosti-serve.serviceConfig.Environment or [ ]));
      classVar = env: lib.filter (lib.hasPrefix "GOSTI_SERVE_ALLOW_RUNQUOTA_CLASSES=") env;

      failedMessages =
        cfg: map (a: a.message) (builtins.filter (a: !a.assertion) (cfg.assertions or [ ]));

      defaultCfg = evalWith { };
      enabledCfg = evalWith {
        allowRunquotaClasses = [
          "ci"
          "build_farm-2"
        ];
        extraGroups = [
          "incus-admin"
          "runquota"
        ];
      };
      # Classes allowed, but the daemon cannot enter the rendezvous directory.
      noGroupCfg = evalWith { allowRunquotaClasses = [ "ci" ]; };
      defaultEnv = envOf defaultCfg;
      enabledEnv = envOf enabledCfg;

      # A bad name must fail evaluation. `tryEval` catches the option type's
      # error; `deepSeq` forces the rendered environment so a lazily
      # unchecked value cannot slip through.
      refuses =
        classes:
        !(builtins.tryEval (
          builtins.deepSeq (envOf (evalWith {
            allowRunquotaClasses = classes;
            extraGroups = [ "runquota" ];
          })) true
        )).success;

      failures =
        lib.optional (classVar defaultEnv != [ ])
          "the default unit must not export GOSTI_SERVE_ALLOW_RUNQUOTA_CLASSES (got ${toString (classVar defaultEnv)})"
        ++ lib.optional (
          classVar enabledEnv != [ "GOSTI_SERVE_ALLOW_RUNQUOTA_CLASSES=ci,build_farm-2" ]
        ) "allowRunquotaClasses did not render in order (got ${toString (classVar enabledEnv)})"
        ++ lib.optional (
          !lib.elem "HOME=/var/lib/gosti-serve" enabledEnv
        ) "allowRunquotaClasses replaced the unit's existing environment"
        ++
          lib.optional (failedMessages defaultCfg != [ ] || failedMessages enabledCfg != [ ])
            "a valid configuration was rejected: ${
              toString (failedMessages defaultCfg ++ failedMessages enabledCfg)
            }"
        ++
          lib.optional
            (
              let
                f = failedMessages noGroupCfg;
              in
              !(builtins.length f == 1 && lib.hasInfix "lacks \"runquota\"" (lib.head f))
            )
            "allowRunquotaClasses without the runquota group was not refused exactly once: ${toString (failedMessages noGroupCfg)}"
        ++ lib.optional (!refuses [ "ci,other" ]) "a class name holding ',' was accepted"
        ++ lib.optional (!refuses [ "c i" ]) "a class name holding a space was accepted"
        ++ lib.optional (!refuses [ "" ]) "an empty class name was accepted"
        ++ lib.optional (
          !refuses [ (lib.concatStrings (lib.replicate 65 "a")) ]
        ) "a 65-byte class name was accepted";
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_gosti_serve_runquota_classes =
          assert lib.assertMsg (failures == [ ]) (lib.concatStringsSep "\n" failures);
          pkgs.runCommand "t_gosti_serve_runquota_classes" { } "touch $out";
      };
    };
}
