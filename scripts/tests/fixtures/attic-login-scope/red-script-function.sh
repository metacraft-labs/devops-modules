#!/usr/bin/env bash
# RED (ALS1): the `attic` wrapper function sets no private configuration.
attic() {
  nix shell nixpkgs#attic-client -c attic "$@"
}
attic login --set-default ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
