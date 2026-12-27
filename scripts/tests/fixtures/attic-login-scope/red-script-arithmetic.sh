#!/usr/bin/env bash
# RED: `<<` inside `$((...))` is a shift, not a here-document. Read as one,
# the line below would hide the rest of the script, and its unscoped login.
set -euo pipefail
jobs=$((1<<2))
nix shell nixpkgs#attic-client -c attic login ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
nix shell nixpkgs#attic-client -c attic push --jobs "$jobs" ci ./result
