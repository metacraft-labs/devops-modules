#!/usr/bin/env bash
# RED: `. /dev/stdin` runs its here-document as commands.
set -euo pipefail
. /dev/stdin <<'EOF'
nix shell nixpkgs#attic-client -c attic login ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
EOF
