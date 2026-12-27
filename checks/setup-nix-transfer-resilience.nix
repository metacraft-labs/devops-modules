{ inputs, ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      checks.setup-nix-transfer-resilience =
        pkgs.runCommand "setup-nix-transfer-resilience"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            python3 - <<'PY'
            import re
            from pathlib import Path

            action = Path("${../.github/setup-nix/action.yml}").read_text()

            assert "stalled-download-timeout = 30" in action
            assert "http2 = false" in action
            assert action.index("stalled-download-timeout = 30") < action.index("substituters = ")

            # libcurl charges time QUEUED for a pooled connection against
            # CURLOPT_CONNECTTIMEOUT. connect-timeout = 5 with an 8-slot pool
            # produced "Operation timed out after 5000 milliseconds with 0
            # bytes received" on every transfer queued behind 8 busy NARs, and
            # that disabled cache.nixos.org in production.
            assert "connect-timeout = 5\n" not in action, "connect-timeout = 5 counts connection-queue time; see setup-nix action.yml"
            assert "connect-timeout = 20" in action
            # >= max-substitution-jobs (16) so NAR downloads alone never queue.
            assert "http-connections = 16" in action
            assert "download-attempts = 5" in action
            # A cached "not found" must not outlive the job that saw it on a
            # persistent runner HOME; see the comment in action.yml.
            assert "narinfo-cache-negative-ttl = 0\n" in action

            # fallback stays true by default: with false, Nix rethrows ANY
            # substituter error (5xx/timeout), even for a derivation in no
            # cache. It is an explicit opt-in for jobs that must not build
            # the world.
            assert re.search(r"fallback = \$\{\{ inputs\.fallback == 'false' && 'false' \|\| 'true' \}\}", action)
            fallback_input = re.search(r"\n  fallback:\n(?:    .*\n)+", action)
            assert fallback_input and "default: 'true'" in fallback_input.group(0), "the fallback input must default to 'true'"

            # The probe must not interpolate the attic token (it inspects the
            # netrc instead), and must be handed nix.conf to prune.
            probe_step = action.split("name: Probe binary caches", 1)[1].split("\n    - name:", 1)[0]
            assert "attic-token" not in probe_step
            assert "SETUP_NIX_PROBE_NIX_CONF=" in probe_step

            # nix.conf is written by an UNQUOTED heredoc (it interpolates
            # $HOME): a backtick or $( in a comment there is executed by bash.
            heredoc = action.split('cat << EOF > "$HOME/.config/nix/nix.conf"', 1)[1].split("\n        EOF\n", 1)[0]
            assert "`" not in heredoc and "$(" not in heredoc, "command substitution inside the nix.conf heredoc"

            # The binary-cache preflight runs after nix.conf + netrc are
            # written and before anything substitutes.
            assert action.index("/write-netrc.sh") < action.index("name: Probe binary caches")
            assert action.index("name: Probe binary caches") < action.index("name: Build the Nix DevShell")
            PY
            touch "$out"
          '';

      # Contract suite for probe-substituters.sh: the real script, real curl,
      # a real netrc and a real loopback HTTP origin (no mocks).
      checks.setup-nix-substituter-preflight =
        pkgs.runCommand "setup-nix-substituter-preflight"
          {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.curl
              pkgs.gnugrep
              pkgs.gnused
              pkgs.python3
            ];
          }
          ''
            cp -r ${../.github/setup-nix} setup-nix
            chmod -R u+w setup-nix
            bash setup-nix/tests/probe-substituters-test.sh
            touch "$out"
          '';

      # Contract suite for install-nix-resilience.sh: the DNS wait before the
      # Nix install and the revert before its one retry (stubbed resolver,
      # sleep, sudo and installer; see the test's header).
      checks.setup-nix-install-resilience =
        pkgs.runCommand "setup-nix-install-resilience"
          {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.gnugrep
              pkgs.gnused
            ];
          }
          ''
            cp -r ${../.github/setup-nix} setup-nix
            chmod -R u+w setup-nix
            bash setup-nix/tests/install-nix-resilience-test.sh
            touch "$out"
          '';

      # Contract suite for pinned-nix.sh, shared byte-for-byte with
      # metacraft-github-actions: the pinned Nix tarball is downloaded (real
      # curl over file://), refused unless it hashes as pinned, and the
      # installed Nix must report the pinned version (stubbed nix).
      checks.setup-nix-pinned-nix =
        pkgs.runCommand "setup-nix-pinned-nix"
          {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.curl
              pkgs.diffutils
              pkgs.gnugrep
              pkgs.gnused
            ];
          }
          ''
            cp -r ${../.github/setup-nix} setup-nix
            chmod -R u+w setup-nix
            bash setup-nix/tests/pinned-nix-test.sh
            touch "$out"
          '';

      # Contract suite for read-locked-nix-pin.sh: the Nix pin is read at the
      # metacraft-github-actions revision flake.lock locks, including this
      # repository's own flake.lock, by both of its readers (python3, and
      # nix-instantiate for a runner without python3). The sandbox has no Nix
      # store to talk to; evaluating JSON needs none, so Nix gets a dummy one.
      checks.setup-nix-read-locked-nix-pin =
        pkgs.runCommand "setup-nix-read-locked-nix-pin"
          {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.curl
              pkgs.diffutils
              pkgs.gnugrep
              pkgs.gnused
              pkgs.nix
              pkgs.python3
            ];
          }
          ''
            export HOME="$TMPDIR" NIX_REMOTE=dummy://
            mkdir -p repo/.github
            cp -r ${../.github/setup-nix} repo/.github/setup-nix
            cp ${../flake.lock} repo/flake.lock
            chmod -R u+w repo
            bash repo/.github/setup-nix/tests/read-locked-nix-pin-test.sh
            touch "$out"
          '';

      # setup-nix installs metacraft-github-actions' pins/nix.json at the
      # revision flake.lock locks, runs the nix-installer binary its
      # `installer` object pins (pinned-nix.sh fetch-installer), and builds its
      # fallbacks from its `fleet.nixpkgs` (pinned-nix.sh nixpkgs). A lock on
      # a revision without one of them would fail every job that installs Nix,
      # so fail here instead.
      checks.setup-nix-locked-nix-pin =
        let
          pins = inputs.metacraft-github-actions.pins;
          missing =
            if !(pins ? nix) then
              "pins/nix.json, which setup-nix installs Nix from"
            else if !(pins.nix ? installer && pins.nix.installer ? tag) then
              "'installer' object in pins/nix.json, the nix-installer binary setup-nix runs"
            else if !(pins.nix ? fleet && pins.nix.fleet ? nixpkgs) then
              "'fleet.nixpkgs' in pins/nix.json, the Nixpkgs setup-nix builds its fallbacks from"
            else
              null;
        in
        pkgs.runCommand "setup-nix-locked-nix-pin" { } (
          if missing == null then
            ''
              echo "metacraft-github-actions pins/nix.json: Nix ${pins.nix.version}, nix-installer ${pins.nix.installer.tag}" > "$out"
            ''
          else
            ''
              echo "the locked metacraft-github-actions has no ${missing}; relock it to a revision that has it" >&2
              exit 1
            ''
        );

      # Every step that runs the Nix installer action gives it an empty
      # github-token, so no job token is written to /etc/nix/nix.conf.
      checks.setup-nix-installer-token =
        pkgs.runCommand "setup-nix-installer-token"
          {
            nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ];
          }
          ''
            python3 ${../scripts/tests/test_nix_installer_token.py} ${../.github}
            touch "$out"
          '';

      # The two setup-nix actions (this repo's and metacraft-github-actions')
      # must write the same transfer settings and run the same preflight.
      # Offline half: this repo's action against a fixture of the other's.
      # The live cross-repository half is .github/workflows/setup-nix-alignment.yml.
      checks.setup-nix-alignment =
        pkgs.runCommand "setup-nix-alignment"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            cd ${../.}
            python3 scripts/tests/test_setup_nix_alignment.py
            touch "$out"
          '';

      checks.setup-nix-hosted-disk-reclamation =
        pkgs.runCommand "setup-nix-hosted-disk-reclamation"
          {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.gawk
              pkgs.python3
            ];
          }
          ''
            cd ${../.}
            python3 scripts/tests/test_setup_nix_hosted_disk.py
            touch "$out"
          '';
    };
}
