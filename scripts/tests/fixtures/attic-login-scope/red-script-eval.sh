#!/usr/bin/env bash
# RED: `eval "$(cat)"` runs its here-document as commands.
set -euo pipefail
eval "$(cat)" <<EOF
nix shell nixpkgs#attic-client -c attic login ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
EOF
