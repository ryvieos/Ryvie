#!/bin/bash
# Installe (ou met a jour) le filet de securite des mises a jour de Ryvie :
#   - /usr/local/lib/ryvie/{rollback.sh,system-state.sh,recover-interrupted-update.sh}
#     copies HORS de /opt/Ryvie : disponibles meme si une mise a jour a ete
#     interrompue au milieu du remplacement du code
#   - ryvie-update-recovery.service : au demarrage, si une mise a jour a ete
#     interrompue (marqueur /var/lib/ryvie/update-in-progress), restaure le snapshot
#
# Idempotent, non bloquant. Appele par dev.sh / prod.sh (utilisateur de Ryvie,
# via sudo) et utilisable a la main.

set -uo pipefail

RYVIE_DIR="/opt/Ryvie"
LIB_DIR="/usr/local/lib/ryvie"
UNIT="/etc/systemd/system/ryvie-update-recovery.service"
RYVIE_USER=$(stat -c '%U' "$RYVIE_DIR" 2>/dev/null || echo ryvie)

as_root() { if [[ $EUID -eq 0 ]]; then "$@"; else sudo -n "$@"; fi; }

as_root install -d -m 0755 "$LIB_DIR" /var/lib/ryvie || { echo "⚠️  Filet de sécurité des mises à jour non installé (sudo)"; exit 0; }
as_root chown "$RYVIE_USER" /var/lib/ryvie 2>/dev/null || true
as_root install -m 0755 "$RYVIE_DIR/scripts/snapshots/rollback.sh" "$LIB_DIR/rollback.sh"
as_root install -m 0755 "$RYVIE_DIR/scripts/update/system-state.sh" "$LIB_DIR/system-state.sh"
as_root install -m 0755 "$RYVIE_DIR/scripts/update/recover-interrupted-update.sh" "$LIB_DIR/recover-interrupted-update.sh"

# Pas de systemd (conteneur...) : les copies suffisent
command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]] || exit 0

NEW_UNIT=$(cat <<EOF
[Unit]
Description=Ryvie - reprise apres une mise a jour interrompue
# Apres Docker et PM2 : la restauration relance Ryvie via PM2 et les conteneurs
After=network-online.target docker.service pm2-$RYVIE_USER.service
Wants=network-online.target
ConditionPathExists=/var/lib/ryvie/update-in-progress

[Service]
Type=oneshot
ExecStart=$LIB_DIR/recover-interrupted-update.sh
# Les processus lances (daemon PM2 eventuel) doivent survivre a la fin du service
KillMode=process
TimeoutStartSec=1800

[Install]
WantedBy=multi-user.target
EOF
)

if [[ "$(cat "$UNIT" 2>/dev/null)" != "$NEW_UNIT" ]]; then
  printf '%s\n' "$NEW_UNIT" | as_root tee "$UNIT" >/dev/null
  as_root systemctl daemon-reload
fi
as_root systemctl is-enabled --quiet ryvie-update-recovery.service 2>/dev/null \
  || as_root systemctl enable --quiet ryvie-update-recovery.service
echo "✅ Filet de sécurité des mises à jour installé"
exit 0
