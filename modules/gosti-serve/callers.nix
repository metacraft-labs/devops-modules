# Named `gosti serve` callers, shared by the Linux (default.nix) and darwin
# (darwin.nix) `services.gosti-serve` modules. Not a module itself: both import
# it as `import ./callers.nix lib`.
#
# gosti serve accepts one bearer token per caller
# (`--caller <name>:<scope>=<token-file>`) besides the single legacy token
# (`--auth-token-file`). The scope decides the routes a caller may use:
#
#   info      GET /v1/info
#   manifest  + GET /v1/manifest
#   provider  + POST /v1/exec, limited to the argv shapes garm-provider-gosti
#             sends to a remote host
#   operator  + POST /v1/exec under the full policy, + POST /v1/shutdown
#
# `--legacy-token auto|on|off` decides whether the legacy token is still
# accepted: `auto` (gosti's default) only while no caller is configured. See
# gosti docs/contributors/serve.md ("Callers and scopes").
#
# Everything here renders NOTHING while `callers` is empty and the two legacy
# options keep their defaults, so a host that sets none of them keeps a
# byte-identical unit and can run a gosti that predates `--caller`.
lib:
let
  inherit (lib) mkOption types;

  scopes = [
    "info"
    "manifest"
    "provider"
    "operator"
  ];

  # gosti's own rule (callers.nim `callerNameProblem`), checked at evaluation
  # so a bad name fails the build instead of crash-looping the daemon.
  validName = name: builtins.match "[a-z0-9][a-z0-9_-]{0,62}" name != null && name != "legacy";

  credName = name: "caller-${name}";

  # A token given as a Nix path, or as a path in the store, is copied into (or
  # already is in) the world-readable store: any local user can read it.
  inStore = p: builtins.isPath p || lib.hasPrefix "${builtins.storeDir}/" (toString p);
  storeTokenCallers = cfg: lib.attrNames (lib.filterAttrs (_: c: inStore c.tokenFile) cfg.callers);
in
{
  options = {
    callers = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            scope = mkOption {
              type = types.enum scopes;
              example = "provider";
              description = ''
                What this caller may use: `info` (GET /v1/info), `manifest`
                (+ GET /v1/manifest), `provider` (+ POST /v1/exec limited to
                the GARM provider's argv shapes), `operator` (+ the full exec
                policy and POST /v1/shutdown). Give each client the narrowest
                scope it needs.
              '';
            };
            tokenFile = mkOption {
              type = types.path;
              example = "/run/agenix/gosti-serve/caller-garm-central";
              description = ''
                File holding this caller's bearer token (a decrypted agenix
                secret; at least 32 bytes, e.g. `openssl rand -hex 32`). Never
                a store path.
              '';
            };
          };
        }
      );
      default = { };
      example = lib.literalExpression ''
        {
          garm-central = {
            scope = "provider";
            tokenFile = config.age.secrets."gosti-serve/caller-garm-central".path;
          };
        }
      '';
      description = ''
        Named callers, each with its own bearer token and scope
        (`gosti serve --caller <name>:<scope>=<token-file>`). The attribute
        name is the caller name every access-log line carries: lowercase
        letters, digits, `_` and `-`, at most 63 characters, not `legacy`.

        Requires a gosti whose `serve` knows `--caller`. Empty (default)
        renders nothing.

        Setting callers changes what the legacy token
        ({option}`authTokenFile`) is worth: under the default
        {option}`legacyToken` = `"auto"` gosti stops accepting it as soon as a
        caller is configured. During a migration set {option}`legacyToken` =
        `"on"` until every client has moved to its caller token.
      '';
    };

    legacyToken = mkOption {
      type = types.enum [
        "auto"
        "on"
        "off"
      ];
      default = "auto";
      description = ''
        Whether the daemon still accepts the single legacy token
        ({option}`authTokenFile`), as the caller `legacy`
        (`gosti serve --legacy-token`). `auto` (default, renders nothing):
        only while {option}`callers` is empty. `on`: beside the callers, for a
        migration. `off`: never.
      '';
    };

    legacyTokenScope = mkOption {
      type = types.nullOr (types.enum scopes);
      default = null;
      example = "provider";
      description = ''
        The legacy token's scope (`gosti serve --legacy-token-scope`). Null
        (default, renders nothing) keeps gosti's default, `operator`: the
        routes the single token has always had.
      '';
    };
  };

  # Assertions both modules add. The first replaces each module's former
  # "authTokenFile must be set": either a legacy token or at least one caller.
  assertions = cfg: [
    {
      assertion = cfg.authTokenFile != null || cfg.callers != { };
      message = ''
        services.gosti-serve needs a credential: set authTokenFile (the legacy
        bearer token) or at least one entry in callers. The daemon refuses to
        start without one, and each must arrive as a file (an agenix secret),
        never the store.
      '';
    }
    {
      assertion = lib.all validName (lib.attrNames cfg.callers);
      message = ''
        services.gosti-serve.callers: every caller name must be 1-63 of
        [a-z0-9_-], start with a letter or digit, and not be "legacy" (got:
        ${lib.concatStringsSep ", " (lib.filter (n: !validName n) (lib.attrNames cfg.callers))}).
      '';
    }
    {
      assertion = storeTokenCallers cfg == [ ];
      message = ''
        services.gosti-serve.callers: a tokenFile must be a file outside the Nix
        store (a decrypted agenix secret), given as a string. A Nix path or a
        store path puts the token in the world-readable store (callers:
        ${lib.concatStringsSep ", " (storeTokenCallers cfg)}).
      '';
    }
    {
      assertion = cfg.legacyToken != "on" || cfg.authTokenFile != null;
      message = ''
        services.gosti-serve.legacyToken = "on" needs authTokenFile: there is no
        legacy token to accept.
      '';
    }
    {
      assertion = cfg.legacyToken != "off" || cfg.callers != { };
      message = ''
        services.gosti-serve.legacyToken = "off" with no callers accepts no
        credential at all.
      '';
    }
  ];

  # A warning, not an assertion: refusing the legacy token once callers exist
  # is the intended end state, but configuring both under `auto` is usually a
  # migration that forgot `legacyToken = "on"`.
  warnings =
    cfg:
    lib.optional (cfg.callers != { } && cfg.authTokenFile != null && cfg.legacyToken == "auto") ''
      services.gosti-serve: callers are configured and authTokenFile is set, but
      legacyToken is "auto", so the daemon REFUSES the legacy token. If clients
      still use it, set services.gosti-serve.legacyToken = "on" until they have
      moved; otherwise drop authTokenFile.
    ''
    # A warning for the legacy token, which predates this check, so that a
    # configuration that already evaluates keeps evaluating.
    ++ lib.optional (cfg.authTokenFile != null && inStore cfg.authTokenFile) ''
      services.gosti-serve.authTokenFile is a Nix path or a store path, so the
      token is in the world-readable store. Point it at a file outside the
      store (a decrypted agenix secret), given as a string.
    '';

  # The `serve` arguments, as a list of words. `callerPath name` is where the
  # daemon reads caller `name`'s token: `%d/caller-<name>` under systemd's
  # LoadCredential, the token file itself under launchd.
  args =
    cfg: callerPath:
    lib.concatLists (
      lib.mapAttrsToList (name: c: [
        "--caller"
        "${name}:${c.scope}=${callerPath name}"
      ]) cfg.callers
    )
    ++ lib.optionals (cfg.legacyToken != "auto") [
      "--legacy-token"
      cfg.legacyToken
    ]
    ++ lib.optionals (cfg.legacyTokenScope != null) [
      "--legacy-token-scope"
      cfg.legacyTokenScope
    ];

  # `LoadCredential` entries (Linux): one per caller.
  credentials =
    cfg: lib.mapAttrsToList (name: c: "${credName name}:${toString c.tokenFile}") cfg.callers;

  inherit credName;
}
