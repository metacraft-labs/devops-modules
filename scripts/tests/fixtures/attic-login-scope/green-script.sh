#!/usr/bin/env bash
# GREEN: the accepted script forms. A wrapper function whose body scopes the
# client; a variable-run client with a fixed path under RUNNER_TEMP; an
# exported configuration in a directory an EXIT trap removes; and a $HOME
# netrc that is only tested and read.
credentials="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/attic-credentials.XXXXXXXX")"
attic() {
  nix shell nixpkgs#attic-client -c env XDG_CONFIG_HOME="$credentials/config" attic "$@"
}
attic login --set-default ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
attic push ci /nix/store/x

client="$(nix build --no-link --print-out-paths nixpkgs#attic-client)/bin/attic"
config="$RUNNER_TEMP/attic-config"
trap 'rm -rf "$config"' EXIT
XDG_CONFIG_HOME="$config" "$client" login --set-default pins "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"

user_netrc="$HOME/.config/nix/netrc"
if [[ -f "$user_netrc" ]]; then
  while IFS= read -r line; do printf '%s\n' "$line"; done < "$user_netrc" > "$credentials/netrc"
fi
