#!/usr/bin/env bash
# RED (ALS1): the configuration exported for the script is the home directory's.
export XDG_CONFIG_HOME="$HOME/.config"
attic login --set-default ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
