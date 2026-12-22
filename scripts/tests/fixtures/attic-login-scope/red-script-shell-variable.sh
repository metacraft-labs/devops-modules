#!/usr/bin/env bash
# RED: a here-document fed to a shell named by a variable is commands.
set -euo pipefail
"$SHELL" <<EOF
nix shell nixpkgs#attic-client -c attic login ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
EOF
