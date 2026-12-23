#!/bin/bash
# Script pour démarrer Ryvie en mode DÉVELOPPEMENT

echo "🚀 Démarrage de Ryvie en mode DÉVELOPPEMENT..."
echo ""
echo "✨ Fonctionnalités actives:"
echo "  - Hot-reload backend (tsc --watch + nodemon)"
echo "  - Hot-reload frontend (webpack-dev-server)"
echo "  - Sourcemaps activés"
echo "  - Logs détaillés"
echo ""

# Installer/mettre à jour les scripts RAID système et s'assurer que /data est monté
bash /opt/Ryvie/scripts/storage/raid-setup.sh

# Verification critique de securite: /data doit etre en ligne
# (nofail dans fstab => le boot continue meme si /data ne monte pas)
if ! findmnt -f /data > /dev/null 2>&1; then
  echo "ERREUR CRITIQUE: /data n est pas monte."
  echo "Demarrage de Ryvie annule pour eviter d ecrire dans un /data vide sur le disque systeme."
  exit 1
fi

# Arrêter les processus prod s'ils tournent
pm2 stop ryvie-backend-prod ryvie-frontend-prod 2>/dev/null || true
pm2 delete ryvie-backend-prod ryvie-frontend-prod 2>/dev/null || true

# Arrêter les anciens processus dev s'ils existent
pm2 delete ryvie-backend-dev ryvie-frontend-dev 2>/dev/null || true

# Synchroniser le fichier .env depuis /data/config
echo "🔄 Synchronisation du fichier .env..."
if [ -f /data/config/backend-view/.env ]; then
  cp /data/config/backend-view/.env /opt/Ryvie/Ryvie-Back/.env
  echo "✅ Fichier .env synchronisé depuis /data/config/backend-view/"
else
  echo "⚠️  Fichier .env non trouvé dans /data/config/backend-view/"
  echo "💡 Le backend risque de ne pas démarrer sans configuration"
fi
echo "ℹ️  netbird-data.json sera synchronisé automatiquement au démarrage du backend"

# S'assurer que la version de Node.js requise est installee (avant tout npm install)
if ! bash /opt/Ryvie/scripts/lifecycle/ensure-node.sh; then
  echo "❌ Impossible d'installer la version de Node.js requise"
  exit 1
fi

# Moteur de sauvegarde (restic) : non bloquant, seules les sauvegardes en dépendent
bash /opt/Ryvie/scripts/lifecycle/ensure-restic.sh || echo "⚠️  restic indisponible : les sauvegardes ne fonctionneront pas"
# Client VPN NetBird : version minimale de versions.env (non bloquant, retour arriere si deconnexion)
bash /opt/Ryvie/scripts/lifecycle/ensure-netbird.sh || echo "⚠️  Vérification de NetBird impossible"

# Installer les dépendances backend
echo "📦 Installation des dépendances backend..."
bash /opt/Ryvie/scripts/lifecycle/npm-safe.sh install /opt/Ryvie/Ryvie-Back || exit 1

# Installer les dépendances frontend
echo "📦 Installation des dépendances frontend..."
bash /opt/Ryvie/scripts/lifecycle/npm-safe.sh install /opt/Ryvie/Ryvie-Front || exit 1

# Générer les fichiers de configuration frontend
echo "📝 Génération des fichiers de configuration frontend..."
bash /opt/Ryvie/scripts/lifecycle/generate-frontend-config.sh

# Build initial du backend (nécessaire pour nodemon)
echo "📦 Build initial du backend..."
bash /opt/Ryvie/scripts/lifecycle/npm-safe.sh build /opt/Ryvie/Ryvie-Back || exit 1

# Démarrer les processus dev
echo "🚀 Démarrage des processus..."
pm2 start /opt/Ryvie/ecosystem.config.js --only ryvie-backend-dev,ryvie-frontend-dev

# Sauvegarder la config PM2
pm2 save

# Relancer le daemon PM2 sur le nouveau Node si ensure-node.sh l'a demande
# (sans effet si on est dans le service PM2 lui-meme)
bash /opt/Ryvie/scripts/lifecycle/pm2-refresh-node.sh || true

# Filet de securite des mises a jour (rollback hors de /opt/Ryvie, reprise au boot)
bash /opt/Ryvie/scripts/update/install-update-safety.sh || true

echo ""
echo "✅ Ryvie démarré en mode DEV"
echo ""
echo "📊 Accès:"
echo "  - Frontend: http://localhost:3000"
echo "  - Backend:  http://localhost:3002"
echo ""
echo "💡 Hot-reload actif:"
echo "  - Modifiez un fichier .ts ou .js"
echo "  - Sauvegardez (Ctrl+S)"
echo "  - Rechargement automatique !"
echo ""
echo "📝 Logs:"
echo "  pm2 logs ryvie-backend-dev"
echo "  pm2 logs ryvie-frontend-dev"
echo ""
echo "🛑 Arrêter:"
echo "  pm2 stop ryvie-backend-dev ryvie-frontend-dev"
