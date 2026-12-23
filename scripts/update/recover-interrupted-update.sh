#!/bin/bash
# Reprise apres une mise a jour de Ryvie interrompue (coupure de courant,
# redemarrage, processus tue sans pouvoir faire son rollback...).
#
# Lance au demarrage par ryvie-update-recovery.service (root), seulement si le
# marqueur /var/lib/ryvie/update-in-progress existe. Il restaure le snapshot
# pris au debut de la mise a jour, puis efface le marqueur et ecrit le rapport
# /var/lib/ryvie/last-update.json. La mise a jour pourra etre relancee plus tard.
#
# Installe dans /usr/local/lib/ryvie/ (hors de /opt/Ryvie, qui peut etre a moitie
# remplace au moment de la reprise) par install-update-safety.sh.

set -uo pipefail

STATE_DIR="/var/lib/ryvie"
IN_PROGRESS="$STATE_DIR/update-in-progress"
REPORT="$STATE_DIR/last-update.json"
LIB_DIR="/usr/local/lib/ryvie"
RYVIE_DIR="/opt/Ryvie"

[[ -f "$IN_PROGRESS" ]] || exit 0

get() { grep -m1 "^$1=" "$IN_PROGRESS" | cut -d= -f2-; }
TARGET_VERSION=$(get TARGET_VERSION)
FROM_VERSION=$(get FROM_VERSION)
MODE=$(get MODE)
SNAPSHOT_PATH=$(get SNAPSHOT_PATH)
UPDATE_LOG=$(get LOG_FILE)
PID=$(get PID)

# La mise a jour tourne encore (service lance a la main pendant une update) : ne rien faire
if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null && grep -q 'update-and-restart' "/proc/$PID/cmdline" 2>/dev/null; then
  echo "Mise a jour en cours (PID $PID) : rien a reprendre"
  exit 0
fi

mkdir -p /data/logs
LOG="/data/logs/update-recovery-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

echo "═══════════════════════════════════════════════════════════════"
echo "🔁 Mise à jour interrompue détectée : $FROM_VERSION -> $TARGET_VERSION (mode $MODE)"
echo "   Log de la mise à jour : ${UPDATE_LOG:-?}"
echo "   Snapshot : ${SNAPSHOT_PATH:-aucun}"
echo "═══════════════════════════════════════════════════════════════"

report() {
  local status="$1" reason="$2"
  cat > "$REPORT.tmp" <<EOF
{
  "status": "$status",
  "from": "$FROM_VERSION",
  "target": "$TARGET_VERSION",
  "mode": "$MODE",
  "reason": "$reason",
  "snapshot": "$SNAPSHOT_PATH",
  "log": "$UPDATE_LOG",
  "recovery_log": "$LOG",
  "date": "$(date -Iseconds)"
}
EOF
  mv -f "$REPORT.tmp" "$REPORT"
}

if [[ -z "$SNAPSHOT_PATH" || ! -d "$SNAPSHOT_PATH" ]]; then
  echo "❌ Snapshot introuvable : restauration impossible, intervention manuelle requise"
  report "rollback_failed" "mise a jour interrompue et snapshot introuvable"
  rm -f "$IN_PROGRESS"
  exit 1
fi

# rollback.sh le plus fiable disponible : copie installee hors de /opt/Ryvie,
# sinon celui de /opt/Ryvie, sinon celui de l'archive du code du snapshot
ROLLBACK=""
for candidate in "$LIB_DIR/rollback.sh" "$RYVIE_DIR/scripts/snapshots/rollback.sh"; do
  [[ -f "$candidate" ]] && { ROLLBACK="$candidate"; break; }
done
if [[ -z "$ROLLBACK" && -f "$SNAPSHOT_PATH/ryvie-code.tar.gz" ]]; then
  TMP=$(mktemp -d)
  tar -xzf "$SNAPSHOT_PATH/ryvie-code.tar.gz" -C "$TMP" Ryvie/scripts/snapshots/rollback.sh 2>/dev/null \
    && ROLLBACK="$TMP/Ryvie/scripts/snapshots/rollback.sh"
fi
[[ -n "$ROLLBACK" ]] || { echo "❌ rollback.sh introuvable"; report "rollback_failed" "rollback.sh introuvable"; exit 1; }

echo "🔄 Restauration avec $ROLLBACK ..."
if bash "$ROLLBACK" --set "$SNAPSHOT_PATH" --mode "${MODE:-prod}"; then
  echo "✅ Ryvie restauré à la version $FROM_VERSION"
  report "rolled_back_after_interruption" "mise a jour interrompue (arret de la machine ou du processus)"
  rm -f "$IN_PROGRESS"
  rm -rf /tmp/ryvie-updating "$RYVIE_DIR/.update-staging" 2>/dev/null || true
  exit 0
fi

echo "❌ La restauration a échoué : intervention manuelle requise (snapshot conservé : $SNAPSHOT_PATH)"
report "rollback_failed" "mise a jour interrompue et restauration en echec"
# Marqueur conserve : une nouvelle tentative aura lieu au prochain demarrage
exit 1
