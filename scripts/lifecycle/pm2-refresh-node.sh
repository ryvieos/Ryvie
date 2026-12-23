#!/bin/bash
# Relance le daemon PM2 sur la version de Node installee, si ensure-node.sh a
# signale qu'il tourne encore sur l'ancienne (marqueur /tmp/ryvie-pm2-node-stale).
#
# Ne fait RIEN si ce script tourne dans le cgroup du service PM2
# (pm2-<user>.service) : redemarrer PM2 tuerait tout ce cgroup, donc l'appelant
# (mise a jour, dev.sh...). Le marqueur est alors garde : le prochain appel lance
# depuis l'exterieur, ou un redemarrage de la machine, fera la relance.
#
# Relance via `systemctl restart pm2-<user>` (le daemon reste dans son service,
# les processus sont restaures par `pm2 resurrect` a partir de `pm2 save`).
# Repli sur `pm2 update` seulement si ce service n'existe pas.
# Toujours non bloquant (code de sortie 0).

MARKER=/tmp/ryvie-pm2-node-stale
[[ -f "$MARKER" ]] || exit 0

if grep -qE 'pm2-[^/]*\.service' /proc/self/cgroup 2>/dev/null; then
  echo "  ℹ️  Relance de PM2 differee : appel depuis le service PM2 lui-meme"
  exit 0
fi

UNIT="pm2-$(id -un).service"
echo "  • Relance du daemon PM2 sur Node $(node -v 2>/dev/null)"
if systemctl list-unit-files "$UNIT" >/dev/null 2>&1 && systemctl is-enabled "$UNIT" >/dev/null 2>&1; then
  pm2 save >/dev/null 2>&1 || true
  if sudo -n systemctl restart "$UNIT"; then
    rm -f "$MARKER"
    echo "  ✅ $UNIT redemarre"
  else
    echo "  ⚠️  Echec du redemarrage de $UNIT (non bloquant)"
  fi
elif command -v pm2 >/dev/null 2>&1; then
  if pm2 update >/dev/null 2>&1; then
    rm -f "$MARKER"
    echo "  ✅ pm2 update"
  else
    echo "  ⚠️  pm2 update a echoue (non bloquant)"
  fi
fi
exit 0
