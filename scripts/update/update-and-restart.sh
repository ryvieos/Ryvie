#!/bin/bash
set -euo pipefail

# Script d'update Ryvie - Exécution externe indépendante du backend
# Usage: ./update-and-restart.sh <target_version> [--mode dev|prod]

TARGET_VERSION="${1:-}"
MODE="${2:-prod}"

if [[ -z "$TARGET_VERSION" ]]; then
  echo "❌ Usage: $0 <target_version> [--mode dev|prod]"
  echo "   Exemple: $0 v0.1.6 --mode dev"
  exit 1
fi

# Normaliser le mode
if [[ "$MODE" == "--mode" ]]; then
  MODE="${3:-prod}"
fi

RYVIE_DIR="/opt/Ryvie"
TEMP_DIR="$RYVIE_DIR/.update-staging"
GITHUB_REPO="ryvieos/Ryvie"
SNAPSHOT_PATH=""
# Filet de securite : une fois le snapshot pris, toute erreur inattendue ou tout
# arret brutal (SIGTERM...) declenche le rollback (voir arm_rollback_traps).
ROLLBACK_ARMED=0
ROLLING_BACK=0

# Créer le dossier de logs s'il n'existe pas
mkdir -p /data/logs

# Etat persistant (survit a un redemarrage, hors de /data qui peut etre restaure) :
#   update-in-progress : mise a jour en cours -> si la machine redemarre au milieu,
#                        recover-interrupted-update.sh fait le rollback au boot
#   last-update.json   : issue de la derniere mise a jour (succes, rollback...)
STATE_DIR="/var/lib/ryvie"
IN_PROGRESS="$STATE_DIR/update-in-progress"
REPORT="$STATE_DIR/last-update.json"
sudo install -d -m 0755 -o "$(id -un)" -g "$(id -gn)" "$STATE_DIR" 2>/dev/null || true
FROM_VERSION=$(grep -oP '"version":\s*"\K[^"]+' "/opt/Ryvie/package.json" 2>/dev/null || echo "inconnue")

# Une seule mise a jour a la fois (dossier-verrou avec PID ; un PID mort = verrou perime)
LOCK_DIR="/tmp/ryvie-update.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  OTHER=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  # Meme PID = relais depuis l'ancien script (exec) : le verrou est deja a nous
  if [[ -n "$OTHER" && "$OTHER" != "$$" ]] && kill -0 "$OTHER" 2>/dev/null; then
    echo "❌ Une mise à jour est déjà en cours (PID $OTHER)"
    exit 1
  fi
  rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR"
fi
echo $$ > "$LOCK_DIR/pid"

# En relais (voir plus bas), on continue dans le log de l'ancien script
LOG_FILE="${RYVIE_UPDATE_LOG:-/data/logs/update-$(date +%Y%m%d-%H%M%S).log}"
STATUS_FILE="/tmp/ryvie-update-status.json"

# Fonction de logging
log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

# Fonction pour mettre à jour le statut (visible par le frontend)
update_status() {
  local step="$1"
  local message="$2"
  local progress="${3:-0}"
  
  cat > "$STATUS_FILE" <<EOF
{
  "step": "$step",
  "message": "$message",
  "progress": $progress,
  "timestamp": "$(date -Iseconds)",
  "logFile": "$LOG_FILE"
}
EOF
  log "$message"
}

# Rapport de la derniere mise a jour (lu par l'interface / pour diagnostic)
write_report() {
  local status="$1" reason="${2:-}"
  cat > "$REPORT.tmp" <<EOF2
{
  "status": "$status",
  "from": "$FROM_VERSION",
  "target": "$TARGET_VERSION",
  "mode": "$MODE",
  "reason": "$(printf '%s' "$reason" | sed 's/\\/\\\\/g; s/"/\\"/g')",
  "snapshot": "$SNAPSHOT_PATH",
  "log": "$LOG_FILE",
  "date": "$(date -Iseconds)"
}
EOF2
  mv -f "$REPORT.tmp" "$REPORT" 2>/dev/null || true
}

# Fonction de nettoyage
cleanup() {
  # Liberer le verrou s'il est a nous
  [[ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" == "$$" ]] && rm -rf "$LOCK_DIR"
  if [[ -d "$TEMP_DIR" ]]; then
    log "🧹 Nettoyage du dossier temporaire..."
    rm -rf "$TEMP_DIR" || true
  fi
  # Supprimer le fichier flag pour que Caddy arrête de rediriger
  if [[ -e /tmp/ryvie-updating ]]; then
    rm -rf /tmp/ryvie-updating || true
    log "🧹 Fichier flag supprimé (cleanup)"
  fi
}

# Fonction de rollback
rollback() {
  # Une seule fois, et sans que ses propres erreurs relancent un rollback
  if [[ "$ROLLING_BACK" -eq 1 ]]; then return 0; fi
  ROLLING_BACK=1
  trap - ERR TERM INT HUP
  set +e

  echo ""
  echo "═══════════════════════════════════════════════════════════════"
  echo "⚠️  ERREUR DÉTECTÉE PENDANT LA MISE À JOUR"
  echo "🔄 RETOUR À LA VERSION PRÉCÉDENTE EN COURS..."
  echo "═══════════════════════════════════════════════════════════════"
  echo ""
  
  update_status "rollback" "Erreur détectée - Restauration en cours" 0
  log "❌ Erreur détectée, rollback en cours..."
  
  # node_modules mis de cote pendant l'update : les remettre avant la restauration
  for rel in Ryvie-Back/node_modules Ryvie-Front/node_modules; do
    if [[ -n "${KEEP_DIR:-}" && -d "$KEEP_DIR/$rel" && ! -e "$RYVIE_DIR/$rel" ]]; then
      mkdir -p "$RYVIE_DIR/$(dirname "$rel")" && mv "$KEEP_DIR/$rel" "$RYVIE_DIR/$rel"
    fi
  done

  if [[ -n "$SNAPSHOT_PATH" && -d "$SNAPSHOT_PATH" ]]; then
    log "🔄 Restauration du snapshot: $SNAPSHOT_PATH"
    log "📦 Restauration des données et du code..."
    
    # rollback.sh le plus fiable disponible (le code de /opt/Ryvie peut etre incomplet)
    local rb=""
    for candidate in "$RYVIE_DIR/scripts/snapshots/rollback.sh" /usr/local/lib/ryvie/rollback.sh \
                     "${STAGING_DIR:-/nonexistent}/scripts/snapshots/rollback.sh"; do
      [[ -f "$candidate" ]] && { rb="$candidate"; break; }
    done
    if [[ -n "$rb" ]] && sudo bash "$rb" --set "$SNAPSHOT_PATH" --mode "$MODE" 2>&1 | tee -a "$LOG_FILE"; [[ -n "$rb" && "${PIPESTATUS[0]}" -eq 0 ]]; then
      echo ""
      echo "═══════════════════════════════════════════════════════════════"
      echo "✅ ROLLBACK TERMINÉ AVEC SUCCÈS"
      echo "📌 Le système a été restauré à la version précédente"
      echo "💡 Consultez les logs pour plus de détails: $LOG_FILE"
      echo "═══════════════════════════════════════════════════════════════"
      echo ""
      log "✅ Rollback terminé avec succès"
      write_report "rolled_back" "${ROLLBACK_REASON:-erreur pendant la mise a jour}"
    else
      echo ""
      echo "═══════════════════════════════════════════════════════════════"
      echo "❌ ERREUR CRITIQUE: Le rollback a échoué"
      echo "⚠️  Intervention manuelle requise"
      echo "📋 Log: $LOG_FILE"
      echo "═══════════════════════════════════════════════════════════════"
      echo ""
      log "❌ ERREUR CRITIQUE: Rollback échoué"
      write_report "rollback_failed" "${ROLLBACK_REASON:-erreur pendant la mise a jour}"
    fi
  else
    log "⚠️ Pas de snapshot disponible pour rollback"
    log "🔄 Tentative de relance manuelle de Ryvie..."
    
    # Arrêter les processus actuels
    pm2 stop all 2>/dev/null || true
    pm2 delete all 2>/dev/null || true
    
    # Relancer selon le mode
    if [[ "$MODE" == "dev" ]]; then
      cd "$RYVIE_DIR" && ./scripts/lifecycle/dev.sh >> "$LOG_FILE" 2>&1 &
    else
      cd "$RYVIE_DIR" && ./scripts/lifecycle/prod.sh >> "$LOG_FILE" 2>&1 &
    fi
    
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "⚠️  ROLLBACK PARTIEL"
    echo "📌 Pas de snapshot disponible, redémarrage du système actuel"
    write_report "failed_no_snapshot" "${ROLLBACK_REASON:-erreur pendant la mise a jour}"
    echo "💡 Consultez les logs: $LOG_FILE"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
  fi
  
  # Le rollback a eu lieu (ou a ete tente) : la mise a jour n'est plus "en cours"
  rm -f "$IN_PROGRESS"
  cleanup
  exit 1
}

# Sortie du script : si elle se fait en erreur alors que le rollback est arme
# (ex. erreur dans une fonction, que le trap ERR ne voit pas sans set -E),
# on restaure quand meme ; sinon simple nettoyage.
on_exit() {
  local rc=$?
  if [[ "$rc" -ne 0 && "$ROLLBACK_ARMED" -eq 1 && "$ROLLING_BACK" -eq 0 ]]; then
    log "❌ Sortie inattendue du script (code $rc)"
    ROLLBACK_REASON="sortie inattendue (code $rc)"
    rollback
  fi
  cleanup
}
trap on_exit EXIT

# Arret brutal (SIGTERM de systemd, Ctrl+C...) : rollback si l'ancien code a pu
# etre touche, sinon simple nettoyage. Avant ce correctif, un SIGTERM ne
# declenchait que cleanup() : la box restait a moitie mise a jour et arretee.
on_signal() {
  local sig="$1"
  if [[ "$ROLLBACK_ARMED" -eq 1 && "$ROLLING_BACK" -eq 0 ]]; then
    log "❌ Mise a jour interrompue par le signal $sig"
    ROLLBACK_REASON="interrompue par le signal $sig"
    rollback
  fi
  exit 143
}

# Erreur inattendue (set -e) apres le snapshot : rollback au lieu de laisser la
# box sans code fonctionnel (ex. echec de copie apres suppression de l'ancien code).
on_error() {
  local line="$1" cmd="$2"
  if [[ "$ROLLBACK_ARMED" -eq 1 && "$ROLLING_BACK" -eq 0 ]]; then
    log "❌ Erreur inattendue ligne $line : $cmd"
    ROLLBACK_REASON="erreur ligne $line : $cmd"
    rollback
  fi
}

arm_rollback_traps() {
  ROLLBACK_ARMED=1
  trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
  trap 'on_signal TERM' TERM
  trap 'on_signal INT' INT
  trap 'on_signal HUP' HUP
}

disarm_rollback_traps() {
  ROLLBACK_ARMED=0
  trap - ERR TERM INT HUP
}

# Avant le snapshot, rien n'est modifie : un arret = simple nettoyage
trap 'cleanup; exit 143' TERM INT HUP

# Créer un fichier flag pour indiquer qu'une mise à jour est en cours
# Ce fichier sera utilisé par Caddy pour rediriger vers le monitoring
# Nettoyer d'abord au cas où un dossier résiduel existe (problème Docker)
rm -rf /tmp/ryvie-updating 2>/dev/null || true
touch /tmp/ryvie-updating
log "🚩 Fichier flag créé: /tmp/ryvie-updating"

update_status "starting" "Démarrage de la mise à jour vers $TARGET_VERSION" 5
log "═══════════════════════════════════════════════════════════════"
log "🚀 DÉBUT DE LA MISE À JOUR RYVIE"
log "═══════════════════════════════════════════════════════════════"
log "Version cible: $TARGET_VERSION"
log "Mode: $MODE"
log "Log file: $LOG_FILE"
log "═══════════════════════════════════════════════════════════════"

# ---------------------------------------------------------------------------
# RELAIS : le script INSTALLE ne fait que telecharger et extraire la nouvelle
# version (rien n'est modifie), puis passe la main au script de cette nouvelle
# version, qui fait tout le reste (snapshot, remplacement, rollback...). Un bug
# de la logique de mise a jour est ainsi toujours corrige par la version qui
# s'installe. Contrat a garder dans les versions suivantes : arguments
# "<version> --mode dev|prod" et variables RYVIE_UPDATE_HANDOFF=1,
# RYVIE_UPDATE_STAGING (dossier extrait), RYVIE_UPDATE_LOG (log en cours).
# ---------------------------------------------------------------------------
if [[ "${RYVIE_UPDATE_HANDOFF:-0}" == "1" && -d "${RYVIE_UPDATE_STAGING:-}" ]]; then
  STAGING_DIR="$RYVIE_UPDATE_STAGING"
  log "↪️  Relais reçu : la mise à jour continue avec le script de la version $TARGET_VERSION"
else
  # 1. Télécharger la release (rien n'est encore modifié : un échec ici arrête
  #    simplement la mise à jour)
  update_status "downloading" "Téléchargement de la version $TARGET_VERSION" 30

  # Nettoyer et créer le dossier temporaire
  [[ -d "$TEMP_DIR" ]] && rm -rf "$TEMP_DIR"
  mkdir -p "$TEMP_DIR"

  # URL du tarball auto-généré par GitHub
  TARBALL_URL="https://api.github.com/repos/$GITHUB_REPO/tarball/$TARGET_VERSION"
  TARBALL_PATH="$TEMP_DIR/$TARGET_VERSION.tar.gz"

  # Télécharger (avec token si disponible)
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    curl -fL -H "Authorization: token $GITHUB_TOKEN" -o "$TARBALL_PATH" "$TARBALL_URL" >> "$LOG_FILE" 2>&1
  else
    curl -fL -o "$TARBALL_PATH" "$TARBALL_URL" >> "$LOG_FILE" 2>&1
  fi

  log "✅ Téléchargement terminé"

  # 2. Extraire l'archive
  update_status "extracting" "Extraction des fichiers" 40
  STAGING_DIR="$TEMP_DIR/extracted"
  mkdir -p "$STAGING_DIR"
  tar -xzf "$TARBALL_PATH" -C "$STAGING_DIR" --strip-components=1 >> "$LOG_FILE" 2>&1
  log "✅ Extraction terminée"

  # Passage de relais au script de la nouvelle version, s'il sait le prendre
  NEW_SCRIPT="$STAGING_DIR/scripts/update/update-and-restart.sh"
  if [[ -f "$NEW_SCRIPT" ]] && grep -q 'RYVIE_UPDATE_HANDOFF' "$NEW_SCRIPT"; then
    log "↪️  Relais vers le script de mise à jour de la version $TARGET_VERSION"
    trap - EXIT TERM INT HUP   # le dossier temporaire et le verrou passent au nouveau script
    export RYVIE_UPDATE_HANDOFF=1 RYVIE_UPDATE_STAGING="$STAGING_DIR" RYVIE_UPDATE_LOG="$LOG_FILE"
    exec bash "$NEW_SCRIPT" "$TARGET_VERSION" --mode "$MODE"
  fi
  log "ℹ️  Le script de la version $TARGET_VERSION ne prend pas le relais : il continue ici"
fi

# 3. Créer un snapshot de sécurité, avec le snapshot.sh de la NOUVELLE version
#    s'il existe : un bug du snapshot est ainsi corrigé par la version qui
#    s'installe (avant, le snapshot.sh installé, appelé avant le téléchargement,
#    pouvait bloquer toutes les mises à jour, sans possibilité de correctif).
update_status "snapshot" "Création du snapshot de sécurité" 45
SNAPSHOT_SH="$STAGING_DIR/scripts/snapshots/snapshot.sh"
[[ -f "$SNAPSHOT_SH" ]] || SNAPSHOT_SH="$RYVIE_DIR/scripts/snapshots/snapshot.sh"
log "  Script de snapshot : $SNAPSHOT_SH"
SNAPSHOT_OUTPUT=$(sudo bash "$SNAPSHOT_SH" 2>&1 || true)
echo "$SNAPSHOT_OUTPUT" >> "$LOG_FILE"

if echo "$SNAPSHOT_OUTPUT" | grep -q "SNAPSHOT_PATH="; then
  SNAPSHOT_PATH=$(echo "$SNAPSHOT_OUTPUT" | grep "SNAPSHOT_PATH=" | cut -d'=' -f2)
  log "✅ Snapshot créé: $SNAPSHOT_PATH"
else
  if [[ "${RYVIE_UPDATE_ALLOW_NO_SNAPSHOT:-0}" == "1" ]]; then
    log "⚠️ Snapshot non créé, continuation SANS filet de sécurité (RYVIE_UPDATE_ALLOW_NO_SNAPSHOT=1)"
  else
    # Rien n'a encore ete modifie : on s'arrete proprement, la box reste intacte
    log "❌ Snapshot impossible : mise à jour annulée, rien n'a été modifié"
    log "   (détails ci-dessus ; vérifiez l'espace disque et les copies de secours des restaurations)"
    update_status "error" "Mise à jour annulée : impossible de créer le snapshot de sécurité (rien n'a été modifié)" 0
    write_report "aborted_no_snapshot" "snapshot impossible"
    exit 1
  fi
fi

# Marqueur persistant : si la machine s'arrete pendant la suite, le rollback
# sera fait au prochain demarrage (recover-interrupted-update.sh)
cat > "$IN_PROGRESS" <<EOF2
TARGET_VERSION=$TARGET_VERSION
FROM_VERSION=$FROM_VERSION
MODE=$MODE
SNAPSHOT_PATH=$SNAPSHOT_PATH
LOG_FILE=$LOG_FILE
PID=$$
STARTED=$(date -Iseconds)
EOF2

# A partir d'ici l'installation peut etre modifiee : toute erreur ou tout arret
# brutal declenche le rollback (snapshot si disponible, sinon relance de l'existant)
arm_rollback_traps

# 4. Supprimer l'ancien code (sauf /data, node_modules, .git)
# Les node_modules de Ryvie-Back et Ryvie-Front sont mis de cote puis remis
# (avant, ils partaient avec leur dossier : npm install complet a chaque update,
# et un rollback sans Internet etait impossible).
log "🗑️  Suppression de l'ancien code..."
cd "$RYVIE_DIR"
KEEP_DIR="$TEMP_DIR/keep"
mkdir -p "$KEEP_DIR"
for rel in Ryvie-Back/node_modules Ryvie-Front/node_modules; do
  if [[ -d "$RYVIE_DIR/$rel" ]]; then
    mkdir -p "$KEEP_DIR/$(dirname "$rel")"
    mv "$RYVIE_DIR/$rel" "$KEEP_DIR/$rel"
  fi
done
find . -maxdepth 1 -mindepth 1 \
  ! -name 'data' \
  ! -name 'node_modules' \
  ! -name '.git' \
  ! -name '.update-staging' \
  ! -name 'netbird-data.json' \
  -exec rm -rf {} + 2>/dev/null || true
log "✅ Ancien code supprimé"

# Note: Les fichiers de config frontend sont dans /data/config/frontend-view (persistants)
echo "ℹ️  Fichiers de config frontend dans /data/config/frontend-view (persistants)"

# 5. Sauvegarder les permissions actuelles
update_status "permissions" "Sauvegarde des permissions" 50
CURRENT_USER=$(stat -c '%U' "$RYVIE_DIR" 2>/dev/null || stat -f '%Su' "$RYVIE_DIR" 2>/dev/null || echo "ryvie")
CURRENT_GROUP=$(stat -c '%G' "$RYVIE_DIR" 2>/dev/null || stat -f '%Sg' "$RYVIE_DIR" 2>/dev/null || echo "ryvie")
log "  Propriétaire actuel: $CURRENT_USER:$CURRENT_GROUP"

# 6. Copier la nouvelle version
update_status "applying" "Application de la nouvelle version" 55
cp -rf "$STAGING_DIR"/* "$RYVIE_DIR/"
for rel in Ryvie-Back/node_modules Ryvie-Front/node_modules; do
  if [[ -d "$KEEP_DIR/$rel" && ! -e "$RYVIE_DIR/$rel" && -d "$RYVIE_DIR/$(dirname "$rel")" ]]; then
    mv "$KEEP_DIR/$rel" "$RYVIE_DIR/$rel"
  fi
done
log "✅ Nouvelle version appliquée"

# 7. Restaurer les permissions
log "🔐 Restauration des permissions..."
if [ "$CURRENT_USER" != "$(whoami)" ]; then
  log "  ⚠️  Changement de propriétaire nécessaire (sudo requis)"
  sudo chown -R "$CURRENT_USER:$CURRENT_GROUP" "$RYVIE_DIR"
else
  chown -R "$CURRENT_USER:$CURRENT_GROUP" "$RYVIE_DIR" 2>/dev/null || true
fi

# Rendre les scripts exécutables
find "$RYVIE_DIR/scripts" -type f -name "*.sh" -exec chmod +x {} \; 2>/dev/null || true
log "  Permissions restaurs ($CURRENT_USER:$CURRENT_GROUP)"

# 8. Mettre jour le package.json racine avec la version
if [[ "$TARGET_VERSION" =~ ^v?([0-9]+\.[0-9]+\.[0-9]+[a-zA-Z0-9._-]*) ]]; then
  SEMVER="${BASH_REMATCH[1]}"
  log "  Mise jour de package.json avec version $SEMVER..."

  cat > "$RYVIE_DIR/package.json" <<EOF
{
  "name": "ryvie",
  "version": "$SEMVER"
}
EOF
fi

# 8.5. Patcher prod.sh pour s'assurer qu'il installe les devDependencies
log "🔧 Patch de prod.sh pour compatibilité..."
if [[ -f "$RYVIE_DIR/scripts/lifecycle/prod.sh" ]]; then
  # Remplacer toutes les occurrences de "npm install" (sans --include=dev) par "npm install --include=dev"
  # Cela garantit que les devDependencies sont installées pour le build
  sed -i 's/npm install$/npm install --include=dev/g' "$RYVIE_DIR/scripts/lifecycle/prod.sh"
  chmod +x "$RYVIE_DIR/scripts/lifecycle/prod.sh"
  log "✅ prod.sh patché"
fi

# 9. Générer les fichiers de configuration frontend avant le build
log "� Génération des fichiers de configuration frontend..."
if bash "$RYVIE_DIR/scripts/lifecycle/generate-frontend-config.sh" >> "$LOG_FILE" 2>&1; then
  log "✅ Fichiers de configuration générés"
else
  log "⚠️  Génération des configs frontend échouée (non critique, le backend les créera)"
fi

# 10. Rebuild et redmarrage
update_status "building" "Installation des dépendances et compilation" 60

log "🔄 Lancement du script de démarrage en mode $MODE..."

if [[ "$MODE" == "dev" ]]; then
  if ! bash "$RYVIE_DIR/scripts/lifecycle/dev.sh" >> "$LOG_FILE" 2>&1; then
    log "❌ Erreur lors du build/redémarrage en mode dev"
    ROLLBACK_REASON="echec de dev.sh (installation, build ou demarrage)"
    log "⚠️  UNE ERREUR S'EST PRODUITE PENDANT LA MISE À JOUR"
    log "🔄 RETOUR À LA VERSION PRÉCÉDENTE EN COURS..."
    rollback
  fi
else
  if ! bash "$RYVIE_DIR/scripts/lifecycle/prod.sh" >> "$LOG_FILE" 2>&1; then
    log "❌ Erreur lors du build/redémarrage en mode prod"
    ROLLBACK_REASON="echec de prod.sh (installation, build ou demarrage)"
    log "📋 Dernières lignes du log:"
    tail -n 50 "$LOG_FILE" | tee -a "$LOG_FILE"
    log "⚠️  UNE ERREUR S'EST PRODUITE PENDANT LA MISE À JOUR"
    log "🔄 RETOUR À LA VERSION PRÉCÉDENTE EN COURS..."
    rollback
  fi
fi

log "✅ Script de démarrage terminé avec succès"

# Vérifier que les node_modules sont bien installés
log "🔍 Vérification de l'installation des dépendances..."
if [ ! -d "$RYVIE_DIR/Ryvie-Back/node_modules" ]; then
  log "❌ ERREUR: node_modules du backend non installé!"
  log "🔄 RETOUR À LA VERSION PRÉCÉDENTE EN COURS..."
  rollback
fi

if [ ! -d "$RYVIE_DIR/Ryvie-Front/node_modules" ]; then
  log "❌ ERREUR: node_modules du frontend non installé!"
  log "🔄 RETOUR À LA VERSION PRÉCÉDENTE EN COURS..."
  rollback
fi

log "✅ Dépendances backend et frontend correctement installées"

update_status "health_check" "Vérification du démarrage" 80

# 10. Health check intelligent avec détection rapide

# Déterminer les processus et logs selon le mode
if [[ "$MODE" == "dev" ]]; then
  BACKEND_PROCESS="ryvie-backend-dev"
  BACKEND_LOG="/data/logs/backend-dev-error.log"
else
  BACKEND_PROCESS="ryvie-backend-prod"
  BACKEND_LOG="/data/logs/backend-prod-error-0.log"
fi

# Fonction de health check intelligent
# Attend que le backend signale que TOUS ses services sont initialisés via /api/health/ready
perform_health_check() {
  local max_wait=600  # Timeout de sécurité (10 minutes - Keycloak peut prendre du temps au premier démarrage)
  local start_time; start_time=$(date +%s)
  local check_interval=3
  local health_check_start_timestamp; health_check_start_timestamp=$(date '+%Y-%m-%dT%H:%M')
  
  log "  Surveillance active (timeout sécurité: ${max_wait}s)..."
  log "  Attente que tous les services backend soient initialisés..."
  log "  Timestamp de référence: $health_check_start_timestamp"
  
  while true; do
    local current_time; current_time=$(date +%s)
    local elapsed=$((current_time - start_time))
    
    # 1. Vérifier les erreurs critiques dans les logs RÉCENTS uniquement
    if [[ -f "$BACKEND_LOG" ]]; then
      local recent_errors; recent_errors=$(grep "$health_check_start_timestamp" "$BACKEND_LOG" 2>/dev/null | tail -n 50 || echo "")
      
      if [[ -n "$recent_errors" ]]; then
        # Erreurs critiques qui nécessitent un rollback immédiat
        if echo "$recent_errors" | grep -qiE "(Cannot find module.*dist/index\.js|ENOENT.*dist/index|MODULE_NOT_FOUND.*dist|Error: Cannot find module|CRITICAL.*environment variable.*required|Fatal error|Segmentation fault|EADDRINUSE|listen EADDRINUSE)"; then
          log "  ❌ ERREUR CRITIQUE détectée dans les logs RÉCENTS après ${elapsed}s!"
          echo "$recent_errors" | tail -n 10 >> "$LOG_FILE"
          return 1
        fi
        
        # PM2 a arrêté le processus
        if echo "$recent_errors" | grep -qiE "(Script.*had too many unstable restarts|stopped|errored)"; then
          log "  ❌ PM2 a arrêté le processus après ${elapsed}s!"
          echo "$recent_errors" | tail -n 10 >> "$LOG_FILE"
          return 1
        fi
      fi
    fi
    
    # 2. Vérifier le statut PM2
    local backend_status; backend_status=$(pm2 jlist 2>/dev/null | jq -r ".[] | select(.name==\"$BACKEND_PROCESS\") | .pm2_env.status" 2>/dev/null || echo "not_found")
    local restart_count; restart_count=$(pm2 jlist 2>/dev/null | jq -r ".[] | select(.name==\"$BACKEND_PROCESS\") | .pm2_env.restart_time" 2>/dev/null || echo "0")
    
    # Processus en erreur ou arrêté
    if [[ "$backend_status" == "stopped" ]] || [[ "$backend_status" == "errored" ]]; then
      log "  ❌ Backend en état $backend_status après ${elapsed}s"
      return 1
    fi
    
    # Trop de redémarrages
    if [[ "$restart_count" -gt 5 ]]; then
      log "  ❌ Backend a redémarré $restart_count fois après ${elapsed}s"
      return 1
    fi
    
    # 3. Si le backend est online, vérifier la readiness complète via /api/health/ready
    if [[ "$backend_status" == "online" ]] && [[ $elapsed -ge 5 ]]; then
      if command -v curl >/dev/null 2>&1; then
        local http_code; http_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 http://localhost:3002/api/health/ready 2>/dev/null || echo "000")
        
        # 200 = tous les services sont initialisés (Keycloak, AppStore, etc.)
        if [[ "$http_code" == "200" ]]; then
          log "  ✅ Backend entièrement initialisé (tous les services prêts) après ${elapsed}s"
          log "  Backend: status=$backend_status, restarts=$restart_count"
          return 0
        fi
        
        # 503 = backend en cours d'initialisation (Keycloak, AppStore, etc.)
        if [[ "$http_code" == "503" ]]; then
          log "  ⏳ Backend en cours d'initialisation des services... (${elapsed}s écoulées)"
        fi
        
        # 500/502 = erreur serveur
        if [[ "$http_code" == "500" ]] || [[ "$http_code" == "502" ]]; then
          log "  ⚠️  Backend répond avec erreur HTTP $http_code après ${elapsed}s (on continue d'attendre)"
        fi
        
        # 000 = pas encore de réponse HTTP (serveur pas encore en écoute)
        if [[ "$http_code" == "000" ]]; then
          log "  ⏳ Backend pas encore en écoute HTTP... (${elapsed}s écoulées)"
        fi
      else
        # Pas de curl, fallback: on fait confiance au statut PM2 + attente supplémentaire
        if [[ $elapsed -ge 60 ]]; then
          log "  ✅ Backend online (PM2) depuis ${elapsed}s (pas de curl pour vérifier readiness)"
          log "  Backend: status=$backend_status, restarts=$restart_count"
          return 0
        fi
      fi
    fi
    
    # 4. Timeout de sécurité atteint
    if [[ $elapsed -ge $max_wait ]]; then
      log "  ⚠️  Timeout de sécurité atteint (${max_wait}s) - backend: $backend_status"
      if [[ "$backend_status" == "online" ]]; then
        # Vérifier une dernière fois si le backend répond au moins sur /api/health
        local fallback_code; fallback_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 http://localhost:3002/api/health 2>/dev/null || echo "000")
        if [[ "$fallback_code" == "200" ]]; then
          log "  ⚠️  Backend répond sur /api/health mais pas encore ready - on continue quand même"
          log "  ℹ️  Certains services peuvent encore être en cours d'initialisation"
          return 0
        fi
        log "  ❌ Backend online (PM2) mais ne répond pas du tout après ${max_wait}s"
        return 1
      else
        log "  ❌ Timeout et backend pas online: $backend_status"
        return 1
      fi
    fi
    
    # Attendre avant la prochaine vérification
    sleep $check_interval
  done
}

# Exécuter le health check
if ! perform_health_check; then
  log "⚠️  UNE ERREUR S'EST PRODUITE AU DÉMARRAGE"
  ROLLBACK_REASON="Ryvie ne demarre pas correctement (health check)"
  log "🔄 RETOUR À LA VERSION PRÉCÉDENTE EN COURS..."
  rollback
fi

update_status "restarting" "Redémarrage du système en cours..." 95
log "📊 Le système fonctionne correctement, redémarrage en cours"

# Mise a jour validee : plus de rollback automatique a partir d'ici
disarm_rollback_traps
rm -f "$IN_PROGRESS"
write_report "success"

# 11. Nettoyage
cleanup

# 12. Supprimer le snapshot si tout s'est bien passé
if [[ -n "$SNAPSHOT_PATH" && -d "$SNAPSHOT_PATH" ]]; then
  log "🧹 Suppression du snapshot de sécurité..."
  # Supprimer les sous-volumes enfants d'abord
  if compgen -G "$SNAPSHOT_PATH/*" > /dev/null; then
    log "  -> Suppression des sous-volumes BTRFS..."
    sudo btrfs subvolume delete "$SNAPSHOT_PATH"/* 2>/dev/null || true
  fi
  # Supprimer l'archive du code et le dossier parent
  log "  -> Suppression du dossier snapshot..."
  sudo rm -rf "$SNAPSHOT_PATH" 2>/dev/null || true
  log "✅ Snapshot supprimé"
fi

log "⏳ Attente de 15s pour la stabilisation des services..."
sleep 15
update_status "done" "Mise à jour terminée avec succès" 100

# Supprimer le fichier flag pour que Caddy arrête de rediriger
if [[ -e /tmp/ryvie-updating ]]; then
  rm -rf /tmp/ryvie-updating
  log "✅ Fichier flag supprimé"
fi

log "========================================="
log "✅ Mise à jour terminée avec succès"
log "   Version: $TARGET_VERSION"
log "   Log complet: $LOG_FILE"
log "========================================="
