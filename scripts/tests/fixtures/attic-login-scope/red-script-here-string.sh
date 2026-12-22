#!/usr/bin/env bash
# RED: `<<<` is a here-string, not a here-document. Read as one, the line
# below would hide the rest of the script, and its unscoped login.
set -euo pipefail
read -r cache <<<ci
nix shell nixpkgs#attic-client -c attic login "$cache" "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
