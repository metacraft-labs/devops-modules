_top@{ ... }:
{
  # Runner-Fleet-Capability-Pools-And-Remote-Driving gate: t_fleet_alert_routing.
  #
  # Proves the fleet Alertmanager routing (../modules/alertmanager-fleet-routing)
  # is VALID and honours the severity/component ROUTING CONTRACT that the RE1
  # alert rules stamp onto every alert — WITHOUT the infra repo. It renders the
  # default config (packages.fleet-alertmanager-config), then runs:
  #
  #   amtool check-config          — the config parses + is structurally valid.
  #   amtool config routes test    — a `severity=critical,component=garm-fleet`
  #                                  alert routes to the PAGER receiver, and a
  #                                  `severity=warning,component=garm-fleet` alert
  #                                  routes to the CI-ops receiver.
  #
  # This is the amtool analogue of the promtool contract the RE1 rule gate
  # (fleet-alerting.nix) uses: the file amtool replays is the exact file the host
  # deploys, because both come from the pure ../modules/alertmanager-fleet-routing/
  # config.nix.
  #
  # COPY ROUTES (case `t_fleet_alert_routing_manager_copy_route`). A third render
  # (packages.fleet-alertmanager-config-copy) carries one catch-all `copyRoutes`
  # entry. The check asserts where it renders (after the dead-man route, before
  # the `component` subtree, `continue: true` even when the caller asked for
  # false), that a fleet alert reaches the copy receiver AND its usual one, and
  # that the Watchdog reaches the dead-man receiver alone. Its negative controls:
  # the default and dead-man renders (no copy routes) must equal, byte for byte,
  # the renders committed in ./fixtures/alertmanager-routing/ from before copy
  # routes existed; and with the copy route's `continue` flipped to false the
  # same replay must FAIL, so the routing assertion can fail at all. To update
  # the fixtures after an INTENDED change to the default tree:
  #   nix build .#fleet-alertmanager-config && cp result checks/fixtures/alertmanager-routing/default.yml
  #   nix build .#fleet-alertmanager-config-deadman && cp result checks/fixtures/alertmanager-routing/deadman.yml
  perSystem =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      amConfig = config.packages.fleet-alertmanager-config;
      amConfigDeadman = config.packages.fleet-alertmanager-config-deadman;
      amConfigCopy = config.packages.fleet-alertmanager-config-copy;
      amtool = "${pkgs.prometheus-alertmanager}/bin/amtool";

      # The renders from before `copyRoutes` existed (see the header).
      goldenDefault = ./fixtures/alertmanager-routing/default.yml;
      goldenDeadman = ./fixtures/alertmanager-routing/deadman.yml;

      # A caller that asks for `continue = false` on a copy route still gets
      # `continue: true`: a copy route that stopped would swallow every alert
      # it matches and nothing would page.
      forcedContinue = pkgs.writeText "copy-route-forced-continue.json" (
        builtins.toJSON
          (import ../modules/alertmanager-fleet-routing/config.nix {
            inherit lib;
            deadManReceiver = "deadmanswitch";
            copyRoutes = [
              {
                receiver = "copy";
                continue = false;
              }
            ];
          }).route.routes
      );
    in
    {
      checks.t_fleet_alert_routing =
        pkgs.runCommand "t_fleet_alert_routing"
          {
            nativeBuildInputs = [
              pkgs.prometheus-alertmanager
              pkgs.diffutils
              pkgs.jq
              pkgs.yq-go
            ];
          }
          ''
            set -euo pipefail
            fail() { echo "[t_fleet_alert_routing][FAIL] $1" >&2; exit 1; }

            cp ${amConfig} alertmanager.yml

            echo "[t_fleet_alert_routing] amtool check-config"
            ${amtool} check-config alertmanager.yml \
              || fail "amtool check-config rejected the rendered routing config"

            route_for() {
              # `amtool config routes test` prints the matched receiver name.
              ${amtool} config routes test --config.file alertmanager.yml "$@" | tr -d '[:space:]'
            }

            echo "[t_fleet_alert_routing] critical,garm-fleet -> pager"
            crit=$(route_for severity=critical component=garm-fleet)
            [ "$crit" = "pager" ] \
              || fail "severity=critical,component=garm-fleet routed to '$crit', expected 'pager'"

            echo "[t_fleet_alert_routing] warning,garm-fleet -> ci-ops"
            warn=$(route_for severity=warning component=garm-fleet)
            [ "$warn" = "ci-ops" ] \
              || fail "severity=warning,component=garm-fleet routed to '$warn', expected 'ci-ops'"

            # A plain critical (any component) must still page — the severity
            # catch-all below the fleet subtree.
            echo "[t_fleet_alert_routing] critical,other -> pager (severity catch-all)"
            other=$(route_for severity=critical component=other)
            [ "$other" = "pager" ] \
              || fail "severity=critical,component=other routed to '$other', expected 'pager'"

            # ── Dead-man's-switch render: the Watchdog must route to the
            # dedicated off-host heartbeat receiver, and enabling it must NOT
            # divert the ordinary severity buckets. ──
            cp ${amConfigDeadman} alertmanager-deadman.yml
            echo "[t_fleet_alert_routing] deadman render: amtool check-config"
            ${amtool} check-config alertmanager-deadman.yml \
              || fail "amtool check-config rejected the dead-man routing config"

            route_dm() {
              ${amtool} config routes test --config.file alertmanager-deadman.yml "$@" | tr -d '[:space:]'
            }

            echo "[t_fleet_alert_routing] Watchdog -> deadmanswitch"
            wd=$(route_dm alertname=Watchdog severity=none)
            [ "$wd" = "deadmanswitch" ] \
              || fail "Watchdog routed to '$wd', expected 'deadmanswitch'"

            echo "[t_fleet_alert_routing] deadman render: critical,garm-fleet still -> pager"
            dmcrit=$(route_dm severity=critical component=garm-fleet)
            [ "$dmcrit" = "pager" ] \
              || fail "with dead-man route, critical routed to '$dmcrit', expected 'pager'"

            # ── Copy routes: t_fleet_alert_routing_manager_copy_route ──
            # Negative control first: without copy routes the tree is the one
            # rendered before they existed, byte for byte.
            echo "[t_fleet_alert_routing_manager_copy_route] no copyRoutes: default and dead-man renders equal the fixtures"
            diff -u ${goldenDefault} alertmanager.yml \
              || fail "the default render (no copyRoutes) differs from checks/fixtures/alertmanager-routing/default.yml"
            diff -u ${goldenDeadman} alertmanager-deadman.yml \
              || fail "the dead-man render (no copyRoutes) differs from checks/fixtures/alertmanager-routing/deadman.yml"

            cp ${amConfigCopy} alertmanager-copy.yml
            echo "[t_fleet_alert_routing_manager_copy_route] copy render: amtool check-config"
            ${amtool} check-config alertmanager-copy.yml \
              || fail "amtool check-config rejected the copy-route routing config"

            echo "[t_fleet_alert_routing_manager_copy_route] order: dead-man, copy (continue: true), component subtree"
            [ "$(yq '.route.routes[0].receiver' alertmanager-copy.yml)" = deadmanswitch ] \
              || fail "the first route is not the dead-man route"
            [ "$(yq '.route.routes[1].receiver' alertmanager-copy.yml)" = copy ] \
              || fail "the second route is not the copy route"
            [ "$(yq '.route.routes[1].continue' alertmanager-copy.yml)" = true ] \
              || fail "the copy route does not continue"
            [ "$(yq '.route.routes[2].matchers[0]' alertmanager-copy.yml)" = 'component="garm-fleet"' ] \
              || fail "the third route is not the component subtree"
            [ "$(jq '.[1].continue' ${forcedContinue})" = true ] \
              || fail "a copy route given continue = false rendered without continue: true"

            route_cp() {
              ${amtool} config routes test --config.file "$1" "''${@:2}" | tr -d '[:space:]'
            }
            expect_cp() { # expect_cp WANT label=value...
              local want=$1; shift
              got=$(route_cp alertmanager-copy.yml "$@")
              [ "$got" = "$want" ] || fail "copy render: $* routed to '$got', expected '$want'"
            }
            echo "[t_fleet_alert_routing_manager_copy_route] critical,garm-fleet -> copy + pager"
            expect_cp copy,pager severity=critical component=garm-fleet
            echo "[t_fleet_alert_routing_manager_copy_route] warning,garm-fleet -> copy + ci-ops"
            expect_cp copy,ci-ops severity=warning component=garm-fleet
            echo "[t_fleet_alert_routing_manager_copy_route] critical,other -> copy + pager"
            expect_cp copy,pager severity=critical component=other
            echo "[t_fleet_alert_routing_manager_copy_route] Watchdog -> deadmanswitch only"
            expect_cp deadmanswitch alertname=Watchdog severity=none component=garm-fleet

            # A routing assertion that cannot fail proves nothing: with the copy
            # route's `continue` flipped, the fleet alert stops at the copy
            # receiver, and the replay above must notice.
            echo "[t_fleet_alert_routing_manager_copy_route] negative control: continue false loses the pager"
            yq '.route.routes[1].continue = false' alertmanager-copy.yml > alertmanager-copy-stops.yml
            stops=$(route_cp alertmanager-copy-stops.yml severity=critical component=garm-fleet)
            [ "$stops" != copy,pager ] \
              || fail "with the copy route's continue false the replay still reports copy,pager"

            echo "[t_fleet_alert_routing][PASS] config valid; critical->pager, warning->ci-ops, Watchdog->deadmanswitch as contracted; copy routes continue to the usual receivers"
            touch $out
          '';
    };
}
