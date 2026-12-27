#!/usr/bin/env bash
# RED (ALS1): the client run through a variable, without a private configuration.
attic="$(nix build --no-link --print-out-paths nixpkgs#attic-client)/bin/attic"
"$attic" login --set-default release "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
