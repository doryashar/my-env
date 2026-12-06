#!/usr/bin/env bash
# Deskflow (open-source KVM; Barrier/Synergy lineage) installer for the fleet.
# The package comes from the GitHub release. It is installed only when its
# sha256 matches the digest GitHub publishes for that asset: no digest, no
# match, or no such asset, and nothing is installed.
# A native package is used when the release has one for this codename
# (deskflow-<ver>-<distro>-<codename>-<arch>.deb, only some codenames);
# otherwise the flatpak bundle (deskflow-<ver>-linux-<arch>.flatpak).
# Windows: winget install Deskflow.Deskflow  (or MSI from github releases)
# https://github.com/deskflow/deskflow/releases
set -euo pipefail

VER="${DESKFLOW_VER:-1.27.0}"
BASE="https://github.com/deskflow/deskflow/releases/download/v${VER}"
API="${DESKFLOW_API_URL:-https://api.github.com/repos/deskflow/deskflow/releases/tags/v${VER}}"
OS_RELEASE="${OS_RELEASE:-/etc/os-release}"

# the release names its architectures the Debian way only for the arch package
case "$(dpkg --print-architecture)" in
  amd64) RARCH=x86_64 ;;
  arm64) RARCH=aarch64 ;;
  *) echo "!! no Deskflow build for '$(dpkg --print-architecture)'" >&2; exit 1 ;;
esac
. "$OS_RELEASE"
CODENAME="${VERSION_CODENAME:-}"
command -v jq >/dev/null || sudo apt-get install -y -qq jq

# a private directory: nothing can be swapped in between download and install
DL="$(mktemp -d)"
trap 'rm -rf "$DL"' EXIT
curl -fsSL -o "$DL/release.json" "$API"

has_asset() { jq -e --arg n "$1" '.assets[] | select(.name == $n)' "$DL/release.json" >/dev/null; }

# verified_download ASSET: fetch the asset into $DL and check it against the
# digest GitHub publishes for it
verified_download() {
  local name="$1" digest
  digest=$(jq -r --arg n "$name" '.assets[] | select(.name == $n) | .digest // empty' "$DL/release.json")
  if [ -z "$digest" ]; then
    echo "!! the v$VER release publishes no sha256 digest for '$name' — nothing is installed" >&2
    return 1
  fi
  curl -fsSL -o "$DL/$name" "${BASE}/${name}"
  if ! echo "${digest#sha256:}  $DL/$name" | sha256sum -c - >/dev/null; then
    echo "!! '$name' does not match the digest GitHub publishes — nothing is installed" >&2
    return 1
  fi
}

FLATPAK="deskflow-${VER}-linux-${RARCH}.flatpak"
DEB=$(jq -r --arg prefix "deskflow-${VER}-" --arg suffix "-${CODENAME}-${RARCH}.deb" \
  '.assets[].name | select(startswith($prefix) and endswith($suffix))' "$DL/release.json" | head -1)

if [ -n "$DEB" ]; then
  echo ">> $CODENAME: native package $DEB"
  verified_download "$DEB"
  sudo apt-get install -y "$DL/$DEB"
elif has_asset "$FLATPAK"; then
  echo ">> $CODENAME: flatpak bundle (the release has no native package for it)"
  sudo apt-get install -y -qq flatpak
  verified_download "$FLATPAK"
  sudo flatpak install -y "$DL/$FLATPAK"
  # clean any wrong-arch leftover
  sudo flatpak uninstall -y --system "app/org.deskflow.deskflow/x86_64/master" 2>/dev/null || true
  echo ">> core binary:  flatpak run --command=deskflow-core org.deskflow.deskflow"
else
  echo "!! the v$VER release has nothing for '$CODENAME' on $RARCH. Assets:" >&2
  jq -r '.assets[].name' "$DL/release.json" | sed 's/^/   /' >&2
  exit 1
fi

# fleet config: shared server conf template lives in ~/env/config/deskflow/
mkdir -p ~/.config/Deskflow
if [ -f ~/env/config/deskflow/deskflow-server.conf ] && [ ! -f ~/.config/Deskflow/deskflow-server.conf ]; then
  cp ~/env/config/deskflow/deskflow-server.conf ~/.config/Deskflow/deskflow-server.conf
  echo ">> installed fleet server config to ~/.config/Deskflow/deskflow-server.conf"
fi
echo ">> done. GUI: 'deskflow' (needs a display). Server conf: ~/.config/Deskflow/deskflow-server.conf"
