#!/usr/bin/env bash
# Restaure Ryvie depuis un set de snapshots (/data/snapshot/<TS>) :
#   1. code de Ryvie (/opt/Ryvie) depuis l'archive du set (node_modules conserves)
#   2. etat systeme : Node.js, depot NodeSource, restic, pm2 (system-state.sh)
#   3. sous-volumes /data de Ryvie (config, images...) - pas apps ni docker, qui
#      ont leurs propres snapshots, ni logs (on garde la trace de l'incident), ni
#      netbird (etat du VPN utilise en direct par le service hote : y toucher
#      pourrait couper l'acces distant). Les conteneurs qui utilisent un volume
#      restaure sont arretes pendant la restauration puis relances.
#   4. relance de Ryvie (dev.sh / prod.sh) avec l'utilisateur de Ryvie, puis
#      verification que le backend repond.
#
# A lancer en root : sudo rollback.sh [--set /data/snapshot/<TS>] [--mode dev|prod]
# Code de sortie 0 seulement si Ryvie repond apres la restauration.
#
# Corrige (12/2026) : les sous-volumes n'etaient jamais restaures (find -printf
# '%f\\n' produisait un seul nom), la relance etait coupee par `| head -20`
# (SIGPIPE pendant npm install), et pm2 etait pilote en root au lieu de
# l'utilisateur de Ryvie.

set -uo pipefail

# --- Options ---
SET_PATH=""
MODE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --set) SET_PATH="${2:-}"; shift 2 ;;
    --mode) MODE="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: $(basename "$0") [--set /data/snapshot/<TS>] [--mode dev|prod]"
      echo "Sans --set : restaure le DERNIER set de /data/snapshot/"
      echo "Sans --mode : mode detecte via PM2 (prod par defaut)"
      exit 0 ;;
    *) echo "Option inconnue: $1"; exit 1 ;;
  esac
done

DATA_ROOT="/data"
SNAP_BASE="$DATA_ROOT/snapshot"
RYVIE_DIR="/opt/Ryvie"
SELF="$(readlink -f "$0")"

[[ $EUID -eq 0 ]] || exec sudo "$SELF" ${SET_PATH:+--set "$SET_PATH"} ${MODE:+--mode "$MODE"}

# Appele depuis le service PM2 (ex. par le backend) : arreter Ryvie tuerait aussi
# ce script. On se relance dans une unite systemd separee et on attend sa fin.
if [[ -z "${RYVIE_ROLLBACK_DETACHED:-}" ]] && grep -qE 'pm2-[^/]*\.service' /proc/self/cgroup 2>/dev/null \
   && command -v systemd-run >/dev/null 2>&1; then
  echo "↪️  Appel depuis le service PM2 : rollback relance dans une unite systemd separee"
  exec systemd-run --unit="ryvie-rollback-$(date +%s)" --collect --wait --pipe --quiet \
    --property=KillMode=process --setenv=RYVIE_ROLLBACK_DETACHED=1 \
    "$SELF" ${SET_PATH:+--set "$SET_PATH"} ${MODE:+--mode "$MODE"}
fi

RYVIE_USER=$(stat -c '%U' "$RYVIE_DIR" 2>/dev/null || echo ryvie)
RYVIE_GROUP=$(stat -c '%G' "$RYVIE_DIR" 2>/dev/null || echo ryvie)
# Commandes de l'utilisateur de Ryvie (pm2, npm...) : jamais en root
as_ryvie() { sudo -u "$RYVIE_USER" -H env PATH="/usr/local/bin:/usr/bin:/bin:$PATH" "$@"; }

# 0) Garde-fous
[[ "$(findmnt -no FSTYPE "$DATA_ROOT")" == "btrfs" ]] || { echo "❌ $DATA_ROOT n'est pas Btrfs"; exit 1; }
[[ -d "$SNAP_BASE" ]] || { echo "❌ Dossier snapshots introuvable: $SNAP_BASE"; exit 1; }

# 1) Choisir le set a restaurer
if [[ -z "$SET_PATH" ]]; then
  SET_PATH=$(find "$SNAP_BASE" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | tail -n1)
fi
[[ -n "$SET_PATH" && -d "$SET_PATH" ]] || { echo "❌ Aucun set valide trouvé."; exit 1; }
echo "📦 Set sélectionné : $SET_PATH"

# Mode : parametre, sinon detection via PM2, sinon prod
if [[ -z "$MODE" ]]; then
  if as_ryvie pm2 jlist 2>/dev/null | grep -q '"ryvie-backend-dev"'; then MODE=dev; else MODE=prod; fi
fi
echo "   Mode : $MODE"

# 2) Arreter Ryvie (processus PM2 de l'utilisateur de Ryvie)
echo "🛑 Arrêt de Ryvie..."
as_ryvie pm2 delete ryvie-backend-dev ryvie-frontend-dev ryvie-backend-prod ryvie-frontend-prod >/dev/null 2>&1 || true

# 3) Code de Ryvie
RYVIE_BACKUP="$SET_PATH/ryvie-code.tar.gz"
if [[ -f "$RYVIE_BACKUP" ]]; then
  [[ -f "$SET_PATH/ryvie-version.txt" ]] && echo "💾 Code de la version $(cat "$SET_PATH/ryvie-version.txt")"

  # node_modules et .git mis de cote (meme disque : simple renommage) puis remis :
  # le rollback ne depend plus d'Internet, npm install n'a qu'a les realigner.
  KEEP="$RYVIE_DIR/.rollback-keep"
  rm -rf "$KEEP"; mkdir -p "$KEEP"
  for rel in node_modules Ryvie-Back/node_modules Ryvie-Front/node_modules .git; do
    if [[ -e "$RYVIE_DIR/$rel" ]]; then
      mkdir -p "$KEEP/$(dirname "$rel")"
      mv "$RYVIE_DIR/$rel" "$KEEP/$rel"
    fi
  done

  echo "🗑️  Suppression du code actuel..."
  find "$RYVIE_DIR" -maxdepth 1 -mindepth 1 \
    ! -name 'data' ! -name '.rollback-keep' ! -name '.update-staging' ! -name 'netbird-data.json' \
    -exec rm -rf {} +

  echo "♻️  Restauration du code..."
  if ! tar -xzf "$RYVIE_BACKUP" -C "$(dirname "$RYVIE_DIR")" --overwrite; then
    echo "❌ Échec de l'extraction du code"
  fi

  for rel in node_modules Ryvie-Back/node_modules Ryvie-Front/node_modules .git; do
    if [[ -e "$KEEP/$rel" ]]; then
      mkdir -p "$RYVIE_DIR/$(dirname "$rel")"
      rm -rf "${RYVIE_DIR:?}/$rel"
      mv "$KEEP/$rel" "$RYVIE_DIR/$rel"
    fi
  done
  rm -rf "$KEEP"

  chown -R "$RYVIE_USER:$RYVIE_GROUP" "$RYVIE_DIR"
  find "$RYVIE_DIR/scripts" -type f -name "*.sh" -exec chmod +x {} \; 2>/dev/null || true
  echo "✅ Code restauré"
else
  echo "⚠️  Pas d'archive du code dans ce snapshot : seules les données seront restaurées"
fi

# 4) Etat systeme (Node.js, NodeSource, restic, pm2) - script du SET restaure
STATE_SH=""
for candidate in "$RYVIE_DIR/scripts/update/system-state.sh" "$(dirname "$SELF")/system-state.sh" \
                 "$(dirname "$SELF")/../update/system-state.sh" /usr/local/lib/ryvie/system-state.sh; do
  [[ -f "$candidate" ]] && { STATE_SH="$candidate"; break; }
done
if [[ -n "$STATE_SH" ]]; then
  echo "🧰 Restauration de l'état système..."
  bash "$STATE_SH" restore "$SET_PATH" || echo "⚠️  État système partiellement restauré"
fi

# 5) Sous-volumes /data de Ryvie (un nom par ligne)
mapfile -t NAMES < <(find "$SET_PATH" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
VOLUMES=()
for name in "${NAMES[@]}"; do
  case "$name" in
    apps|docker) echo "⏭️  Ignoré (géré par les snapshots d'apps) : $name" ;;
    logs) echo "⏭️  Ignoré : logs (on garde la trace de ce qui s'est passé)" ;;
    netbird) echo "⏭️  Ignoré : netbird (état du VPN, utilisé en direct par le service NetBird de l'hôte)" ;;
    *) VOLUMES+=("$name") ;;
  esac
done

if [[ ${#VOLUMES[@]} -gt 0 ]]; then
  # Conteneurs qui utilisent un volume restaure : arretes pendant la restauration
  # (sinon ils continuent d'ecrire dans l'ancien sous-volume supprime)
  STOPPED=()
  if command -v docker >/dev/null 2>&1; then
    for cid in $(docker ps -q 2>/dev/null); do
      mounts=$(docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$cid" 2>/dev/null)
      for name in "${VOLUMES[@]}"; do
        if [[ " $mounts" == *" $DATA_ROOT/$name/"* || " $mounts " == *" $DATA_ROOT/$name "* ]]; then
          STOPPED+=("$cid"); break
        fi
      done
    done
    if [[ ${#STOPPED[@]} -gt 0 ]]; then
      echo "⏸️  Arrêt des conteneurs qui utilisent ces volumes : $(docker inspect -f '{{.Name}}' "${STOPPED[@]}" | tr -d / | tr '\n' ' ')"
      docker stop -t 30 "${STOPPED[@]}" >/dev/null || true
    fi
  fi

  for name in "${VOLUMES[@]}"; do
    SRC="$SET_PATH/$name"
    DST="$DATA_ROOT/$name"
    if ! btrfs subvolume show "$SRC" &>/dev/null; then
      echo "⚠️  $SRC n'est pas un sous-volume Btrfs, ignoré"
      continue
    fi
    # L'etat actuel est renomme (pas supprime) tant que la restauration n'a pas reussi
    OLD="$DATA_ROOT/.$name.before-rollback"
    [[ -e "$OLD" ]] && { btrfs subvolume delete "$OLD" &>/dev/null || rm -rf "$OLD"; }
    [[ -e "$DST" ]] && mv "$DST" "$OLD"
    if btrfs subvolume snapshot "$SRC" "$DST" >/dev/null; then
      echo "♻️  Restauré : $name"
      btrfs subvolume delete "$OLD" &>/dev/null || rm -rf "$OLD"
    else
      echo "❌ Échec de la restauration de $name : état actuel remis en place"
      [[ -e "$OLD" ]] && mv "$OLD" "$DST"
    fi
  done

  if [[ ${#STOPPED[@]} -gt 0 ]]; then
    echo "▶️  Relance des conteneurs..."
    docker start "${STOPPED[@]}" >/dev/null || echo "⚠️  Certains conteneurs n'ont pas redémarré"
  fi
fi

# 6) Relance de Ryvie avec l'utilisateur de Ryvie (sortie complete dans le log)
LOG="/data/logs/rollback-$(date +%Y%m%d-%H%M%S).log"
mkdir -p /data/logs
echo "🔄 Relance de Ryvie ($MODE.sh, log : $LOG)..."
SCRIPT="$RYVIE_DIR/scripts/lifecycle/$MODE.sh"
[[ -f "$SCRIPT" ]] || SCRIPT="$RYVIE_DIR/scripts/lifecycle/prod.sh"
if ! (cd "$RYVIE_DIR" && as_ryvie bash "$SCRIPT" >> "$LOG" 2>&1); then
  echo "⚠️  $MODE.sh a signalé une erreur (voir $LOG)"
fi

# 7) Verification : le backend doit repondre
echo "🩺 Vérification du démarrage..."
for _ in $(seq 1 60); do
  if [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://localhost:3002/api/health/ready)" == 200 ]]; then
    echo "✅ Rollback terminé : Ryvie répond (set $SET_PATH)"
    exit 0
  fi
  sleep 5
done
echo "❌ Rollback terminé mais Ryvie ne répond pas après 5 min (voir $LOG)"
exit 1
