#!/bin/bash
# Met le client NetBird (VPN de la box) au moins a la version de versions.env.
#
# Appele par dev.sh et prod.sh : une box se met a niveau a sa prochaine mise a
# jour de Ryvie. Idempotent : ne fait rien si la version installee suffit.
# Ne retrograde jamais une box plus recente.
#
# Securite : le VPN est l'acces distant de la box. Si NetBird etait connecte au
# serveur de gestion avant la mise a niveau et ne l'est plus apres (90 s), on
# revient a la version precedente. NON BLOQUANT : Ryvie demarre dans tous les cas.

set -uo pipefail

VERSIONS_FILE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/versions.env"
# shellcheck disable=SC1090
[[ -f "$VERSIONS_FILE" ]] && source "$VERSIONS_FILE"
REQUIRED="${NETBIRD_VERSION:-}"

KEYRING="/usr/share/keyrings/netbird-archive-keyring.gpg"
SOURCES_LIST="/etc/apt/sources.list.d/netbird.list"
APT_OPTS=(-y -o DPkg::Lock::Timeout=300 --allow-downgrades)
CONNECT_TIMEOUT="${NETBIRD_CONNECT_TIMEOUT:-90}"

as_root() { if [[ $EUID -eq 0 ]]; then "$@"; else sudo -n "$@"; fi; }
installed() { netbird version 2>/dev/null | head -1 | tr -d 'v ' ; }
pkg_version() { dpkg-query -W -f='${Version}' netbird 2>/dev/null || true; }
# version a >= version b
version_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$2" ]]; }
# Connecte au serveur de gestion ?
connected() { as_root netbird status 2>/dev/null | grep -qiE '^\s*Management:\s*Connected'; }

[[ -n "$REQUIRED" ]] || { echo "ℹ️  NETBIRD_VERSION non défini : rien à faire"; exit 0; }
if ! command -v netbird >/dev/null 2>&1; then
  echo "ℹ️  NetBird non installé sur cette machine : rien à faire"
  exit 0
fi
if ! command -v dpkg-query >/dev/null 2>&1 || [[ -z "$(pkg_version)" ]]; then
  echo "ℹ️  NetBird $(installed) installé hors apt : mise à niveau automatique impossible"
  exit 0
fi

CURRENT=$(installed)
if version_ge "$CURRENT" "$REQUIRED"; then
  echo "✅ NetBird $CURRENT (>= $REQUIRED requis)"
  exit 0
fi

echo "⬆️  NetBird $CURRENT détecté, passage à $REQUIRED..."
OLD_PKG=$(pkg_version)
WAS_CONNECTED=0
connected && WAS_CONNECTED=1
export DEBIAN_FRONTEND=noninteractive

# Depot apt officiel (normalement deja present : installe par ryvieos)
if [[ ! -f "$SOURCES_LIST" ]]; then
  echo "  • Ajout du dépôt pkgs.netbird.io"
  curl -fsSL https://pkgs.netbird.io/debian/public.key | as_root gpg --batch --yes --dearmor -o "$KEYRING" \
    && echo "deb [signed-by=$KEYRING] https://pkgs.netbird.io/debian stable main" | as_root tee "$SOURCES_LIST" >/dev/null \
    || { echo "⚠️  Dépôt NetBird inaccessible : NetBird $CURRENT conservé"; exit 0; }
fi
as_root apt-get update -o DPkg::Lock::Timeout=300 >/dev/null 2>&1 || true
TARGET_PKG=$(apt-cache madison netbird 2>/dev/null | awk -F'|' '{gsub(/ /,"",$2); print $2}' | grep -xE "v?$REQUIRED(-.*)?" | head -1)
if [[ -z "$TARGET_PKG" ]]; then
  echo "⚠️  NetBird $REQUIRED introuvable dans le dépôt : NetBird $CURRENT conservé"
  exit 0
fi

restart_netbird() {
  as_root systemctl restart netbird 2>/dev/null || as_root netbird service restart >/dev/null 2>&1 || true
}

wait_connected() {
  local waited=0
  while (( waited < CONNECT_TIMEOUT )); do
    connected && return 0
    sleep 5; waited=$((waited + 5))
  done
  return 1
}

# On juge sur la version reellement installee : apt peut renvoyer une erreur alors
# que le paquet est installe (script post-installation qui manipule le service).
as_root apt-get install "${APT_OPTS[@]}" "netbird=$TARGET_PKG" >/dev/null 2>&1 \
  || as_root dpkg --configure -a >/dev/null 2>&1 || true
if [[ "$(pkg_version)" != "$TARGET_PKG" ]]; then
  echo "⚠️  Échec de l'installation de NetBird $REQUIRED : NetBird $(installed) conservé"
  exit 0
fi
restart_netbird

if [[ $WAS_CONNECTED -eq 1 ]]; then
  if wait_connected; then
    echo "✅ NetBird $(installed) installé et reconnecté au serveur de gestion"
  else
    echo "❌ NetBird $REQUIRED ne se reconnecte pas en ${CONNECT_TIMEOUT}s : retour à $OLD_PKG"
    as_root apt-get install "${APT_OPTS[@]}" "netbird=$OLD_PKG" >/dev/null 2>&1 \
      || as_root dpkg --configure -a >/dev/null 2>&1 || true
    restart_netbird
    wait_connected && echo "✅ NetBird $(installed) restauré et reconnecté" \
      || echo "⚠️  NetBird $(installed) restauré mais toujours déconnecté"
  fi
else
  echo "✅ NetBird $(installed) installé (il n'était pas connecté avant : pas de vérification de connexion)"
fi
exit 0
