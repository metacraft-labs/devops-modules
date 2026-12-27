#!/usr/bin/env bash
# RED (ALS1, ALS2): a `local -a` client array that sets no private configuration.
push_closure() {
  local -a attic=(nix shell nixpkgs#attic-client -c attic)
  "${attic[@]}" login --set-default ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
  "${attic[@]}" push ci "$1"
}
