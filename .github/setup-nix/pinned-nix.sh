#!/usr/bin/env bash
# Install the organisation's pinned Nix rather than the one the installer
# release happens to bundle.
#
# nix-installer-action downloads the newest stable nix-installer, and that
# binary installs the upstream Nix compiled into it: 2.35.6 from installer
# v3.24.3, 2.36.0 from v3.24.5, moving whenever the installer is released.
# The fleet runs one Nix, and pins/nix.json of
# metacraft-labs/metacraft-github-actions records it: its version, and the
# SHA-256 of the upstream binary tarball for each system. This script reads
# that file and hands the installer the verified tarball (its
# `nix-package-url` input), so a job installs that Nix and no other. The
# installer binary, which runs as root, is pinned the same way (`installer`:
# a release tag and a SHA-256 per system) and handed to the action as
# `local-root`, so the action runs that binary and downloads none.
#
#   describe  Print `<version> <system> <sha256> <url>` for this runner (or
#             SETUP_NIX_SYSTEM) and download nothing.
#   fetch     Download this system's tarball into SETUP_NIX_PINNED_NIX_DIR
#             (default RUNNER_TEMP/setup-nix-pinned-nix), verify its SHA-256
#             against the pin, and write `path`, `version` and `system` to
#             GITHUB_OUTPUT. A tarball that hashes otherwise is deleted and
#             fails the step; so does a pin with no tarball for this system.
#   report    Nix was already on PATH, so the action installed nothing:
#             compare that Nix's version with the pin. A difference is a
#             warning and never fails the step. The runner's Nix belongs to
#             the host (the fleet's configuration, which can deliberately
#             differ on one host), not to this action.
#   check     After the install: the `nix` now on PATH must report the
#             pinned version, or the step fails. Removes the downloads.
#   describe-installer
#             Print `<tag> <system> <sha256> <url>` of the pinned
#             nix-installer binary for this runner, and download nothing.
#   fetch-installer
#             Download the nix-installer binary the pin names (`installer`:
#             its release tag and the SHA-256 of each system's binary) into
#             SETUP_NIX_PINNED_INSTALLER_DIR (default
#             RUNNER_TEMP/setup-nix-pinned-installer) as
#             `nix-installer-<system>`, verify its SHA-256 BEFORE it is made
#             executable, and write `root`, `installer` and `installer-sha256`
#             to GITHUB_OUTPUT. The installer action runs it through its
#             `local-root` input, so it neither downloads an installer of its
#             own nor runs one from its tool cache. A binary that hashes
#             otherwise is deleted and fails the step; so does a pin with no
#             installer for this system.
#   nixpkgs   Print the fleet's locked Nixpkgs (`fleet.nixpkgs`:
#             github:NixOS/nixpkgs/<rev>?narHash=<hash>), and download
#             nothing. Every `nix shell`/`nix build` fallback in these
#             actions takes its package from this reference, never from the
#             `nixpkgs` the flake registry names, which moves and is whatever
#             the host's registry says.
#
# The pin file is SETUP_NIX_NIX_PIN. It is read with bash regular
# expressions, not python3 or jq, which a runner's PATH need not carry:
# `"tool": "nix"`, `"schema": 1`, the first `"version": "X.Y.Z"`, the first
# `"<system>": "<64 hex>"`, and in the `"installer"` object its `"tag"` and
# `"nix-installer-<system>": "<64 hex>"`, and the first `"nixpkgs"`, which
# must be a github:NixOS/nixpkgs reference with a commit and a narHash.
# tools/check-pins.py in
# metacraft-github-actions refuses a pin in which any of those keys occurs
# more than once.
#
# Other knobs, for the contract suite: SETUP_NIX_PINNED_NIX_BASE_URL (default
# https://releases.nixos.org/nix), SETUP_NIX_PINNED_INSTALLER_BASE_URL
# (default https://github.com/DeterminateSystems/nix-installer/releases/download),
# SETUP_NIX_PINNED_NIX_ATTEMPTS (default 3) and SETUP_NIX_PINNED_NIX_DELAY
# (seconds before the second attempt, default 5, doubling).
#
# This file is kept byte-identical in metacraft-labs/devops-modules
# (.github/setup-nix) and metacraft-labs/metacraft-github-actions (setup-nix);
# devops-modules' scripts/check-setup-nix-alignment.py fails when they differ.

set -uo pipefail

mode="${1:-}"
pin="${SETUP_NIX_NIX_PIN:-}"
base_url="${SETUP_NIX_PINNED_NIX_BASE_URL:-https://releases.nixos.org/nix}"
attempts="${SETUP_NIX_PINNED_NIX_ATTEMPTS:-3}"
first_delay="${SETUP_NIX_PINNED_NIX_DELAY:-5}"
dir="${SETUP_NIX_PINNED_NIX_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/setup-nix-pinned-nix}"
installer_base_url="${SETUP_NIX_PINNED_INSTALLER_BASE_URL:-https://github.com/DeterminateSystems/nix-installer/releases/download}"
installer_dir="${SETUP_NIX_PINNED_INSTALLER_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/setup-nix-pinned-installer}"

version="" system="" sha256="" url="" pin_text=""
installer_tag="" installer_sha256="" installer_url=""

say_error() { echo "::error::setup-nix: $*" >&2; }

# The Nix system name of this runner, as releases.nixos.org names tarballs.
detect_system() {
  local os arch
  os="$(uname -s)" arch="$(uname -m)"
  case "$arch" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) return 1 ;;
  esac
  case "$os" in
    Linux) printf '%s-linux\n' "$arch" ;;
    Darwin) printf '%s-darwin\n' "$arch" ;;
    *) return 1 ;;
  esac
}

# Fills pin_text and version; returns 1, with the reason on stderr, when the
# pin is not a readable Nix pin.
read_pin() {
  local re
  if [ -z "$pin" ]; then
    echo "SETUP_NIX_NIX_PIN names no pin file" >&2
    return 1
  fi
  if [ ! -f "$pin" ] || [ ! -r "$pin" ]; then
    echo "cannot read the Nix pin $pin" >&2
    return 1
  fi
  # `read -d ''` reads to EOF and returns 1 there; that is not an error.
  IFS= read -r -d '' pin_text <"$pin" || :
  re='"tool"[[:space:]]*:[[:space:]]*"nix"'
  if ! [[ $pin_text =~ $re ]]; then
    echo "$pin is not the Nix pin (no \"tool\": \"nix\")" >&2
    return 1
  fi
  re='"schema"[[:space:]]*:[[:space:]]*1[[:space:]]*[,}]'
  if ! [[ $pin_text =~ $re ]]; then
    echo "$pin is not a schema 1 pin" >&2
    return 1
  fi
  re='"version"[[:space:]]*:[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+)"'
  if ! [[ $pin_text =~ $re ]]; then
    echo "$pin has no version X.Y.Z" >&2
    return 1
  fi
  version="${BASH_REMATCH[1]}"
}

# Fills system, sha256 and url, after read_pin.
select_tarball() {
  local re
  system="${SETUP_NIX_SYSTEM:-}"
  if [ -z "$system" ] && ! system="$(detect_system)"; then
    echo "no Nix tarball exists for this runner ($(uname -s) $(uname -m))" >&2
    return 1
  fi
  case "$system" in
    x86_64-linux | aarch64-linux | x86_64-darwin | aarch64-darwin) ;;
    *)
      echo "unknown system $system" >&2
      return 1
      ;;
  esac
  re="\"$system\"[[:space:]]*:[[:space:]]*\"([0-9a-f]{64})\""
  if ! [[ $pin_text =~ $re ]]; then
    echo "$pin has no tarball SHA-256 for $system" >&2
    return 1
  fi
  sha256="${BASH_REMATCH[1]}"
  url="${base_url%/}/nix-$version/nix-$version-$system.tar.xz"
}

# Fills installer_tag, installer_sha256 and installer_url, after read_pin
# and with system set. The `installer` object is matched as one flat
# `{...}`; check-pins.py holds it to that shape.
select_installer() {
  local re object
  re='"installer"[[:space:]]*:[[:space:]]*\{([^{}]*)\}'
  if ! [[ $pin_text =~ $re ]]; then
    echo "$pin names no nix-installer (no \"installer\" object)" >&2
    return 1
  fi
  object="${BASH_REMATCH[1]}"
  re='"tag"[[:space:]]*:[[:space:]]*"(v[0-9]+\.[0-9]+\.[0-9]+)"'
  if ! [[ $object =~ $re ]]; then
    echo "$pin names no nix-installer tag vX.Y.Z" >&2
    return 1
  fi
  installer_tag="${BASH_REMATCH[1]}"
  re="\"nix-installer-$system\"[[:space:]]*:[[:space:]]*\"([0-9a-f]{64})\""
  if ! [[ $object =~ $re ]]; then
    echo "$pin has no nix-installer SHA-256 for $system" >&2
    return 1
  fi
  installer_sha256="${BASH_REMATCH[1]}"
  installer_url="${installer_base_url%/}/$installer_tag/nix-installer-$system"
}

sha256_of() {
  local out
  if command -v sha256sum >/dev/null 2>&1; then
    out="$(sha256sum "$1")" || return 1
  elif command -v shasum >/dev/null 2>&1; then
    out="$(shasum -a 256 "$1")" || return 1
  elif command -v openssl >/dev/null 2>&1; then
    out="$(openssl dgst -sha256 -r "$1")" || return 1
  else
    echo "no sha256sum, shasum or openssl on PATH" >&2
    return 1
  fi
  printf '%s\n' "${out%% *}"
}

# The version a Nix reports: the last field of the first line of
# `nix --version` (`nix (Nix) 2.34.8`; `nix (Determinate Nix 3.8.2) 2.30.0`).
nix_version() {
  local line
  line="$("$1" --version 2>/dev/null)" || return 1
  line="${line%%$'\n'*}"
  printf '%s\n' "${line##* }"
}

download() { # <url> <file>
  local attempt delay=$first_delay rc
  for ((attempt = 1; ; attempt++)); do
    rc=0
    curl -fsSL --connect-timeout 20 --max-time 600 -o "$2" "$1" || rc=$?
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
    echo "Attempt $attempt of $attempts to download $1 failed (curl exit $rc)."
    if [ "$attempt" -ge "$attempts" ]; then
      return 1
    fi
    echo "Retrying in ${delay}s."
    sleep "$delay"
    delay=$((delay * 2))
  done
}

case "$mode" in
  describe)
    read_pin || exit 1
    select_tarball || exit 1
    printf '%s %s %s %s\n' "$version" "$system" "$sha256" "$url"
    ;;

  fetch)
    if ! read_pin || ! select_tarball; then
      say_error "cannot select the pinned Nix tarball (see above)"
      exit 1
    fi
    if ! mkdir -p "$dir"; then
      say_error "cannot create $dir"
      exit 1
    fi
    file="$dir/nix-$version-$system.tar.xz"
    rm -f "$file" "$file.part"
    echo "setup-nix: the pinned Nix is $version (pins/nix.json); downloading $url"
    if ! download "$url" "$file.part"; then
      rm -f "$file.part"
      say_error "cannot download the pinned Nix $version from $url"
      exit 1
    fi
    if ! got="$(sha256_of "$file.part")"; then
      rm -f "$file.part"
      say_error "cannot hash $file.part"
      exit 1
    fi
    if [ "$got" != "$sha256" ]; then
      rm -f "$file.part"
      say_error "$url hashes to $got, but the pin says $sha256 for $system; refusing to install it"
      exit 1
    fi
    mv -f "$file.part" "$file" || exit 1
    echo "setup-nix: verified $file (sha256 $got)"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
      printf 'path=%s\nversion=%s\nsystem=%s\n' "$file" "$version" "$system" >>"$GITHUB_OUTPUT"
    fi
    ;;

  report)
    if ! read_pin; then
      echo "::warning::setup-nix: cannot read the Nix pin, so this runner's Nix was not compared with it (see above)"
      exit 0
    fi
    if ! nix_bin="$(command -v nix)" || ! have="$(nix_version "$nix_bin")"; then
      echo "::warning::setup-nix: Nix is on PATH but did not report a version; the pinned Nix is $version"
      exit 0
    fi
    if [ "$have" = "$version" ]; then
      echo "setup-nix: this runner's Nix ($nix_bin) is $have, the pinned version"
    else
      echo "::warning::setup-nix: this runner's Nix ($nix_bin) is $have, not the pinned $version (pins/nix.json). setup-nix does not replace a Nix it finds on PATH; the host's Nix comes from its own configuration."
    fi
    ;;

  check)
    if ! read_pin; then
      say_error "cannot read the Nix pin (see above)"
      exit 1
    fi
    nix_bin="$(command -v nix)" || nix_bin=/nix/var/nix/profiles/default/bin/nix
    if ! have="$(nix_version "$nix_bin")"; then
      say_error "the installed Nix ($nix_bin) does not report a version"
      exit 1
    fi
    if [ "$have" != "$version" ]; then
      say_error "the installed Nix ($nix_bin) is $have, not the pinned $version"
      exit 1
    fi
    echo "setup-nix: installed Nix $have ($nix_bin), the pinned version"
    rm -f "$dir/nix-$version-"*.tar.xz
    rmdir "$dir" 2>/dev/null || :
    rm -f "$installer_dir/nix-installer-"*
    rmdir "$installer_dir" 2>/dev/null || :
    ;;

  describe-installer)
    read_pin || exit 1
    select_tarball || exit 1
    select_installer || exit 1
    printf '%s %s %s %s\n' "$installer_tag" "$system" "$installer_sha256" "$installer_url"
    ;;

  fetch-installer)
    if ! read_pin || ! select_tarball || ! select_installer; then
      say_error "cannot select the pinned nix-installer (see above)"
      exit 1
    fi
    if ! mkdir -p "$installer_dir"; then
      say_error "cannot create $installer_dir"
      exit 1
    fi
    file="$installer_dir/nix-installer-$system"
    rm -f "$file" "$file.part"
    echo "setup-nix: the pinned nix-installer is $installer_tag (pins/nix.json); downloading $installer_url"
    if ! download "$installer_url" "$file.part"; then
      rm -f "$file.part"
      say_error "cannot download the pinned nix-installer $installer_tag from $installer_url"
      exit 1
    fi
    if ! got="$(sha256_of "$file.part")"; then
      rm -f "$file.part"
      say_error "cannot hash $file.part"
      exit 1
    fi
    if [ "$got" != "$installer_sha256" ]; then
      rm -f "$file.part"
      say_error "$installer_url hashes to $got, but the pin says $installer_sha256 for $system; refusing to run it"
      exit 1
    fi
    # Executable only once verified, and never writable by anyone else.
    if ! chmod 0755 "$file.part" || ! mv -f "$file.part" "$file"; then
      rm -f "$file.part"
      say_error "cannot install $file"
      exit 1
    fi
    echo "setup-nix: verified $file (sha256 $got)"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
      printf 'root=%s\ninstaller=%s\ninstaller-sha256=%s\n' "$installer_dir" "$file" "$got" >>"$GITHUB_OUTPUT"
    fi
    ;;

  nixpkgs)
    read_pin || exit 1
    re='"nixpkgs"[[:space:]]*:[[:space:]]*"(github:NixOS/nixpkgs/[0-9a-f]{40}\?narHash=sha256-[A-Za-z0-9+/]{43}=)"'
    if ! [[ $pin_text =~ $re ]]; then
      echo "$pin locks no Nixpkgs (fleet.nixpkgs must be github:NixOS/nixpkgs/<commit>?narHash=sha256-...)" >&2
      exit 1
    fi
    printf '%s\n' "${BASH_REMATCH[1]}"
    ;;

  *)
    echo "usage: pinned-nix.sh describe|fetch|report|check|describe-installer|fetch-installer|nixpkgs" >&2
    exit 2
    ;;
esac
