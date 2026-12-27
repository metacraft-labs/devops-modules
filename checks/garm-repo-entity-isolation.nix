top@{ ... }:
{
  # gate: t_garm_repo_entity_isolation
  #
  # A repository entity's credential is the operator's own secret, sealed and
  # rotated apart from the organisations' App keys. A bad one must cost that
  # entity, not the controller. This gate declares one healthy organisation,
  # one healthy repository entity and seven broken ones, and proves:
  #
  #  (A1) garm.service starts, and the organisation and the healthy entity
  #       converge, although credentials used only by repository entities are
  #       MISSING (PAT and App), EMPTY, MALFORMED (PAT and App), an App key in
  #       PKCS#8 form, or REFUSED by garm-cli (a PKCS#8 body relabelled as
  #       PKCS#1: openssl reads it, and x509.ParsePKCS1PrivateKey does not).
  #  (A2) each broken credential is visible on its own: its staging unit
  #       `garm-credential-<name>` is failed (missing, empty, malformed,
  #       PKCS#8), or the reconcile names it in its ERROR summary (refused),
  #       and the reconcile unit ends failed with exit status 3, the
  #       "declaration error, do not retry" status, because no retry can fix
  #       any of them. No staged copy is left behind.
  #  (A3) the organisations' fail-closed posture is unchanged: an App
  #       credential an organisation uses (here also used by a repository) is
  #       still a garm.service LoadCredential and AssertPathExists source, and
  #       no repository-only credential is.
  #  (A4) recovery is per entity: sealing the missing PAT and re-running the
  #       reconcile registers that credential, its repository and its pool,
  #       with no garm.service restart.
  #  (A5) a bad rotation of a working credential fails its staging unit and
  #       removes the staged copy, while GARM keeps the credential it last
  #       accepted and the entity keeps its pools; restoring it recovers.
  #  (A6) no secret content (the PATs, the key bodies) reaches the journal,
  #       checked after every step above.
  #  (B)  retiring: the healthy entity's pools declared `enabled = false`
  #       are updated IN PLACE (same pool ids, disabled, caps unchanged), the
  #       repository and its credential stay, and the reconcile reports each
  #       disabled pool's drain state (log line + drain-status.json). A pool
  #       whose declaration is removed while it is still enabled (the trap,
  #       with pruneUnmanaged off) is named on every run.
  #
  # Real GitHub cannot be reached hermetically: the shared pool-gate mock
  # (checks/garm-pools-mock-github.py) answers the management API.
  # Credential, repository and pool registration are GARM DB operations that
  # do not call GitHub, so the mock only keeps the pool managers' polls happy.
  #
  # garm-reconcile's Restart=on-failure is turned off in this VM, and only
  # here: the reconcile is EXPECTED to end failed (seven broken entities), and
  # automatic re-runs would race the assertions that read its journal. Every
  # run the test needs it starts itself.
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

      # PKCS#1 ("BEGIN RSA PRIVATE KEY"), the form GARM accepts.
      goodPem = pkgs.runCommand "garm-iso-good.pem" { nativeBuildInputs = [ pkgs.openssl ]; } ''
        openssl genrsa -traditional 2048 > $out
      '';
      # PKCS#8 ("BEGIN PRIVATE KEY"): a well-formed RSA key that GARM's
      # credential validation (x509.ParsePKCS1PrivateKey) rejects.
      pkcs8Pem = pkgs.runCommand "garm-iso-pkcs8.pem" { nativeBuildInputs = [ pkgs.openssl ]; } ''
        openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 > $out
      '';
      # The same PKCS#8 body under the PKCS#1 label: openssl still reads it,
      # so the staging unit passes it, and garm-cli refuses it at `add`.
      relabelledPem = pkgs.runCommand "garm-iso-relabelled.pem" { } ''
        sed -e 's/BEGIN PRIVATE KEY/BEGIN RSA PRIVATE KEY/' -e 's/END PRIVATE KEY/END RSA PRIVATE KEY/' \
          ${pkcs8Pem} > $out
      '';

      # Fake secrets written at boot (the agenix stand-in), each a distinct
      # marker so the journal check can look for every one of them.
      dir = "/run/garm-test";
      goodPat = "ghp_isoGoodToken000000000000000000000000";
      latePat = "ghp_isoLateToken000000000000000000000000";
      malformedPat = "ghp_iso;Malformed!token";
      malformedPem = "-----BEGIN RSA PRIVATE KEY-----\nisoMalformedKeyMaterial\n-----END RSA PRIVATE KEY-----";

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

      # One explicit linux pool on m3 under repository REPO.
      repoPool = repo: cred: {
        provider = "m3";
        inherit repo;
        credentials = cred;
        osType = "linux";
        labels = [
          "self-hosted"
          "linux"
          "x64"
        ];
        maxRunners = 1;
      };

      # The seven broken repository entities: name -> credential.
      broken = {
        missing-pat = {
          authType = "pat";
          tokenFile = "${dir}/missing-pat";
        };
        empty-pat = {
          authType = "pat";
          tokenFile = "${dir}/empty-pat";
        };
        malformed-pat = {
          authType = "pat";
          tokenFile = "${dir}/malformed-pat";
        };
        missing-app = {
          appId = 501;
          installationId = 601;
          appKeyFile = "${dir}/missing-app.pem";
        };
        malformed-app = {
          appId = 502;
          installationId = 602;
          appKeyFile = "${dir}/malformed-app.pem";
        };
        pkcs8-app = {
          appId = 503;
          installationId = 603;
          appKeyFile = "${dir}/pkcs8-app.pem";
        };
        relabelled-app = {
          appId = 504;
          installationId = 604;
          appKeyFile = "${dir}/relabelled-app.pem";
        };
      };
      # Broken at staging (the unit fails) vs refused by garm-cli (the reconcile).
      stagingBroken = [
        "missing-pat"
        "empty-pat"
        "malformed-pat"
        "missing-app"
        "malformed-app"
        "pkcs8-app"
      ];

      dotfilesPools = enabled: {
        dotfiles-linux = repoPool "zah/dotfiles" "dotfiles-pat" // {
          inherit enabled;
        };
      };
      # Every explicit pool: the org's, an App-backed repository on the org's
      # App, the healthy entity's (enabled or retiring) and one per broken
      # entity.
      allPools =
        dotfilesEnabled:
        {
          org-linux = repoPool "" "mcl-app" // {
            org = "metacraft-labs";
          };
          app-backed-linux = repoPool "zah/app-backed" "mcl-app";
        }
        // dotfilesPools dotfilesEnabled
        // lib.mapAttrs (n: _: repoPool "zah/${n}" n) broken;
      dotfilesCapabilityPool = enabled: {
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
        inherit enabled;
      };
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_garm_repo_entity_isolation = pkgs.testers.nixosTest {
          name = "t_garm_repo_entity_isolation";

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

              # The fake secret sources, written before garm starts. Missing
              # ones are deliberately not written.
              systemd.services.seed-secrets = {
                wantedBy = [ "multi-user.target" ];
                before = [ "garm.service" ];
                requiredBy = [ "garm.service" ];
                serviceConfig.Type = "oneshot";
                serviceConfig.RemainAfterExit = true;
                script = ''
                  install -d -m 0700 ${dir}
                  printf '%s\n' '${goodPat}' > ${dir}/dotfiles-pat
                  printf '\n  \n' > ${dir}/empty-pat
                  printf '%s\n' '${malformedPat}' > ${dir}/malformed-pat
                  printf '%b\n' '${malformedPem}' > ${dir}/malformed-app.pem
                  cat ${pkcs8Pem} > ${dir}/pkcs8-app.pem
                  cat ${relabelledPem} > ${dir}/relabelled-app.pem
                  chmod 0400 ${dir}/*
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

              # See the header: the test starts every reconcile run itself.
              systemd.services.garm-reconcile.serviceConfig.Restart = lib.mkForce "no";

              # (B) the healthy entity, retiring: its pools stay declared but
              # disabled.
              specialisation.retiring.configuration.services.garm = {
                # app-backed-linux is dropped while still enabled: the trap
                # the drain report exists for, which the reconcile must name.
                pools = lib.mkForce (removeAttrs (allPools false) [ "app-backed-linux" ]);
                capabilityPools = lib.mkForce { zah-dotfiles-linux = dotfilesCapabilityPool false; };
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

                # mcl-app is the organisations' App, used by an org AND by a
                # repository, so it is NOT repository-only and keeps the fatal
                # path. Every other credential is repository-only.
                github = {
                  mcl-app = {
                    appId = 111;
                    installationId = 222;
                    appKeyFile = goodPem;
                  };
                  dotfiles-pat = {
                    authType = "pat";
                    tokenFile = "${dir}/dotfiles-pat";
                  };
                }
                // broken;

                providers.hms = dummyProvider manifest;
                providers.m3 = dummyProvider null;

                pools = allPools true;

                capabilityPools.zah-dotfiles-linux = dotfilesCapabilityPool true;
              };
            };

          testScript =
            { nodes, ... }:
            let
              garmUnit = nodes.controller.systemd.services.garm;
              asserted = garmUnit.unitConfig.AssertPathExists or [ ];
              loaded = garmUnit.serviceConfig.LoadCredential or [ ];
              repoOnlySources = [
                "${dir}/dotfiles-pat"
              ]
              ++ map (n: toString (broken.${n}.tokenFile or broken.${n}.appKeyFile)) (lib.attrNames broken);
            in
            ''
              import json as J

              DIR = "${dir}"
              STAGING_BROKEN = ${builtins.toJSON stagingBroken}
              SECRETS = ${
                builtins.toJSON [
                  goodPat
                  latePat
                  malformedPat
                  "isoMalformedKeyMaterial"
                ]
              }

              # --- (A3) evaluated: the org credential keeps the fatal path ---
              asserted = ${builtins.toJSON asserted}
              loaded = ${builtins.toJSON loaded}
              repo_only = ${builtins.toJSON repoOnlySources}
              assert "${toString goodPem}" in asserted, f"the org App key must stay asserted: {asserted}"
              assert any(l.startswith("app-key-mcl-app:") for l in loaded), f"the org App key must stay loaded: {loaded}"
              for src in repo_only:
                  assert src not in asserted, f"repository-only source {src} is a garm.service assertion: {asserted}"
                  assert not any(l.endswith(":" + src) for l in loaded), f"repository-only source {src} is loaded by garm.service: {loaded}"
              print("[A3] org credential asserted + loaded by garm.service; no repository-only source is")

              start_all()
              controller.wait_for_unit("garm.service")
              controller.wait_for_open_port(9997)

              def wait_reconcile():
                  controller.wait_until_succeeds(
                      "s=$(systemctl show -p ActiveState --value garm-reconcile.service); "
                      "test \"$s\" = failed -o \"$s\" = active",
                      timeout=240,
                  )

              def rerun():
                  # A blocking restart returns when the oneshot has finished
                  # (non-zero when it failed, which the broken entities make it).
                  controller.execute("systemctl reset-failed garm-reconcile.service; "
                                     "timeout 240 systemctl restart garm-reconcile.service")
                  wait_reconcile()

              wait_reconcile()
              # Vacuity guard: the reconcile reached its epilogue.
              controller.succeed("journalctl -u garm-reconcile.service --no-pager | grep -F 'RECONCILE FINISHED WITH'")

              def gcli(args):
                  return J.loads(controller.succeed(
                      f"sudo -u garm env HOME=/var/lib/garm garm-cli --format json {args}"
                  ))

              def journal(unit):
                  return controller.succeed(f"journalctl -u {unit} --no-pager")

              # (A6) The PATs, and one body line of each real key, never reach
              # the journal. Run after every step.
              KEY_LINES = [controller.succeed(f"sed -n 2p {k}").strip()
                           for k in ["${goodPem}", "${pkcs8Pem}"]]
              assert all(len(l) > 40 for l in KEY_LINES), "key body lines not read"
              def no_leak(step):
                  alljournal = controller.succeed("journalctl --no-pager")
                  # Anti-vacuity: the journal holds this run's reconcile output.
                  assert "RECONCILE FINISHED WITH" in alljournal
                  for s in SECRETS + KEY_LINES:
                      assert s not in alljournal, f"secret content reached the journal by {step}"

              # --- (A1) the controller and the healthy entities converged ------
              controller.succeed("systemctl is-active garm.service")
              creds = {c["name"]: c for c in gcli("github credentials list --long")}
              assert {"mcl-app", "dotfiles-pat"} <= set(creds), f"credentials: {sorted(creds)}"
              assert not set(creds) & set(${builtins.toJSON (lib.attrNames broken)}), f"credentials: {sorted(creds)}"
              repos = {f"{r['owner']}/{r['name']}": r for r in gcli("repository list")}
              assert set(repos) == {"zah/dotfiles", "zah/app-backed"}, f"repos: {sorted(repos)}"
              orgs = [o for o in gcli("organization list") if o.get("name") == "metacraft-labs"]
              assert len(orgs) == 1, f"orgs: {orgs}"
              assert len(gcli(f"pool list --org {orgs[0]['id']}")) == 1
              rid = repos["zah/dotfiles"]["id"]
              before = {p["id"]: p for p in gcli(f"pool list --repo {rid}")}
              assert len(before) == 2, f"zah/dotfiles pools: {before}"
              # GARM omits a false `enabled` (json:"enabled,omitempty" in its
              # params), so "enabled" is the key present and true, and
              # "disabled" is the key absent or false.
              assert all(p.get("enabled") is True for p in before.values()), before
              print("[A1] garm up; org, zah/dotfiles and zah/app-backed converged beside seven broken entities")

              # --- (A2) each broken credential is visible on its own -----------
              controller.succeed("systemctl is-failed garm-reconcile.service")
              rj = journal("garm-reconcile.service")
              for n in STAGING_BROKEN:
                  controller.succeed(f"systemctl is-failed garm-credential-{n}.service")
                  assert f"credential '{n}' NOT converged" in rj, f"reconcile does not name {n}"
              sj = {n: journal(f"garm-credential-{n}.service") for n in STAGING_BROKEN}
              assert "does not exist" in sj["missing-pat"] and "does not exist" in sj["missing-app"], sj
              assert "is empty" in sj["empty-pat"], sj["empty-pat"]
              assert "malformed" in sj["malformed-pat"] and "malformed" in sj["malformed-app"], sj
              assert "not a PKCS#1 RSA key" in sj["pkcs8-app"], sj["pkcs8-app"]
              controller.succeed("test \"$(systemctl show -p Result --value garm-credential-relabelled-app.service)\" = success")
              refused = [l for l in rj.splitlines() if "credential 'relabelled-app' NOT converged at stage 'add'" in l]
              assert refused, "the garm-cli refusal is not named"
              assert any("[declaration error]" in l for l in refused), refused
              assert "repo 'zah/relabelled-app' NOT converged" in rj, "the refused entity's repository is not named"
              # The repositories and pools that cannot exist without a refused
              # credential are classified BY CAUSE: not attempted, and marked
              # as following from it (not left to read as a transient 400).
              for n in STAGING_BROKEN + ["relabelled-app"]:
                  repo_lines = [l for l in rj.splitlines() if f"repo 'zah/{n}' NOT converged at stage 'add'" in l]
                  assert repo_lines and all("[follows from an earlier failure]" in l and "not created" in l
                                            for l in repo_lines), (n, repo_lines)
                  pool_lines = [l for l in rj.splitlines() if f"pool '{n}' NOT converged at stage 'entity'" in l]
                  assert pool_lines and all("[follows from an earlier failure]" in l for l in pool_lines), (n, pool_lines)
              assert "CreateRepo" not in rj, "a repository add was attempted without its credential"
              # Every tool the reconcile calls is on its PATH.
              assert "command not found" not in rj and "required command" not in rj, "a tool is missing"
              # Every failure is one a retry cannot fix: exit 3, no restart loop.
              status = controller.succeed("systemctl show -p ExecMainStatus --value garm-reconcile.service").strip()
              assert status == "3", f"reconcile exit status {status}, expected 3 (declaration errors only)"
              for n in STAGING_BROKEN:
                  u = n.replace('-', '_')
                  controller.fail(f"test -e /var/lib/garm/pat-token-{u}.secret -o -e /var/lib/garm/app-key-{u}.pem")
                  # A refused SOURCE leaves the defect marker the reconcile reads.
                  controller.succeed(f"test -e /var/lib/garm/credential-defect-{u}")
              # Anti-vacuity for the lines above: the healthy staged copy exists.
              controller.succeed("test \"$(stat -c '%a %U' /var/lib/garm/pat-token-dotfiles_pat.secret)\" = '600 garm'")
              no_leak("A2")
              print("[A2] six staging units failed, the relabelled key refused by garm-cli; exit 3; nothing leaked")

              # --- (A4) sealing the missing PAT recovers that entity only -------
              garm_pid = controller.succeed("systemctl show -p MainPID --value garm.service").strip()
              controller.succeed(f"printf '%s\\n' '${latePat}' > {DIR}/missing-pat && chmod 0400 {DIR}/missing-pat")
              rerun()
              controller.succeed("test \"$(systemctl show -p Result --value garm-credential-missing-pat.service)\" = success")
              assert "missing-pat" in {c["name"] for c in gcli("github credentials list")}
              repos = {f"{r['owner']}/{r['name']}": r for r in gcli("repository list")}
              assert "zah/missing-pat" in repos, f"repos: {sorted(repos)}"
              assert len(gcli(f"pool list --repo {repos['zah/missing-pat']['id']}")) == 1
              assert garm_pid == controller.succeed("systemctl show -p MainPID --value garm.service").strip(), \
                  "recovery restarted garm.service"
              no_leak("A4")
              print("[A4] the sealed PAT registered its credential, repository and pool; garm.service untouched")

              # --- (A5) a bad rotation: the old credential stays in GARM --------
              staged = "/var/lib/garm/pat-token-dotfiles_pat.secret"
              controller.succeed(f"printf '%s\\n' '${malformedPat}' > {DIR}/dotfiles-pat")
              rerun()
              controller.succeed("systemctl is-failed garm-credential-dotfiles-pat.service")
              assert "malformed" in journal("garm-credential-dotfiles-pat.service")
              controller.fail(f"test -e {staged}")
              # The source itself is bad: the defect marker says so, and with
              # every failure permanent the run is not retried.
              controller.succeed("test -e /var/lib/garm/credential-defect-dotfiles_pat")
              status = controller.succeed("systemctl show -p ExecMainStatus --value garm-reconcile.service").strip()
              assert status == "3", f"reconcile exit status {status} after a malformed rotation, expected 3"
              assert "dotfiles-pat" in {c["name"] for c in gcli("github credentials list")}
              assert set(before) <= {p["id"] for p in gcli(f"pool list --repo {rid}")}, "the entity lost its pools"
              assert len(gcli(f"pool list --org {orgs[0]['id']}")) == 1
              controller.succeed(f"printf '%s\\n' '${goodPat}' > {DIR}/dotfiles-pat")
              rerun()
              controller.succeed("test \"$(systemctl show -p Result --value garm-credential-dotfiles-pat.service)\" = success")
              controller.succeed(f"test \"$(stat -c '%a %U' {staged})\" = '600 garm'")
              controller.fail("test -e /var/lib/garm/credential-defect-dotfiles_pat")
              no_leak("A5")
              print("[A5] a bad rotation removed the staged copy and kept GARM's credential; restoring it recovered")

              # --- (A5b) a TRANSIENT failure among the permanent ones -----------
              # A source that cannot be read for a reason a retry may fix (here
              # a directory: the read fails, the ERR path runs) leaves no defect
              # marker. Beside the seven permanent failures, it must still make
              # the run retryable: exit 1, not 3. Follow-on tags and permanent
              # neighbours must not hide it.
              controller.succeed(f"rm -f {DIR}/dotfiles-pat && mkdir {DIR}/dotfiles-pat")
              rerun()
              controller.succeed("systemctl is-failed garm-credential-dotfiles-pat.service")
              assert "staging failed unexpectedly" in journal("garm-credential-dotfiles-pat.service")
              controller.fail("test -e /var/lib/garm/credential-defect-dotfiles_pat")
              # Only this run's lines: the previous run logged the same
              # credential as a declaration error.
              inv = controller.succeed("systemctl show -p InvocationID --value garm-reconcile.service").strip()
              assert inv, "no invocation id"
              rj = controller.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={inv} --no-pager")
              assert "RECONCILE FINISHED WITH" in rj, "this run's journal is empty"
              tline = [l for l in rj.splitlines() if "credential 'dotfiles-pat' NOT converged" in l]
              assert tline and not any("[declaration error]" in l for l in tline), tline
              status = controller.succeed("systemctl show -p ExecMainStatus --value garm-reconcile.service").strip()
              assert status == "1", f"reconcile exit status {status} with a transient failure, expected 1"
              controller.succeed(f"rmdir {DIR}/dotfiles-pat && printf '%s\\n' '${goodPat}' > {DIR}/dotfiles-pat")
              rerun()
              controller.succeed("test \"$(systemctl show -p Result --value garm-credential-dotfiles-pat.service)\" = success")
              status = controller.succeed("systemctl show -p ExecMainStatus --value garm-reconcile.service").strip()
              assert status == "3", f"reconcile exit status {status} after recovery, expected 3 (only the remaining broken entities)"
              no_leak("A5b")
              print("[A5b] a transient credential failure among permanent ones keeps the run retryable (exit 1)")

              # --- (B) retiring: disabled in place, drain reported --------------
              rc, out = controller.execute("/run/booted-system/specialisation/retiring/bin/switch-to-configuration test 2>&1")
              assert rc in (0, 4), f"activation failed (rc={rc}):\n{out}"
              controller.wait_for_open_port(9997)
              rerun()
              after = {p["id"]: p for p in gcli(f"pool list --repo {rid}")}
              assert set(after) == set(before), f"retiring must update the pools in place: {set(before)} -> {set(after)}"
              for pid, p in after.items():
                  assert before[pid].get("enabled") is True, before[pid]
                  assert p.get("enabled", False) is False, f"pool {pid} still enabled: {p}"
                  assert p.get("max_runners") == before[pid].get("max_runners"), (before[pid], p)
              assert "zah/dotfiles" in {f"{r['owner']}/{r['name']}" for r in gcli("repository list")}
              assert "dotfiles-pat" in {c["name"] for c in gcli("github credentials list")}
              rj = journal("garm-reconcile.service")
              for pid in after:
                  assert f"(id={pid}) is disabled and drained (0 runners)" in rj, f"no drain report for {pid}"
              report = J.loads(controller.succeed("cat /var/lib/garm/drain-status.json"))
              assert report.get("generatedAt"), report
              drain = report["pools"]
              mine = {v["id"]: v for v in drain.values() if v["id"] in after}
              assert set(mine) == set(after), drain
              assert all(v["runners"] == 0 and v["busy"] == 0 and v["notBusy"] == [] and v["deleting"] == []
                         for v in mine.values()), drain
              # The undeclared-but-enabled pool is named, with its id.
              ab = {f"{r['owner']}/{r['name']}": r for r in gcli("repository list")}["zah/app-backed"]["id"]
              ab_pool = gcli(f"pool list --repo {ab}")[0]
              assert ab_pool.get("enabled") is True, ab_pool
              assert f"pool 'app-backed-linux' (id={ab_pool['id']}) is no longer declared but is still ENABLED" in rj, \
                  "the undeclared enabled pool is not reported"
              undeclared = [l for l in rj.splitlines() if "no longer declared" in l]
              assert not any("dotfiles" in l for l in undeclared), \
                  f"a declared (disabled) pool was reported as undeclared: {undeclared}"
              # Anti-vacuity: an enabled pool is not reported as draining.
              assert not any(v["id"] in {p["id"] for p in gcli(f"pool list --org {orgs[0]['id']}")} for v in drain.values()), drain
              no_leak("B")
              print("[B] zah/dotfiles pools disabled in place, repository + credential kept, drain reported")

              print("[t_garm_repo_entity_isolation] PASS")
            '';
        };
      };
    };
}
