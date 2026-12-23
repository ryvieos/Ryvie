#!/bin/bash
# Etat "systeme" de Ryvie hors de /opt/Ryvie et /data : version de Node.js
# (paquet apt + depot NodeSource), restic, pm2. Une mise a jour peut changer
# ces elements (ensure-node.sh, ensure-restic.sh) : sans cette sauvegarde, un
# rollback remettait l'ancien code de Ryvie... sur le nouveau Node.
#
#   system-state.sh save    <set_dir>   enregistre l'etat dans le set de snapshot
#   system-state.sh restore <set_dir>   remet cet etat (best effort, ne bloque pas)
#
# Fichiers ecrits dans le set (fichiers, pas de dossiers : les dossiers d'un set
# sont des sous-volumes Btrfs pour rollback.sh) :
#   system-versions.env   versions (NODE_MAJOR, NODE_PKG, RESTIC, PM2...)
#   system-files.tar.gz   depot NodeSource (liste, epinglage, cle), binaire restic
#
# Doit etre lance en root (appele depuis snapshot.sh / rollback.sh via sudo).

set -uo pipefail

ACTION="${1:-}"
SET_DIR="${2:-}"
[[ -n "$ACTION" && -n "$SET_DIR" && -d "$SET_DIR" ]] || {
  echo "Usage: $0 save|restore <set_dir>"
  exit 1
}

VERSIONS="$SET_DIR/system-versions.env"
FILES_TGZ="$SET_DIR/system-files.tar.gz"
RYVIE_DIR="/opt/Ryvie"
RYVIE_USER=$(stat -c '%U' "$RYVIE_DIR" 2>/dev/null || echo ryvie)

# Fichiers systeme sauvegardes / restaures tels quels (s'ils existent)
SYSTEM_FILES=(
  /etc/apt/sources.list.d/nodesource.list
  /etc/apt/preferences.d/nodesource
  /etc/apt/keyrings/nodesource.gpg
  /usr/local/bin/restic
  /etc/apt/sources.list.d/netbird.list
  /usr/share/keyrings/netbird-archive-keyring.gpg
)

node_major() { node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0; }
node_pkg() { dpkg-query -W -f='${Version}' nodejs 2>/dev/null || true; }
restic_version() { /usr/local/bin/restic version 2>/dev/null | awk '{print $2}' || true; }
# Lu dans le package.json global (lancer `pm2` en root demarrerait un daemon root)
pm2_version() {
  local bin pkg
  bin=$(command -v pm2 2>/dev/null) || return 0
  pkg="$(dirname "$(readlink -f "$bin")")/../package.json"
  [[ -f "$pkg" ]] && node -p "require('$pkg').version" 2>/dev/null || true
}

save() {
  {
    echo "NODE_MAJOR=$(node_major)"
    echo "NODE_VERSION=$(node -v 2>/dev/null || true)"
    echo "NODE_PKG=$(node_pkg)"
    echo "NODE_BIN=$(command -v node 2>/dev/null || true)"
    echo "RESTIC_VERSION=$(restic_version)"
    echo "PM2_VERSION=$(pm2_version)"
    echo "NETBIRD_PKG=$(dpkg-query -W -f='${Version}' netbird 2>/dev/null || true)"
  } > "$VERSIONS"

  local existing=()
  for f in "${SYSTEM_FILES[@]}"; do [[ -e "$f" ]] && existing+=("${f#/}"); done
  # Fichiers suivis par ce snapshot, et ceux qui existaient : a la restauration,
  # un fichier SUIVI mais absent a l'epoque est retire (jamais un fichier que ce
  # snapshot ne suivait pas, ex. ajoute a la liste par une version plus recente)
  printf '%s\n' "${SYSTEM_FILES[@]#/}" > "$SET_DIR/system-files.tracked"
  printf '%s\n' "${existing[@]}" > "$SET_DIR/system-files.list"
  if [[ ${#existing[@]} -gt 0 ]]; then
    tar -czf "$FILES_TGZ" -C / "${existing[@]}"
  fi
  echo "  ✅ Etat systeme sauvegarde ($(tr '\n' ' ' < "$VERSIONS"))"
}

restore() {
  if [[ ! -f "$VERSIONS" ]]; then
    echo "  ℹ️  Pas d'etat systeme dans ce snapshot (ancien format) : rien a restaurer"
    return 0
  fi
  # shellcheck disable=SC1090
  source "$VERSIONS"
  local cur_major; cur_major=$(node_major)
  echo "  Etat du snapshot : Node $NODE_VERSION (paquet ${NODE_PKG:-?}), restic ${RESTIC_VERSION:-absent}, pm2 ${PM2_VERSION:-?}"
  echo "  Etat actuel      : Node $(node -v 2>/dev/null || echo absent), restic $(restic_version || true), pm2 $(pm2_version)"

  # 1. Fichiers systeme (depot NodeSource, restic) : remis a l'identique
  local listed=() tracked=()
  [[ -f "$SET_DIR/system-files.list" ]] && mapfile -t listed < "$SET_DIR/system-files.list"
  [[ -f "$SET_DIR/system-files.tracked" ]] && mapfile -t tracked < "$SET_DIR/system-files.tracked"
  for rel in "${tracked[@]}"; do
    [[ -n "$rel" ]] || continue
    f="/$rel"
    if ! printf '%s\n' "${listed[@]}" | grep -qxF "$rel"; then
      if [[ -e "$f" ]]; then
        echo "  • Retrait de $f (absent avant la mise a jour)"
        rm -f "$f"
      fi
    fi
  done
  if [[ -f "$FILES_TGZ" ]]; then
    tar -xzf "$FILES_TGZ" -C / && echo "  • Depot NodeSource et restic restaures"
  fi

  # 2. Node.js : revenir a la version d'avant si elle a change
  if [[ -n "${NODE_PKG:-}" && "$(node_pkg)" != "$NODE_PKG" ]]; then
    echo "  • Retour a Node.js $NODE_VERSION (paquet $NODE_PKG)"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -o DPkg::Lock::Timeout=300 >/dev/null 2>&1 || true
    if apt-get install -y --allow-downgrades -o DPkg::Lock::Timeout=300 "nodejs=$NODE_PKG" >/dev/null 2>&1; then
      echo "  ✅ Node.js $(node -v) restaure (version exacte)"
    elif apt-get install -y --allow-downgrades -o DPkg::Lock::Timeout=300 nodejs >/dev/null 2>&1 \
        && [[ "$(node_major)" == "$NODE_MAJOR" ]]; then
      echo "  ✅ Node.js $(node -v) restaure (meme version majeure, $NODE_PKG n'est plus publie)"
    else
      echo "  ⚠️  Impossible de revenir a Node.js $NODE_MAJOR : Node $(node -v 2>/dev/null) conserve"
    fi
    hash -r
  fi
  # Node installe a la main dans /usr/local/bin et mis de cote par ensure-node.sh
  if [[ "${NODE_BIN:-}" == /usr/local/bin/node && ! -e /usr/local/bin/node && -e /usr/local/bin/node.ryvie-old ]]; then
    for bin in node npm npx corepack; do
      [[ -e "/usr/local/bin/$bin.ryvie-old" ]] && mv -f "/usr/local/bin/$bin.ryvie-old" "/usr/local/bin/$bin"
    done
    hash -r
    echo "  ✅ Node.js de /usr/local/bin remis en place ($(node -v))"
  fi

  # 3. NetBird (client VPN) : retour a la version d'avant si elle a change
  local nb_now; nb_now=$(dpkg-query -W -f='${Version}' netbird 2>/dev/null || true)
  if [[ -n "${NETBIRD_PKG:-}" && -n "$nb_now" && "$nb_now" != "$NETBIRD_PKG" ]]; then
    echo "  • Retour a NetBird $NETBIRD_PKG"
    if apt-get install -y --allow-downgrades -o DPkg::Lock::Timeout=300 "netbird=$NETBIRD_PKG" >/dev/null 2>&1; then
      systemctl restart netbird 2>/dev/null || netbird service restart >/dev/null 2>&1 || true
      echo "  ✅ NetBird $NETBIRD_PKG restaure"
    else
      echo "  ⚠️  NetBird $NETBIRD_PKG non reinstalle (non bloquant)"
    fi
  fi

  # 4. pm2 : aucune mise a jour ne le change aujourd'hui ; le reinstaller en root
  #    risquerait d'en creer une seconde copie (autre prefixe npm). Signale seulement.
  if [[ -n "${PM2_VERSION:-}" && "$(pm2_version)" != "$PM2_VERSION" ]]; then
    echo "  ⚠️  pm2 $(pm2_version) installe (snapshot : $PM2_VERSION) : non modifie"
  fi

  # 5. Modules natifs : recompiler pour le Node remis en place (les node_modules
  #    ont pu etre compiles pour le Node de la nouvelle version)
  if [[ "$(node_major)" != "$cur_major" ]]; then
    for dir in "$RYVIE_DIR/Ryvie-Back" "$RYVIE_DIR/Ryvie-Front"; do
      if [[ -d "$dir/node_modules" ]]; then
        echo "  • npm rebuild dans $(basename "$dir")"
        (cd "$dir" && sudo -u "$RYVIE_USER" -H npm rebuild >/dev/null 2>&1) \
          || echo "  ⚠️  npm rebuild a echoue dans $dir (npm install suivra)"
      fi
    done
  fi
  return 0
}

case "$ACTION" in
  save) save ;;
  restore) restore ;;
  *) echo "Action inconnue: $ACTION"; exit 1 ;;
esac
