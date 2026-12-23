#!/bin/bash
# Script pour démarrer Ryvie en mode PRODUCTION

echo "🏭 Démarrage de Ryvie en mode PRODUCTION..."
echo ""

# Installer/mettre à jour les scripts RAID système et s'assurer que /data est monté
bash /opt/Ryvie/scripts/storage/raid-setup.sh

# Vérification critique de sécurité: /data doit être en ligne
if ! findmnt -f /data > /dev/null 2>&1; then
  echo "❌ ERREUR CRITIQUE: Le répertoire /data n'est pas monté."
  echo "⚠️ Démarrage de Ryvie annulé pour éviter de corrompre les configurations."
  exit 1
fi

# Arrêter les processus dev s'ils tournent
pm2 stop ryvie-backend-dev ryvie-frontend-dev 2>/dev/null || true
pm2 delete ryvie-backend-dev ryvie-frontend-dev 2>/dev/null || true

# Synchroniser les fichiers de configuration depuis /data/config
echo "🔄 Synchronisation des fichiers de configuration..."
if [ -f /data/config/backend-view/.env ]; then
  cp /data/config/backend-view/.env /opt/Ryvie/Ryvie-Back/.env
  echo "✅ Fichier .env synchronisé depuis /data/config/backend-view/"
else
  echo "⚠️  Fichier .env non trouvé dans /data/config/backend-view/"
  echo "💡 Le backend risque de ne pas démarrer sans configuration"
fi

# S'assurer que la version de Node.js requise est installee (avant tout npm install)
if ! bash /opt/Ryvie/scripts/lifecycle/ensure-node.sh; then
  echo "❌ Impossible d'installer la version de Node.js requise"
  exit 1
fi

# Moteur de sauvegarde (restic) : non bloquant, seules les sauvegardes en dépendent
bash /opt/Ryvie/scripts/lifecycle/ensure-restic.sh || echo "⚠️  restic indisponible : les sauvegardes ne fonctionneront pas"
# Client VPN NetBird : version minimale de versions.env (non bloquant, retour arriere si deconnexion)
bash /opt/Ryvie/scripts/lifecycle/ensure-netbird.sh || echo "⚠️  Vérification de NetBird impossible"

# Vérifier et corriger les permissions des node_modules existants si nécessaire
echo "🔍 Vérification des node_modules existants..."
if [ -d "/opt/Ryvie/Ryvie-Back/node_modules" ]; then
  echo "  ✓ node_modules backend trouvé, vérification des permissions..."
  sudo chown -R ryvie:ryvie /opt/Ryvie/Ryvie-Back/node_modules 2>/dev/null || true
fi
if [ -d "/opt/Ryvie/Ryvie-Front/node_modules" ]; then
  echo "  ✓ node_modules frontend trouvé, vérification des permissions..."
  sudo chown -R ryvie:ryvie /opt/Ryvie/Ryvie-Front/node_modules 2>/dev/null || true
fi

# Installer les dépendances backend (avec devDependencies pour tsc)
# npm install mettra à jour uniquement les dépendances modifiées
echo "📦 Installation des dépendances backend..."
cd /opt/Ryvie/Ryvie-Back || exit 1
if ! bash /opt/Ryvie/scripts/lifecycle/npm-safe.sh install /opt/Ryvie/Ryvie-Back --include=dev; then
  echo "❌ Erreur lors de l'installation des dépendances backend"
  exit 1
fi
if [ ! -d "node_modules" ]; then
  echo "❌ Erreur: node_modules du backend non créé"
  exit 1
fi
echo "✅ Dépendances backend installées"

# Installer les dépendances frontend (avec devDependencies pour webpack)
echo "📦 Installation des dépendances frontend..."
cd /opt/Ryvie/Ryvie-Front || exit 1
if ! bash /opt/Ryvie/scripts/lifecycle/npm-safe.sh install /opt/Ryvie/Ryvie-Front --include=dev; then
  echo "❌ Erreur lors de l'installation des dépendances frontend"
  exit 1
fi
if [ ! -d "node_modules" ]; then
  echo "❌ Erreur: node_modules du frontend non créé"
  exit 1
fi
echo "✅ Dépendances frontend installées"

# Vérifier et corriger les permissions si nécessaire
echo "🔐 Vérification des permissions..."
CURRENT_USER=$(whoami)
if [ "$CURRENT_USER" = "ryvie" ]; then
  # Si on est déjà ryvie, vérifier que tout appartient bien à ryvie
  if [ -d "/opt/Ryvie/Ryvie-Back/node_modules" ]; then
    sudo chown -R ryvie:ryvie /opt/Ryvie/Ryvie-Back/node_modules 2>/dev/null || true
  fi
  if [ -d "/opt/Ryvie/Ryvie-Front/node_modules" ]; then
    sudo chown -R ryvie:ryvie /opt/Ryvie/Ryvie-Front/node_modules 2>/dev/null || true
  fi
  echo "✅ Permissions vérifiées"
fi

# Build backend
echo "📦 Build du backend..."
cd /opt/Ryvie/Ryvie-Back || exit 1
bash /opt/Ryvie/scripts/lifecycle/npm-safe.sh build /opt/Ryvie/Ryvie-Back --include=dev
if [ $? -ne 0 ]; then
  echo "❌ Erreur lors du build du backend"
  exit 1
fi

# Générer les fichiers de configuration frontend avant le build
echo "📝 Génération des fichiers de configuration frontend..."
bash /opt/Ryvie/scripts/lifecycle/generate-frontend-config.sh
if [ $? -ne 0 ]; then
  echo "⚠️  Avertissement: génération des configs frontend échouée (non critique)"
fi

# Build frontend
echo "📦 Build du frontend..."
cd /opt/Ryvie/Ryvie-Front || exit 1
rm -rf dist
NODE_ENV=production bash /opt/Ryvie/scripts/lifecycle/npm-safe.sh build /opt/Ryvie/Ryvie-Front --include=dev
if [ $? -ne 0 ]; then
  echo "❌ Erreur lors du build du frontend"
  exit 1
fi

# Créer un symlink dist/config → /data/config/frontend-view
# pour que serve -s puisse servir les JSON de config directement
ln -sfn /data/config/frontend-view /opt/Ryvie/Ryvie-Front/dist/config
echo "✅ Symlink dist/config → /data/config/frontend-view créé"

# Réinstaller uniquement les dépendances de production (optimisation)
echo "🧹 Nettoyage des devDependencies pour la production..."
cd /opt/Ryvie/Ryvie-Back || exit 1
if ! npm prune --production; then
  echo "⚠️  Avertissement: npm prune a échoué pour le backend (non critique)"
fi
cd /opt/Ryvie/Ryvie-Front || exit 1
if ! npm prune --production; then
  echo "⚠️  Avertissement: npm prune a échoué pour le frontend (non critique)"
fi

# Vérifier que serve est toujours présent après le prune
if [ ! -f "/opt/Ryvie/Ryvie-Front/node_modules/.bin/serve" ] && [ ! -d "/opt/Ryvie/Ryvie-Front/node_modules/serve" ]; then
  echo "❌ ERREUR CRITIQUE: serve a été supprimé par npm prune!"
  echo "🔄 Réinstallation de serve..."
  cd /opt/Ryvie/Ryvie-Front || exit 1
  npm install serve --save
fi

echo "✅ Environnement de production optimisé"

# Arrêter les anciens processus prod s'ils existent
pm2 delete ryvie-backend-prod ryvie-frontend-prod 2>/dev/null || true

# Démarrer les processus prod
echo "🚀 Démarrage des processus..."
pm2 start /opt/Ryvie/ecosystem.config.js --only ryvie-backend-prod,ryvie-frontend-prod

# Sauvegarder la config PM2
pm2 save

# Relancer le daemon PM2 sur le nouveau Node si ensure-node.sh l'a demande
# (sans effet si on est dans le service PM2 lui-meme)
bash /opt/Ryvie/scripts/lifecycle/pm2-refresh-node.sh || true

# Filet de securite des mises a jour (rollback hors de /opt/Ryvie, reprise au boot)
bash /opt/Ryvie/scripts/update/install-update-safety.sh || true

echo ""
echo "✅ Ryvie démarré en mode PRODUCTION"
echo ""
echo "📊 Accès:"
echo "  - Frontend: http://localhost:3000"
echo "  - Backend:  http://localhost:3002"
echo ""
echo "💡 Optimisations actives:"
echo "  - Code minifié"
echo "  - Pas de webpack (serveur statique léger)"
echo "  - Consommation CPU/RAM réduite (~170MB vs 2GB en dev)"
echo ""
echo "📝 Logs:"
echo "  pm2 logs ryvie-backend-prod"
echo "  pm2 logs ryvie-frontend-prod"
echo ""
echo "🛑 Arrêter:"
echo "  pm2 stop ryvie-backend-prod ryvie-frontend-prod"
