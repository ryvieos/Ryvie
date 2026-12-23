export {};
const express = require('express');
const cors = require('cors');
const http = require('http');
const { Server } = require('socket.io');
const Docker = require('dockerode');
const dotenv = require('dotenv');
const rateLimit = require('express-rate-limit');
const helmet = require('helmet');
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

// Récupérer automatiquement le .env depuis /data/config/backend-view/.env
const persistentEnvPath = '/data/config/backend-view/.env';
const localEnvPath = path.join(__dirname, '.env');

if (fs.existsSync(persistentEnvPath)) {
  try {
    fs.copyFileSync(persistentEnvPath, localEnvPath);
    console.log('✅ Configuration .env récupérée depuis /data/config/backend-view/');
  } catch (error: any) {
    console.warn('⚠️  Impossible de copier le .env depuis /data/config/backend-view/:', error.message);
  }
} else {
  console.warn('⚠️  Aucun .env trouvé dans /data/config/backend-view/');
}

// Charger les variables d'environnement du fichier .env
dotenv.config();

// Validate critical environment variables
const requiredEnvVars = {
  JWT_SECRET: 'JWT signing secret',
  LDAP_URL: 'LDAP server URL',
  LDAP_BIND_DN: 'LDAP bind DN',
  LDAP_BIND_PASSWORD: 'LDAP bind password'
};

const optionalEnvVars = {
  ENCRYPTION_KEY: 'Data encryption key',
  DEFAULT_EMAIL_DOMAIN: 'Default email domain for users without email'
};

let hasErrors = false;

// Check required variables
Object.entries(requiredEnvVars).forEach(([key, description]) => {
  if (!process.env[key]) {
    console.error(`❌ CRITICAL: ${key} environment variable is required (${description})`);
    hasErrors = true;
  }
});

// Warn about missing optional variables
Object.entries(optionalEnvVars).forEach(([key, description]) => {
  if (!process.env[key]) {
    console.warn(`⚠️  OPTIONAL: ${key} not set (${description})`);
  }
});

if (hasErrors) {
  console.error('\n💡 Please add the missing variables to your .env file');
  console.error('📖 See SECURITY.md for configuration details');
  process.exit(1);
}

console.log('✅ Environment variables validated successfully');

const usersRouter = require('./routes/auth/users');
const appsRouter = require('./routes/apps/apps');
const authRouter = require('./routes/auth/auth');
const adminRouter = require('./routes/system/admin');
const systemRouter = require('./routes/system/system');
const storageRouter = require('./routes/system/storage');
const userPreferencesRouter = require('./routes/auth/userPreferences');
const appStoreRouter = require('./routes/apps/appStore');
const healthRouter = require('./routes/system/health');
const { getAppStatus } = require('./services/system/dockerService');
const { setupRealtime } = require('./services/system/realtimeService');
const { getLocalIP, getPrivateIP, waitForWifiInterface, listNetworkInterfaces } = require('./utils/network');
const { syncBackgrounds, watchBackgrounds } = require('./utils/syncBackgrounds');
const { syncNetbirdConfig } = require('./utils/syncNetbirdConfig');

// Flag de readiness : true uniquement quand toute l'initialisation (Keycloak, AppStore, etc.) est terminée
(global as any).serverReady = false;

// Tracker de démarrage des services
const startupTracker = require('./services/system/startupTracker');

const docker = new Docker();
const app = express();
// Behind reverse proxies (Docker/Nginx), enable trust proxy so rate limit & req.ip work with X-Forwarded-For safely
app.set('trust proxy', 1);
const httpServer = http.createServer(app);
const io = new Server(httpServer, {
  cors: {
    origin: true, // Allow all origins
    methods: ["GET", "POST"],
    credentials: true,
  },
  // Allow Private Network Access for Socket.IO
  allowRequest: (req, callback) => {
    // Always allow the request, but set the Private Network Access header if needed
    callback(null, true);
  }
});

// Exposer Socket.IO dans global pour qu'il soit accessible depuis les routes et workers
(global as any).io = io;

// Security middleware
app.use(helmet({
  contentSecurityPolicy: false, // Disable CSP for API server
  crossOriginEmbedderPolicy: false
}));

// CORS configuration with Private Network Access support
// Required for Chrome/Edge to allow requests from http://172.55.100.228:3000 to http://172.55.100.228:3002
app.use((req: any, res: any, next: any) => {
  const origin = req.headers.origin;
  
  // Allow the request origin
  if (origin) {
    res.setHeader('Access-Control-Allow-Origin', origin);
  }
  
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, PUT, PATCH, DELETE, OPTIONS');
  // En-tetes personnalises a declarer ici, sinon le navigateur bloque la requete
  // (front et API sur des ports differents) : X-Reauth-Token = confirmation du mot
  // de passe (sauvegardes), X-Upload-Offset = reprise d'envoi (import de sauvegarde)
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization, X-Requested-With, Accept, X-Reauth-Token, X-Upload-Offset');
  res.setHeader('Access-Control-Allow-Credentials', 'true');
  
  // Handle Private Network Access preflight requests (Chrome/Edge security feature)
  if (req.headers['access-control-request-private-network']) {
    res.setHeader('Access-Control-Allow-Private-Network', 'true');
  }
  
  // Handle preflight requests
  if (req.method === 'OPTIONS') {
    return res.sendStatus(200);
  }
  
  next();
});

app.use(express.json({ limit: '10mb' }));

// General API rate limiting
const apiLimiter = rateLimit({
  windowMs: 15 * 60 * 1000, // 15 minutes
  max: 1000, // Limit each IP to 1000 requests per windowMs (increased for polling + normal usage)
  message: {
    error: 'Trop de requêtes. Réessayez plus tard.',
    retryAfter: 15 * 60
  },
  standardHeaders: true,
  legacyHeaders: false,
  // Skip rate limiting for certain endpoints if needed
  skip: (req) => {
    // Optionally skip rate limiting for health checks
    // Les morceaux d'un envoi de sauvegarde (16 Mo chacun) ne doivent pas épuiser le quota
    if (req.method === 'PUT' && req.path.startsWith('/backup/uploads/')) return true;
    return req.path === '/status' || req.path === '/api/status' || req.path === '/api/auth/health';
  }
});

app.use('/api/', apiLimiter);

// Mount LDAP users routes
app.use('/api', usersRouter);

// Mount Docker apps routes
app.use('/api', appsRouter);

// Mount Auth routes
app.use('/api', authRouter);

// Mount OIDC Auth routes (SSO)
const oidcAuthRouter = require('./routes/auth/oidcAuth');
app.use('/api/auth', oidcAuthRouter);

// Mount Admin routes
app.use('/api', adminRouter);

// Mount System routes
app.use('/api', systemRouter);
// Also mount at root to expose /status without /api prefix
app.use('/', systemRouter);

// Mount Storage routes (Step 0 skeleton)
app.use('/api', storageRouter);

// Initialiser Socket.IO dans le router storage pour les logs en temps réel
if (storageRouter.setSocketIO) {
  storageRouter.setSocketIO(io);
}

// Mount User Preferences routes
app.use('/api', userPreferencesRouter);

// Mount Settings routes
const settingsRouter = require('./routes/system/settings');
app.use('/api', settingsRouter);

// Mount App Store routes
app.use('/api', appStoreRouter);

// Mount Health check route (for update polling)
app.use('/api', healthRouter);

// Mount AI (point central IA / LiteLLM) routes
const aiRouter = require('./routes/ai/ai');
app.use('/api', aiRouter);

// Mount Backup (sauvegardes / restaurations, admin uniquement)
const backupRouter = require('./routes/system/backup');
app.use('/api', backupRouter);

// Servir tous les fichiers JSON de configuration depuis /data/config/frontend-view/
app.get('/config/:filename.json', (req, res) => {
  const { FRONTEND_CONFIG_DIR } = require('./config/paths');
  const filename = req.params.filename + '.json';
  const filePath = path.join(FRONTEND_CONFIG_DIR, filename);
  
  if (fs.existsSync(filePath)) {
    res.setHeader('Content-Type', 'application/json');
    res.setHeader('Cache-Control', 'no-cache, no-store, must-revalidate');
    res.sendFile(filePath);
  } else {
    res.json({});
  }
});

// Realtime (Socket.IO + Docker events) handled by services/realtimeService.js
let realtime;

 
 
// Inline realtime code removed; replaced by realtimeService

// Charger les paramètres au démarrage
const { SETTINGS_FILE } = require('./config/paths');
try {
  // S'assurer que le dossier existe et créer un fichier avec id si absent
  const path = require('path');
  const dir = path.dirname(SETTINGS_FILE);
  if (!fs.existsSync(dir)) {
    fs.mkdirSync(dir, { recursive: true });
  }

  if (fs.existsSync(SETTINGS_FILE)) {
    const settings = JSON.parse(fs.readFileSync(SETTINGS_FILE, 'utf8'));
    // Générer un id si manquant
    if (!settings.id) {
      settings.id = (crypto.randomUUID ? crypto.randomUUID() : 'ryvie-' + crypto.randomBytes(16).toString('hex'));
      fs.writeFileSync(SETTINGS_FILE, JSON.stringify(settings, null, 2));
    }
    if (settings.tokenExpirationMinutes) {
      process.env.JWT_EXPIRES_MINUTES = settings.tokenExpirationMinutes.toString();
      console.log(`✅ Durée d'expiration du token chargée: ${settings.tokenExpirationMinutes} minutes`);
    }
  } else {
    const defaults = {
      id: (crypto.randomUUID ? crypto.randomUUID() : 'ryvie-' + crypto.randomBytes(16).toString('hex')),
      tokenExpirationMinutes: 60
    };
    fs.writeFileSync(SETTINGS_FILE, JSON.stringify(defaults, null, 2));
    process.env.JWT_EXPIRES_MINUTES = defaults.tokenExpirationMinutes.toString();
    console.log(`✅ Fichier de paramètres créé avec id ${defaults.id} et durée ${defaults.tokenExpirationMinutes} minutes`);
  }
} catch (error: any) {
  console.warn('⚠️  Impossible de charger/créer les paramètres serveur, utilisation des valeurs par défaut');
}

try {
  // Deuxième passe lecture pour log (si premier bloc a déjà fait le nécessaire)
  if (fs.existsSync(SETTINGS_FILE)) {
    const settings = JSON.parse(fs.readFileSync(SETTINGS_FILE, 'utf8'));
    if (settings.tokenExpirationMinutes) {
      process.env.JWT_EXPIRES_MINUTES = settings.tokenExpirationMinutes.toString();
      console.log(`✅ Durée d'expiration du token chargée: ${settings.tokenExpirationMinutes} minutes`);
    }
  }
} catch (_: any) {}

// Initialisation et démarrage des serveurs
async function startServer() {
  try {
    // Enregistrer tous les services de démarrage
    startupTracker.registerService('architecture');
    startupTracker.registerService('redis');
    startupTracker.registerService('migrations');
    startupTracker.registerService('network');
    startupTracker.registerService('caddy');
    startupTracker.registerService('ldap');
    startupTracker.registerService('keycloak');
    startupTracker.registerService('snapshots');
    startupTracker.registerService('realtime');
    startupTracker.registerService('manifests');
    startupTracker.registerService('appstore');
    startupTracker.registerService('backgrounds');
    startupTracker.registerService('netbird');
    startupTracker.registerService('ai');

    // Mettre à niveau et auto-corriger l'architecture localement
    const { enforceArchitectureBase } = require('./services/system/architectureService');
    try {
      await enforceArchitectureBase();
      startupTracker.markDone('architecture');
    } catch (archError: any) {
      console.error('Erreur non bloquante lors de la vérification de l\'architecture:', archError);
      startupTracker.markError('architecture', archError.message);
      // On ne throw pas, l'erreur n'empêche pas la suite (ou du moins on essaie de continuer)
    }

    // Vérifier et redémarrer Redis si nécessaire
    const { ensureRedisRunning } = require('./utils/redisHealthCheck');
    try {
      await ensureRedisRunning();
      startupTracker.markDone('redis');
    } catch (redisError: any) {
      startupTracker.markError('redis', redisError.message);
      throw redisError;
    }

    // Migrations de données (/data) — AVANT tout service qui lit /data.
    // Rend le saut direct entre versions sûr (cf. migrations/README.md).
    // Bloquant : un échec arrête le démarrage -> rollback BTRFS automatique.
    const { runMigrations } = require('./services/system/migrationRunner');
    try {
      await runMigrations();
      startupTracker.markDone('migrations');
    } catch (migrationError: any) {
      console.error('❌ Échec des migrations de données:', migrationError.message);
      startupTracker.markError('migrations', migrationError.message);
      throw migrationError;
    }

    // Attendre qu'une interface réseau soit disponible (max 30 secondes)
    console.log('📶 Attente d\'une interface réseau valide...');
    listNetworkInterfaces(); // Debug: afficher les interfaces disponibles
    const networkIP = await waitForWifiInterface(30000, 1000);
    console.log(`✅ Interface réseau prête: ${networkIP}`);
    startupTracker.markDone('network');
    
    // Afficher aussi l'IP privée si disponible (VPN/Netbird)
    const privateIP = getPrivateIP();
    if (privateIP !== networkIP) {
      console.log(`🔒 IP privée (VPN): ${privateIP}`);
    }
    
    // Vérifier et démarrer le reverse proxy Caddy si nécessaire
    console.log('🔍 Vérification du reverse proxy Caddy...');
    try {
      const { ensureCaddyRunning } = require('./services/system/reverseProxyService');
      const caddyResult = await ensureCaddyRunning();
      if (caddyResult.success) {
        if (caddyResult.alreadyRunning) {
          console.log('✅ Caddy est déjà en cours d\'exécution');
        } else if (caddyResult.started) {
          console.log('✅ Caddy a été démarré avec succès');
        }
        startupTracker.markDone('caddy');
      } else {
        console.error('❌ Erreur lors de la vérification/démarrage de Caddy:', caddyResult.error);
        console.error('⚠️  Le reverse proxy n\'est pas disponible, l\'application peut ne pas être accessible via ryvie.local');
        startupTracker.markError('caddy', caddyResult.error || 'Caddy startup failed');
      }
    } catch (caddyError: any) {
      console.error('❌ Erreur critique lors de la vérification de Caddy:', caddyError.message);
      console.error('⚠️  Continuons le démarrage sans le reverse proxy...');
      startupTracker.markError('caddy', caddyError.message);
    }
    
    // Vérifier et démarrer LDAP si nécessaire (avant Keycloak qui en dépend)
    console.log('🔍 Vérification d\'OpenLDAP...');
    try {
      const { ensureLdapRunning } = require('./services/auth/ldapService');
      const ldapResult = await ensureLdapRunning();
      if (ldapResult.success) {
        if (ldapResult.alreadyRunning) {
          console.log('✅ OpenLDAP est déjà en cours d\'exécution');
        } else if (ldapResult.started) {
          console.log('✅ OpenLDAP a été démarré avec succès');
        }
        startupTracker.markDone('ldap');
      } else {
        console.error('❌ Erreur lors de la vérification/démarrage d\'OpenLDAP:', ldapResult.error);
        startupTracker.markError('ldap', ldapResult.error || 'LDAP startup failed');
      }
    } catch (ldapError: any) {
      console.error('❌ Erreur critique lors de la vérification d\'OpenLDAP:', ldapError.message);
      console.error('⚠️  Continuons le démarrage sans LDAP...');
      startupTracker.markError('ldap', ldapError.message);
    }

    // Vérifier et démarrer Keycloak si nécessaire
    console.log('🔍 Vérification de Keycloak...');
    try {
      const { ensureKeycloakRunning } = require('./services/auth/keycloakService');
      const keycloakResult = await ensureKeycloakRunning();
      if (keycloakResult.success) {
        if (keycloakResult.alreadyRunning) {
          console.log('✅ Keycloak est déjà en cours d\'exécution');
        } else if (keycloakResult.started) {
          console.log('✅ Keycloak a été démarré avec succès');
        }
        startupTracker.markDone('keycloak');
      } else {
        console.error('❌ Erreur lors de la vérification/démarrage de Keycloak:', keycloakResult.error);
        startupTracker.markError('keycloak', keycloakResult.error || 'Keycloak startup failed');
      }
    } catch (keycloakError: any) {
      console.error('❌ Erreur critique lors de la vérification de Keycloak:', keycloakError.message);
      console.error('⚠️  Continuons le démarrage sans Keycloak...');
      startupTracker.markError('keycloak', keycloakError.message);
    }
    
    // Démarrer le proxy IA (LiteLLM) s'il a déjà été configuré par l'admin.
    console.log('🔍 Vérification du point central IA (LiteLLM)...');
    try {
      const aiService = require('./services/ai/aiService');
      const aiResult = aiService.ensureRunning();
      if (aiResult.success) {
        if (aiResult.skipped) console.log('ℹ️  IA non configurée — LiteLLM non démarré');
        else if (aiResult.alreadyRunning) console.log('✅ LiteLLM déjà en cours d\'exécution');
        else if (aiResult.started) console.log('✅ LiteLLM démarré');
        startupTracker.markDone('ai');
      } else {
        console.error('❌ Erreur LiteLLM:', aiResult.error);
        startupTracker.markError('ai', aiResult.error || 'LiteLLM startup failed');
      }
    } catch (aiError: any) {
      console.error('❌ Erreur critique LiteLLM:', aiError.message);
      startupTracker.markError('ai', aiError.message);
    }

    // Vérifier les snapshots en attente (après une mise à jour)
    const { checkPendingSnapshots } = require('./utils/snapshotCleanup');
    try {
      checkPendingSnapshots();
      startupTracker.markDone('snapshots');
    } catch (snapError: any) {
      startupTracker.markError('snapshots', snapError.message);
    }
    
    // Initialize realtime service
    try {
      realtime = setupRealtime(io, docker, getLocalIP, getAppStatus);
      (global as any).realtimeService = realtime;
      await realtime.initializeActiveContainers();
      startupTracker.markDone('realtime');
    } catch (realtimeError: any) {
      console.error('❌ Erreur lors de l\'initialisation du service realtime:', realtimeError.message);
      startupTracker.markError('realtime', realtimeError.message);
    }

    // Générer les manifests des applications au démarrage
    console.log('🔧 Génération des manifests des applications...');
    try {
      const { execSync } = require('child_process');
      const manifestScript = require('path').join(__dirname, '..', '..', 'scripts', 'generate-manifests.js');
      execSync(`node ${manifestScript}`, { stdio: 'inherit' });
      console.log('✅ Manifests générés avec succès');
      startupTracker.markDone('manifests');
    } catch (manifestError: any) {
      console.error('⚠️  Erreur lors de la génération des manifests:', manifestError.message);
      startupTracker.markError('manifests', manifestError.message);
    }
    
    // Synchroniser les secrets OAuth des apps SSO
    console.log('🔐 Synchronisation OAuth des apps SSO...');
    try {
      const { syncAllAppsOAuth } = require('./services/apps/appsOAuthService');
      await syncAllAppsOAuth();
      startupTracker.markDone('oauth-sync');
    } catch (oauthError: any) {
      console.error('⚠️  Erreur lors de la synchronisation OAuth:', oauthError.message);
      startupTracker.markError('oauth-sync', oauthError.message);
    }
    
    // Initialiser le service App Store
    const { initialize: initAppStore } = require('./services/apps/appStoreService');
    try {
      await initAppStore();
      startupTracker.markDone('appstore');
    } catch (appStoreError: any) {
      console.error('❌ Erreur lors de l\'initialisation de l\'App Store:', appStoreError.message);
      startupTracker.markError('appstore', appStoreError.message);
    }
    
    // Synchroniser les fonds d'écran au démarrage
    try {
      syncBackgrounds();
      // Surveiller les changements dans le dossier public/images/backgrounds
      watchBackgrounds();
      startupTracker.markDone('backgrounds');
    } catch (bgError: any) {
      console.error('⚠️  Erreur lors de la synchronisation des fonds d\'écran:', bgError.message);
      startupTracker.markError('backgrounds', bgError.message);
    }
    
    // Synchroniser la configuration Netbird au démarrage
    try {
      syncNetbirdConfig();
      startupTracker.markDone('netbird');
    } catch (netbirdError: any) {
      console.error('⚠️  Erreur lors de la synchronisation Netbird:', netbirdError.message);
      startupTracker.markError('netbird', netbirdError.message);
    }
    
    // Note: serverReady est maintenant géré automatiquement par startupTracker
    // quand tous les services enregistrés sont terminés (done ou error)
    
    const PORT = process.env.PORT || 3002;
    httpServer.listen(PORT, () => {
      console.log(`HTTP Server running on http://${getLocalIP()}:${PORT}`);
    });
  } catch (err: any) {
    console.error('Erreur lors de l\'initialisation du serveur :', err);
  }
}

startServer();

// Graceful shutdown handlers
process.on('SIGTERM', () => {
  console.log('SIGTERM reçu, arrêt gracieux...');
  if (realtime && realtime.cleanup) {
    realtime.cleanup();
  }
  httpServer.close(() => {
    console.log('Serveur HTTP fermé');
    process.exit(0);
  });
});

process.on('SIGINT', () => {
  console.log('SIGINT reçu, arrêt gracieux...');
  if (realtime && realtime.cleanup) {
    realtime.cleanup();
  }
  httpServer.close(() => {
    console.log('Serveur HTTP fermé');
    process.exit(0);
  });
});

// Safety net: prevent unhandled errors from crashing the process
// (e.g. LDAP reconnect failures when Docker is stopped during RAID operations)
process.on('uncaughtException', (err: any) => {
  console.error('[UNCAUGHT EXCEPTION] (process kept alive):', err.code || err.message);
  if (err.stack) console.error(err.stack);
});

process.on('unhandledRejection', (reason: any) => {
  console.error('[UNHANDLED REJECTION] (process kept alive):', reason?.code || reason?.message || reason);
});
