top@{ ... }:
{
  # gate: t_garm_repo_entities
  #
  # A repository owned by a personal account (zah/dotfiles) is not covered by
  # any org App installation, so the central GARM must register it as a
  # REPOSITORY entity with its OWN credential, and that credential may be a
  # PAT or a GitHub App. This gate proves, hermetically, that the
  # `services.garm` reconcile:
  #
  #  (1) registers a PAT credential (`auth_type = "pat"`) from a token FILE —
  #      and the token never lands in config.toml or the reconcile manifest;
  #  (2) registers an App credential next to it, unchanged;
  #  (3) creates each declared repository entity (`garm-cli repository add`)
  #      against its credential, once — the PAT repo and an App repo;
  #  (4) creates the repo's explicit pool AND its capability-pool expansion
  #      under the REPOSITORY (`pool add --repo`), with the declared/derived
  #      label arrays, and NOT under the org;
  #  (5) still creates the org entity and its pool beside them (coexistence);
  #  (6) is idempotent: a second run duplicates no repo, credential or pool,
  #      and it re-applies an App credential: the organisation's and a
  #      repository-only one, each changed in GARM behind its back, are
  #      restored (garm-cli updates a credential by ID, never by name);
  #  (7) re-reads the PAT on every run: a rotated token file is pushed to GARM
  #      (the credential's update path runs and the run still succeeds);
  #  (8) fails loudly when a declared credential name already exists with the
  #      OTHER auth type (GARM cannot convert it), instead of reporting success.
  #
  # Real GitHub cannot be reached hermetically: the shared pool-gate mock
  # (checks/garm-pools-mock-github.py) answers the management API. Repository
  # add, credential add and pool add are DB operations in GARM (no GitHub
  # call), so the mock only has to keep the pool managers' polls happy.
  #
  # GARM version: this flake's `garm` package (cloudbase/garm 33ec0921).
  perSystem =
    {
      pkgs,
      lib,
      self',
      ...
    }:
    let
      flake = top.config.flake;
      mockPort = 8099;
      mockGithub = ./garm-pools-mock-github.py;

      appPem = pkgs.runCommand "garm-repo-test-app.pem" { nativeBuildInputs = [ pkgs.openssl ]; } ''
        openssl genrsa -traditional 2048 > $out
      '';

      # The PAT lives OUTSIDE the store on a real host (agenix). Here it is a
      # file written at boot, so the test can also rotate it (assertion 7).
      patPath = "/run/garm-test/dotfiles-pat";
      patV1 = "ghp_testTokenVersionOne0000000000000000";
      patV2 = "ghp_testTokenVersionTwo0000000000000000";

      manifest = pkgs.writeText "manifest-hms.json" (
        builtins.toJSON {
          identity = {
            keyId = "gosti1-hms";
            host = "high-mem-server";
            issuedAt = 1757440000;
            notAfter = 1757443600;
            alg = "hmac-sha256";
            manifest = {
              manifestVersion = "1";
              os = "linux";
              arch = "x86_64";
              archLevel = "x86-64-v3";
              gpu = false;
              cpuCount = 32;
              memTotalMb = 128000;
              nestedVirt = true;
              docker = true;
              podman = false;
              rrHwCounters = true;
              hypervisors = [
                {
                  id = "incus";
                  available = true;
                  guests = [ "linux" ];
                }
              ];
            };
          };
          sig = lib.concatStrings (lib.genList (_: "0") 64);
        }
      );

      dummyProvider = mf: {
        backend = "qemu-windows-arm";
        vmHarnessPath = "/nonexistent/gosti";
        stateDir = "/var/lib/garm-provider-gosti";
        images.golden.sourceImage = "/nonexistent/golden";
        manifestFile = mf;
      };
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_garm_repo_entities = pkgs.testers.nixosTest {
          name = "t_garm_repo_entities";

          nodes.controller =
            { ... }:
            {
              imports = [ flake.modules.nixos.garm ];
              virtualisation.memorySize = 2048;
              environment.systemPackages = [
                pkgs.curl
                pkgs.jq
                self'.packages.garm
              ];

              # The PAT source, written before garm starts (agenix stand-in).
              systemd.services.seed-pat = {
                wantedBy = [ "multi-user.target" ];
                before = [ "garm.service" ];
                requiredBy = [ "garm.service" ];
                serviceConfig.Type = "oneshot";
                serviceConfig.RemainAfterExit = true;
                script = ''
                  install -d -m 0700 /run/garm-test
                  printf '%s\n' '${patV1}' > ${patPath}
                  chmod 0400 ${patPath}
                '';
              };

              systemd.services.mock-github = {
                wantedBy = [ "multi-user.target" ];
                before = [ "garm-reconcile.service" ];
                serviceConfig = {
                  ExecStart = "${pkgs.python3}/bin/python3 ${mockGithub}";
                  Environment = [ "MOCK_PORT=${toString mockPort}" ];
                  Restart = "always";
                };
              };

              # (8) the same credential NAME declared as an App: GARM already
              # holds it as a PAT, so the reconcile must refuse, by name.
              specialisation.auth-type-flip.configuration.services.garm.github.dotfiles-pat = lib.mkForce {
                authType = "app";
                appId = 333;
                installationId = 444;
                appKeyFile = appPem;
              };

              services.garm = {
                enable = true;
                package = self'.packages.garm;
                mode = "pools";
                apiServer = {
                  bind = "0.0.0.0";
                  port = 9997;
                };
                reconcile = {
                  enable = true;
                  pruneUnmanaged = false;
                  forgeEndpoint = "mock-github";
                  apiBaseURL = "http://127.0.0.1:${toString mockPort}";
                  baseURL = "http://127.0.0.1:${toString mockPort}";
                };

                github.mcl-app = {
                  appId = 111;
                  installationId = 222;
                  appKeyFile = appPem;
                };
                # (6) an App credential that only a repository entity uses.
                github.app-only = {
                  appId = 555;
                  installationId = 666;
                  appKeyFile = appPem;
                };
                github.dotfiles-pat = {
                  authType = "pat";
                  tokenFile = patPath;
                };

                providers.hms = dummyProvider manifest;
                providers.m3 = dummyProvider null;

                pools = {
                  # (5) an org pool, as every org declares today.
                  org-linux = {
                    provider = "m3";
                    org = "metacraft-labs";
                    credentials = "mcl-app";
                    osType = "linux";
                    labels = [
                      "self-hosted"
                      "linux"
                      "x64"
                    ];
                    maxRunners = 1;
                  };
                  # (4) an explicit pool on the PAT-backed personal repo.
                  dotfiles-arm64 = {
                    provider = "m3";
                    repo = "zah/dotfiles";
                    credentials = "dotfiles-pat";
                    osType = "linux";
                    osArch = "arm64";
                    labels = [
                      "self-hosted"
                      "linux"
                      "arm64"
                    ];
                    policyLabels = [ "repo:zah/dotfiles" ];
                    maxRunners = 1;
                  };
                  # (6) a repository entity on an App credential of its own.
                  app-only-linux = {
                    provider = "m3";
                    repo = "zah/app-only";
                    credentials = "app-only";
                    osType = "linux";
                    labels = [
                      "self-hosted"
                      "linux"
                      "x64"
                    ];
                    maxRunners = 1;
                  };
                  # (3) an App-backed repository entity.
                  app-repo-linux = {
                    provider = "m3";
                    repo = "zah/app-backed";
                    credentials = "mcl-app";
                    osType = "linux";
                    labels = [
                      "self-hosted"
                      "linux"
                      "x64"
                    ];
                    maxRunners = 1;
                  };
                };

                # (4) the capability-pool path on the repo: expanded per
                # qualifying host, labels DERIVED from the host manifest.
                capabilityPools.zah-dotfiles-linux = {
                  requires = [
                    "linux"
                    "x64"
                  ];
                  providers = [ "hms" ];
                  repo = "zah/dotfiles";
                  credentials = "dotfiles-pat";
                  osType = "linux";
                  policyLabels = [ "ephemeral" ];
                  maxRunners = 1;
                };
              };
            };

          testScript = ''
            import json as J

            start_all()
            controller.wait_for_unit("garm.service")
            controller.wait_for_open_port(9997)
            # The reconcile really ran to its end. (Before its first start the
            # unit already reads Result=success and inactive, so wait for its
            # last line first.)
            controller.wait_until_succeeds(
                "journalctl -u garm-reconcile.service --no-pager | grep -F 'reconcile complete'",
                timeout=180,
            )
            controller.wait_until_succeeds(
                "test \"$(systemctl show -p Result --value garm-reconcile.service)\" = success "
                "&& test \"$(systemctl show -p ActiveState --value garm-reconcile.service)\" != activating",
                timeout=60,
            )

            def gcli(args):
                return J.loads(controller.succeed(
                    f"sudo -u garm env HOME=/var/lib/garm garm-cli --format json {args}"
                ))

            def tagset(p):
                return set(t["name"] if isinstance(t, dict) else t for t in (p.get("tags") or []))

            # --- (1)+(2) credentials of both kinds ---------------------------
            creds = {c["name"]: c for c in gcli("github credentials list --long")}
            assert "dotfiles-pat" in creds and "mcl-app" in creds, f"credentials: {creds}"
            assert creds["dotfiles-pat"].get("auth-type") == "pat", creds["dotfiles-pat"]
            assert creds["mcl-app"].get("auth-type") == "app", creds["mcl-app"]
            # Anti-vacuity: the files searched exist and carry the repo entity.
            controller.succeed("grep -qF 'zah/dotfiles' /nix/store/*-garm-reconcile-manifest.json")
            controller.succeed("test -s /var/lib/garm/config.toml")
            controller.fail("grep -F '${patV1}' /var/lib/garm/config.toml /nix/store/*-garm-reconcile-manifest.json")
            # The staged copy is private to the service user.
            controller.succeed("test \"$(stat -c '%a %U' /var/lib/garm/pat-token-dotfiles_pat.secret)\" = '600 garm'")
            # The reconcile never puts the token on a command line it logs.
            controller.fail("journalctl --no-pager | grep -F '${patV1}'")
            print("[creds] PAT + App credentials registered; token not in config/manifest/journal")

            # --- (3) repository entities -------------------------------------
            repos = gcli("repository list")
            by_name = {f"{r['owner']}/{r['name']}": r for r in repos}
            assert set(by_name) == {"zah/dotfiles", "zah/app-backed", "zah/app-only"}, f"repos: {repos}"
            assert by_name["zah/dotfiles"].get("credentials_name") == "dotfiles-pat", by_name["zah/dotfiles"]
            assert by_name["zah/app-backed"].get("credentials_name") == "mcl-app", by_name["zah/app-backed"]
            print("[repos] zah/dotfiles (PAT) and zah/app-backed (App) registered")

            # --- (4) pools under the REPOSITORY -------------------------------
            rid = by_name["zah/dotfiles"]["id"]
            rpools = gcli(f"pool list --repo {rid}")
            assert len(rpools) == 2, f"zah/dotfiles should own 2 pools (explicit + capability): {rpools}"
            arm = [p for p in rpools if p.get("os_arch") == "arm64"]
            x64 = [p for p in rpools if p.get("provider_name") == "hms"]
            assert len(arm) == 1 and len(x64) == 1, f"repo pools: {rpools}"
            assert {"self-hosted", "linux", "arm64", "repo:zah/dotfiles"} <= tagset(arm[0]), tagset(arm[0])
            # Derived from the manifest, not declared: x86-64-v3 proves derivation ran.
            assert {"self-hosted", "linux", "x64", "x86-64-v3", "ephemeral"} <= tagset(x64[0]), tagset(x64[0])
            job = {"self-hosted", "linux", "x64"}
            assert job <= tagset(x64[0]), "a [self-hosted, linux, x64] job must match the repo pool"
            app_pools = gcli(f"pool list --repo {by_name['zah/app-backed']['id']}")
            assert len(app_pools) == 1, f"App-backed repo pools: {app_pools}"

            # --- (5) the org is still reconciled, and owns only its own pool --
            orgs = [o for o in gcli("organization list") if o.get("name") == "metacraft-labs"]
            assert len(orgs) == 1, f"orgs: {orgs}"
            opools = gcli(f"pool list --org {orgs[0]['id']}")
            assert len(opools) == 1, f"the org must own exactly its own pool, not the repo's: {opools}"
            print("[pools] repo pools live under the repository; the org pool beside them")

            # --- (6) idempotent ----------------------------------------------
            def rerun():
                controller.succeed("systemctl reset-failed garm-reconcile.service; systemctl restart garm-reconcile.service")
                controller.wait_until_succeeds(
                    "test \"$(systemctl show -p Result --value garm-reconcile.service)\" = success "
                    "&& test \"$(systemctl show -p ActiveState --value garm-reconcile.service)\" != activating",
                    timeout=120,
                )

            # --- (6b) an App credential is re-applied on every run ------------
            for n in ("mcl-app", "app-only"):
                gcli(f"github credentials update {creds[n]['id']} --description drifted")
            drifted = {c["name"]: c for c in gcli("github credentials list --long")}
            assert all(drifted[n]["description"] == "drifted" for n in ("mcl-app", "app-only")), drifted
            rerun()
            restored = {c["name"]: c for c in gcli("github credentials list --long")}
            for n in ("mcl-app", "app-only"):
                assert restored[n]["id"] == creds[n]["id"], f"{n} was recreated: {restored[n]}"
                assert restored[n]["description"] == creds[n]["description"], f"{n} was not re-applied: {restored[n]}"
            print("[app] the organisation's and the repository-only App credential are re-applied")

            # --- (7) a rotated PAT is pushed on the next run ------------------
            controller.succeed("chmod 0600 ${patPath} && printf '%s\\n' '${patV2}' > ${patPath}")
            # dotfiles-pat is repository-only, so `garm-credential-dotfiles-pat`
            # (wanted by the reconcile) re-stages it on the rerun. garm.service
            # is restarted too, to show that a daemon restart is harmless.
            controller.succeed("systemctl restart garm.service")
            controller.wait_for_open_port(9997)
            rerun()
            controller.succeed(
                "journalctl -u garm-reconcile.service --no-pager | grep -F \"credential 'dotfiles-pat' present (updated, auth-type=pat)\""
            )
            controller.fail("journalctl --no-pager | grep -F '${patV2}'")
            assert len(gcli("repository list")) == 3
            assert len(gcli("github credentials list")) == len(creds)
            assert len(gcli(f"pool list --repo {rid}")) == 2
            assert len(gcli(f"pool list --org {orgs[0]['id']}")) == 1
            print("[idempotent] second run: no duplicates; rotated PAT pushed")

            # --- (8) auth-type flip is a loud declaration error --------------
            # Activation itself restarts garm-reconcile, which now fails BY
            # DESIGN, so switch-to-configuration reports a failed unit (exit 4).
            # Any other exit code is a real activation failure.
            rc, out = controller.execute("/run/booted-system/specialisation/auth-type-flip/bin/switch-to-configuration test 2>&1")
            assert rc in (0, 4), f"activation failed (rc={rc}):\n{out}"
            if rc == 4:
                assert "garm-reconcile.service" in out, f"rc=4 but not from garm-reconcile:\n{out}"
            controller.wait_for_open_port(9997)
            controller.succeed("systemctl reset-failed garm-reconcile.service; systemctl restart garm-reconcile.service || true")
            controller.wait_until_succeeds("systemctl is-failed garm-reconcile.service", timeout=120)
            controller.succeed(
                "journalctl -u garm-reconcile.service --no-pager | grep -F \"credential 'dotfiles-pat'\" | grep -F 'auth-type'"
            )
            assert gcli("github credentials list --long") and \
                {c["name"]: c for c in gcli("github credentials list --long")}["dotfiles-pat"].get("auth-type") == "pat"
            print("[flip] declaring the PAT credential as an App fails the reconcile by name")

            print("[t_garm_repo_entities] PASS")
          '';
        };
      };
    };
}
