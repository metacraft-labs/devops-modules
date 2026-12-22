#!/usr/bin/env bash
# RED: a here-document fed to a shell is commands, whatever its delimiter
# and however it is quoted: each Attic client command below is unscoped.
set -euo pipefail
bash <<EOF
nix shell nixpkgs#attic-client -c attic login ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
EOF
ssh runner <<-'REMOTE'
	nix shell nixpkgs#attic-client -c attic push ci ./result
	REMOTE
sh -s <<"SCRIPT"
nix shell nixpkgs#attic-client -c attic use ci
SCRIPT
