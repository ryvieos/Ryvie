#!/bin/bash
# Garantit que restic (moteur de sauvegarde de Ryvie) est installé dans la
# version attendue, ainsi que les outils de montage des cibles (SMB).
#
# Appelé par dev.sh et prod.sh : chaque box se met donc à niveau lors de sa
# prochaine mise à jour de Ryvie. Idempotent.
#
# Version figée + vérification SHA256 : toutes les box utilisent exactement le
# même binaire (le format des dépôts et les options en dépendent). La version
# de Debian n'est pas utilisée (trop ancienne pour le stockage froid S3).
#
# NON BLOQUANT pour Ryvie : en cas d'échec (pas de réseau...), dev.sh/prod.sh
# continuent ; seules les sauvegardes sont indisponibles.

set -euo pipefail

# Versions requises : scripts/lifecycle/versions.env (valeurs de secours si absent)
VERSIONS_FILE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/versions.env"
# shellcheck disable=SC1090
[[ -f "$VERSIONS_FILE" ]] && source "$VERSIONS_FILE"
RESTIC_VERSION="${RESTIC_VERSION:-0.20.0}"
declare -A RESTIC_SHA256=(
  [amd64]="${RESTIC_SHA256_AMD64:-0ccd9fa7885074a24603b051e01bf9bd8b5e45d6a1791e9d9887e9e9372107f7}"
  [arm64]="${RESTIC_SHA256_ARM64:-1188daded239bccb5952a01d2ad33e77a0d3dc34f9d9fc1e7fdda618d44938ef}"
)
DEST="/usr/local/bin/restic"

as_root() { if [[ $EUID -eq 0 ]]; then "$@"; else sudo "$@"; fi; }

installed_version() {
  "$DEST" version 2>/dev/null | awk '{print $2}' || true
}

# --- restic ---
if [[ "$(installed_version)" == "$RESTIC_VERSION" ]]; then
  echo "✅ restic $RESTIC_VERSION"
else
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) echo "⚠️  Architecture $(uname -m) non supportée pour restic"; exit 1 ;;
  esac
  echo "⬆️  Installation de restic $RESTIC_VERSION ($ARCH)..."
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  FILE="restic_${RESTIC_VERSION}_linux_${ARCH}.bz2"
  curl -fsSL --retry 3 -o "$TMP/$FILE" \
    "https://github.com/restic/restic/releases/download/v${RESTIC_VERSION}/${FILE}"
  echo "${RESTIC_SHA256[$ARCH]}  $TMP/$FILE" | sha256sum -c --quiet - \
    || { echo "❌ Empreinte SHA256 de restic invalide, installation annulée"; exit 1; }
  bunzip2 "$TMP/$FILE"
  as_root install -m 0755 "$TMP/${FILE%.bz2}" "$DEST"
  echo "✅ restic $(installed_version) installé"
fi

# --- Outils de montage des cibles (partage Windows) ---
# mount.cifs est dans /sbin, hors du PATH d'un utilisateur normal : on teste le paquet
if ! dpkg-query -W -f='${Status}' cifs-utils 2>/dev/null | grep -q "install ok installed"; then
  echo "  • Installation de cifs-utils (cibles SMB)"
  export DEBIAN_FRONTEND=noninteractive
  as_root apt-get install -y -o DPkg::Lock::Timeout=300 cifs-utils >/dev/null 2>&1 \
    || { as_root apt-get update -o DPkg::Lock::Timeout=300 >/dev/null 2>&1 && \
         as_root apt-get install -y -o DPkg::Lock::Timeout=300 cifs-utils >/dev/null 2>&1; } \
    || echo "⚠️  cifs-utils non installé (cibles SMB indisponibles)"
fi
exit 0
