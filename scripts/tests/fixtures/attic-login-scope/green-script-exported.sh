#!/usr/bin/env bash
# GREEN: an exported private configuration, removed by an EXIT trap.
scratch="$(mktemp -d "${TMPDIR:-/tmp}/deploy.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
export XDG_CONFIG_HOME="$scratch/config"
attic login --set-default deploy "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
