#!/usr/bin/env bash
# RED (ALS3): the login is scoped, but the token is written to a netrc in $HOME.
config="$(mktemp -d "$RUNNER_TEMP/attic-config.XXXXXXXX")"
XDG_CONFIG_HOME="$config" attic login --set-default ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
nix_netrc="$HOME/.config/nix/netrc"
printf 'machine cache password %s\n' "$ATTIC_TOKEN" > "$nix_netrc"
