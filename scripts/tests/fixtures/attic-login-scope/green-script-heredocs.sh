#!/usr/bin/env bash
# GREEN: here-strings, shifts and here-documents of text open nothing to
# check; a here-document fed to a shell is checked, and is scoped here.
set -euo pipefail
attic_config="$(mktemp -d "$RUNNER_TEMP/attic-config.XXXXXXXX")"
read -r cache <<<ci
jobs=$((1 << 2))
cat <<'TEXT'
To publish by hand: attic login ci <endpoint> <token>, then attic push ci <path>.
TEXT
python3 - <<'PY'
print("attic login is not run here")
PY
bash <<EOF
env XDG_CONFIG_HOME="$attic_config" nix shell nixpkgs#attic-client -c attic login ci "\$ATTIC_ENDPOINT" "\$ATTIC_TOKEN"
EOF
env XDG_CONFIG_HOME="$attic_config" nix shell nixpkgs#attic-client -c attic push --jobs "$jobs" "$cache" ./result
