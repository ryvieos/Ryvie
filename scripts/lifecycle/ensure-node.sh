#!/bin/bash
# Garantit que la version de Node.js requise par Ryvie est installee.
#
# Appele au debut de dev.sh et prod.sh, AVANT les npm install. Comme
# update-and-restart.sh execute le dev.sh/prod.sh de la NOUVELLE version,
# chaque box passe automatiquement a la bonne version de Node lors de sa
# prochaine mise a jour.
#
# Idempotent : ne fait rien si la version installee est deja suffisante.
# En cas d'echec, sort avec un code non nul -> dev.sh/prod.sh s'arretent ->
# update-and-restart.sh declenche le rollback.
#
# Rollback : l'ancien code de Ryvie fonctionne aussi avec le nouveau Node, et
# les node_modules (exclus du snapshot) sont recompiles ici pour le nouveau Node.

set -euo pipefail

# Versions requises : scripts/lifecycle/versions.env (valeurs de secours si absent)
VERSIONS_FILE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/versions.env"
# shellcheck disable=SC1090
[[ -f "$VERSIONS_FILE" ]] && source "$VERSIONS_FILE"
REQUIRED_MAJOR="${NODE_MAJOR:-26}"
RYVIE_DIR="/opt/Ryvie"
KEYRING="/etc/apt/keyrings/nodesource.gpg"
SOURCES_LIST="/etc/apt/sources.list.d/nodesource.list"
PIN_FILE="/etc/apt/preferences.d/nodesource"
APT_OPTS=(-y -o DPkg::Lock::Timeout=300)

current_major() {
  if command -v node >/dev/null 2>&1; then
    node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0
  else
    echo 0
  fi
}

# Execute en root directement, sinon via sudo
as_root() {
  if [[ $EUID -eq 0 ]]; then "$@"; else sudo "$@"; fi
}

CURRENT=$(current_major)
OLD_VERSION=$(node -v 2>/dev/null || echo "?")
if [[ "$CURRENT" -ge "$REQUIRED_MAJOR" ]]; then
  echo "✅ Node.js $(node -v) (>= $REQUIRED_MAJOR requis)"
  exit 0
fi

echo "⬆️  Node.js ${CURRENT:-absent} detecte, passage a Node.js $REQUIRED_MAJOR..."

export DEBIAN_FRONTEND=noninteractive

# 1. Depot apt NodeSource (Debian ne fournit pas cette version)
if ! command -v curl >/dev/null 2>&1 || ! command -v gpg >/dev/null 2>&1; then
  echo "  • Installation des prerequis (curl, gnupg)"
  as_root apt-get update -o DPkg::Lock::Timeout=300
  as_root apt-get install "${APT_OPTS[@]}" curl gnupg ca-certificates
fi
echo "  • Ajout du depot NodeSource node_${REQUIRED_MAJOR}.x"
as_root install -d -m 0755 /etc/apt/keyrings
TMP_KEY=$(mktemp)
trap 'rm -f "$TMP_KEY"' EXIT
curl -fsSL --retry 3 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key -o "$TMP_KEY"
as_root gpg --batch --yes --dearmor -o "$KEYRING" "$TMP_KEY"
as_root chmod 0644 "$KEYRING"
echo "deb [signed-by=$KEYRING] https://deb.nodesource.com/node_${REQUIRED_MAJOR}.x nodistro main" \
  | as_root tee "$SOURCES_LIST" >/dev/null
# Priorite au paquet NodeSource sur le nodejs de Debian
printf 'Package: nodejs\nPin: origin deb.nodesource.com\nPin-Priority: 600\n' \
  | as_root tee "$PIN_FILE" >/dev/null

# 2. Le paquet npm de Debian entre en conflit avec le nodejs de NodeSource (qui embarque npm)
if dpkg-query -W -f='${Status}' npm 2>/dev/null | grep -q "install ok installed"; then
  echo "  • Suppression du paquet npm de Debian"
  as_root apt-get remove "${APT_OPTS[@]}" npm
fi

# 3. Installation
echo "  • Installation de nodejs"
as_root apt-get update -o DPkg::Lock::Timeout=300
as_root apt-get install "${APT_OPTS[@]}" nodejs
hash -r

# Un ancien Node installe a la main (ex: par l'outil 'n' dans /usr/local/bin) passe
# devant /usr/bin dans le PATH et masquerait celui de NodeSource : on le met de cote
# (renomme, pas supprime). Les paquets globaux (pm2...) de /usr/local restent utilisables.
NODE_PATH_NOW=$(command -v node || true)
if [[ -n "$NODE_PATH_NOW" && "$NODE_PATH_NOW" != "/usr/bin/node" && "$(current_major)" -lt "$REQUIRED_MAJOR" ]]; then
  if [[ "$NODE_PATH_NOW" == /usr/local/bin/node ]]; then
    echo "  • Ancien Node.js $OLD_VERSION detecte dans /usr/local/bin, mis de cote"
    for bin in node npm npx corepack; do
      if [[ -e "/usr/local/bin/$bin" || -L "/usr/local/bin/$bin" ]]; then
        as_root mv -f "/usr/local/bin/$bin" "/usr/local/bin/$bin.ryvie-old"
      fi
    done
    hash -r
  else
    echo "❌ Un autre Node.js ($NODE_PATH_NOW) masque celui installe dans /usr/bin"
    exit 1
  fi
fi

NEW=$(current_major)
if [[ "$NEW" -lt "$REQUIRED_MAJOR" ]]; then
  echo "❌ Echec : Node.js $(node -v 2>/dev/null || echo absent) installe, $REQUIRED_MAJOR requis"
  exit 1
fi
echo "  ✅ Node.js $(node -v) / npm $(npm -v) installes"

# 4. Le daemon PM2 tourne encore sur l'ancien Node. NE PAS le relancer ici
# (`pm2 update`) : pendant une mise a jour lancee par une ancienne version du
# backend, ce script tourne dans le cgroup de pm2-<user>.service ; tuer le
# daemon fait arreter le service par systemd, qui tue tout le cgroup, donc la
# mise a jour elle-meme (incident v0.0.34-alpha-dev.3). Les applications
# demarrent quand meme sur le nouveau Node (PM2 lance /usr/bin/node, deja
# remplace). On laisse un marqueur : scripts/lifecycle/pm2-refresh-node.sh
# relance le daemon plus tard, seulement hors du cgroup de PM2.
PM2_PID_FILE="${PM2_HOME:-$HOME/.pm2}/pm2.pid"
if command -v pm2 >/dev/null 2>&1 && [[ -f "$PM2_PID_FILE" ]] && kill -0 "$(cat "$PM2_PID_FILE" 2>/dev/null)" 2>/dev/null; then
  echo "  • Daemon PM2 sur l'ancien Node : relance differee (pm2-refresh-node.sh)"
  touch /tmp/ryvie-pm2-node-stale 2>/dev/null || true
fi

# 5. Recompiler les modules natifs compiles pour l'ancien Node
for dir in "$RYVIE_DIR/Ryvie-Back" "$RYVIE_DIR/Ryvie-Front"; do
  if [[ -d "$dir/node_modules" ]]; then
    echo "  • npm rebuild dans $(basename "$dir")"
    (cd "$dir" && npm rebuild >/dev/null 2>&1) || echo "  ⚠️  npm rebuild a echoue dans $dir (npm install suivra)"
  fi
done

echo "✅ Node.js $(node -v) pret"
