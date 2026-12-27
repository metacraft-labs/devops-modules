#!/usr/bin/env bash
# RED: a here-document that no line closes. Where its text ends is unclear,
# so it is reported and the lines after it are checked as commands.
set -euo pipefail
cat <<USAGE
usage: publish.sh
nix shell nixpkgs#attic-client -c attic login ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
