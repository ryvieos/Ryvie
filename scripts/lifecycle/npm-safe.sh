#!/bin/bash
# npm install / npm run build avec auto-reparation.
#
# Les node_modules sont conserves d'une mise a jour a l'autre (plus rapide,
# rollback possible sans Internet). Contrepartie : des node_modules abimes
# (install interrompue, fichier manquant dans un paquet...) seraient conserves
# aussi, car npm ne verifie pas le contenu des paquets deja presents.
# En cas d'echec, on repart donc d'une installation complete et on reessaie
# une fois, avant de declarer l'echec (qui declenchera le rollback).
#
#   npm-safe.sh install <dossier> [arguments npm install...]
#   npm-safe.sh build   <dossier> [arguments npm install...]   (env transmis : NODE_ENV...)
#
# Code de sortie non nul si l'echec persiste apres la reparation.

set -uo pipefail

ACTION="${1:-}"; DIR="${2:-}"
shift 2 2>/dev/null || { echo "Usage: $0 install|build <dossier> [args npm install]"; exit 2; }
INSTALL_ARGS=("$@")
cd "$DIR" || { echo "❌ Dossier introuvable : $DIR"; exit 1; }
NAME=$(basename "$DIR")

clean_install() {
  echo "🔧 Réparation de $NAME : suppression de node_modules et réinstallation complète..."
  rm -rf node_modules
  npm install "${INSTALL_ARGS[@]}"
}

case "$ACTION" in
  install)
    npm install "${INSTALL_ARGS[@]}" && exit 0
    echo "⚠️  npm install a échoué dans $NAME"
    clean_install && exit 0
    echo "❌ npm install a échoué dans $NAME, même après réinstallation complète"
    exit 1
    ;;
  build)
    rm -rf node_modules/.cache   # caches de build (webpack, babel) : jamais reutilises d'une version a l'autre
    npm run build && exit 0
    echo "⚠️  Le build de $NAME a échoué"
    clean_install && npm run build && exit 0
    echo "❌ Le build de $NAME a échoué, même après réinstallation complète"
    exit 1
    ;;
  *) echo "Action inconnue : $ACTION"; exit 2 ;;
esac
