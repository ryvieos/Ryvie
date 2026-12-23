export {};
/**
 * API Sauvegardes — réservée aux administrateurs.
 *
 * Les actions sensibles (modifier les destinations, restaurer, télécharger une
 * sauvegarde, supprimer) exigent en plus une ressaisie récente du mot de passe
 * (POST /backup/reauth → jeton valable 5 minutes, envoyé dans X-Reauth-Token).
 * Toutes les actions sont tracées dans le journal d'audit.
 */
const express = require('express');
const crypto = require('crypto');
const rateLimit = require('express-rate-limit');
const { verifyToken, isAdmin } = require('../../middleware/auth');
const ldapConfig = require('../../config/ldap');
const { createSafeClient, escapeLdapFilterValue } = require('../../services/auth/ldapService');
const { checkBruteForce, recordFailedAttempt, clearFailedAttempts } = require('../../services/auth/authService');
const backup = require('../../services/system/backupService');

const router = express.Router();
const admin = [verifyToken, isAdmin];

const REAUTH_TTL_MS = 5 * 60 * 1000;
const reauthTokens = new Map<string, { uid: string; exp: number }>();

// ---------------------------------------------------------------------------
// Telechargements (exports) : la preparation demarre des la demande et son
// avancement est suivi dans la page Sauvegardes (annulable). Quand le fichier
// est pret, le navigateur le recupere via un lien a usage unique.
// ---------------------------------------------------------------------------
type ExportPhase = 'prepare' | 'encrypt' | 'copy' | 'ready' | 'downloading' | 'error' | 'cancelled';
interface ExportJob {
  id: string; token: string; uid: string; ip: string; req: any;
  appId: string | null; source: string; createdAt: number;
  phase: ExportPhase; percent: number | null; bytesDone: number; bytesTotal: number; fileSize: number | null;
  error: string | null; readyAt: number | null; endedAt: number | null;
  child: any; exited: boolean; stderrTail: string;
}
const exportJobs = new Map<string, ExportJob>();
const EXPORT_READY_TTL_MS = 30 * 60 * 1000;   // fichier pret mais jamais telecharge
const EXPORT_DONE_TTL_MS = 10 * 60 * 1000;    // echec / annulation : visible 10 min
const FINAL_PHASES: ExportPhase[] = ['error', 'cancelled'];

function exportPublic(job: ExportJob, uid?: string) {
  return {
    id: job.id, appId: job.appId, source: job.source, createdAt: job.createdAt,
    phase: job.phase, percent: job.percent, bytesDone: job.bytesDone, bytesTotal: job.bytesTotal,
    fileSize: job.fileSize, error: job.error, mine: job.uid === uid,
    // lien de telechargement : seulement pour celui qui l'a demande, et une fois pret
    url: job.uid === uid && job.phase === 'ready' ? `/api/backup/export/${job.token}` : null,
  };
}

function exportFail(job: ExportJob, phase: 'error' | 'cancelled', error: string | null) {
  if (FINAL_PHASES.includes(job.phase)) return;
  job.phase = phase; job.error = error; job.endedAt = Date.now();
  if (!job.exited) { try { job.child.kill('SIGTERM'); } catch (_) { /* deja termine */ } }
}

function sweep() {
  const now = Date.now();
  for (const [k, v] of reauthTokens) if (v.exp < now) reauthTokens.delete(k);
  for (const [id, job] of exportJobs) {
    if (job.phase === 'ready' && job.readyAt && now - job.readyAt > EXPORT_READY_TTL_MS) {
      exportFail(job, 'cancelled', 'Fichier pret mais non telecharge pendant 30 minutes.');
    }
    if (FINAL_PHASES.includes(job.phase) && job.endedAt && now - job.endedAt > EXPORT_DONE_TTL_MS) exportJobs.delete(id);
  }
}
setInterval(sweep, 60000).unref();

function clientIp(req: any) { return req.ip || req.connection?.remoteAddress || 'unknown'; }

function fail(res: any, e: any) {
  const status = e?.status || 500;
  if (status >= 500) console.error('[backup]', e);
  const body: any = { error: e?.message || 'Erreur interne' };
  if (e?.offset !== undefined) body.offset = e.offset;
  res.status(status).json(body);
}

const wrap = (fn: any) => async (req: any, res: any) => {
  try { await fn(req, res); } catch (e: any) { fail(res, e); }
};

// ---------------------------------------------------------------------------
// Ressaisie du mot de passe (LDAP)
// ---------------------------------------------------------------------------
function verifyLdapPassword(uid: string, password: string): Promise<boolean> {
  return new Promise((resolve) => {
    const client = createSafeClient();
    client.bind(ldapConfig.bindDN, ldapConfig.bindPassword, (err: any) => {
      if (err) { client.destroy?.(); return resolve(false); }
      const filter = `(&(uid=${escapeLdapFilterValue(uid)})${ldapConfig.userFilter})`;
      client.search(ldapConfig.userSearchBase, { filter, scope: 'sub', attributes: ['dn'] }, (err2: any, sres: any) => {
        if (err2) { client.unbind(); return resolve(false); }
        let dn: string | null = null;
        sres.on('searchEntry', (entry: any) => { dn = entry.pojo?.objectName || entry.objectName || null; });
        sres.on('error', () => { client.unbind(); resolve(false); });
        sres.on('end', () => {
          client.unbind();
          if (!dn) return resolve(false);
          const userClient = createSafeClient();
          userClient.bind(dn, password, (err3: any) => {
            if (err3) { userClient.destroy?.(); return resolve(false); }
            userClient.unbind();
            resolve(true);
          });
        });
      });
    });
  });
}

const reauthLimiter = rateLimit({ windowMs: 15 * 60 * 1000, max: 10, standardHeaders: true, legacyHeaders: false,
  message: { error: 'Trop de tentatives. Réessayez dans 15 minutes.' } });

router.post('/backup/reauth', ...admin, reauthLimiter, wrap(async (req: any, res: any) => {
  const uid = req.user?.uid;
  const password = String(req.body?.password || '');
  if (!uid || !password) return res.status(400).json({ error: 'Mot de passe requis.' });
  const ip = clientIp(req);
  const bf = await checkBruteForce(uid, ip);
  if (bf?.blocked) return res.status(429).json({ error: 'Trop de tentatives échouées. Réessayez plus tard.' });
  const ok = await verifyLdapPassword(uid, password);
  if (!ok) {
    await recordFailedAttempt(uid, ip);
    backup.audit(req.user, 'reauth.failed', {}, ip);
    // 403 et non 401 : l'utilisateur EST authentifie, seul le mot de passe de
    // confirmation est faux. Un 401 faisait deconnecter l'utilisateur par le frontend.
    return res.status(403).json({ error: 'Mot de passe Ryvie incorrect.', code: 'REAUTH_INVALID_PASSWORD' });
  }
  await clearFailedAttempts(uid, ip);
  const token = crypto.randomBytes(24).toString('hex');
  reauthTokens.set(token, { uid, exp: Date.now() + REAUTH_TTL_MS });
  res.json({ reauthToken: token, expiresIn: REAUTH_TTL_MS / 1000 });
}));

function requireReauth(req: any, res: any, next: any) {
  const token = req.get('x-reauth-token') || req.body?.reauthToken;
  const entry = token ? reauthTokens.get(token) : null;
  if (!entry || entry.exp < Date.now() || entry.uid !== req.user?.uid) {
    return res.status(403).json({ error: 'Confirmez votre mot de passe pour continuer.', code: 'REAUTH_REQUIRED' });
  }
  next();
}

// ---------------------------------------------------------------------------
// État et configuration
// ---------------------------------------------------------------------------
router.get('/backup/status', ...admin, wrap(async (_req: any, res: any) => {
  res.json(await backup.getStatus());
}));

router.put('/backup/config', ...admin, requireReauth, wrap(async (req: any, res: any) => {
  const before = backup.readConfig();
  const status = await backup.saveConfig(req.body || {});
  const ids = (t: any[]) => t.map((x: any) => x.id);
  backup.audit(req.user, 'config.update', {
    added: ids(status.targets).filter((id: string) => !ids(before.targets).includes(id)),
    removed: ids(before.targets).filter((id: string) => !ids(status.targets).includes(id)),
    schedule: status.schedule?.enabled ? `${status.schedule.frequency} ${status.schedule.time}` : 'off',
  }, clientIp(req));
  res.json(status);
}));

router.delete('/backup/targets/:id', ...admin, requireReauth, wrap(async (req: any, res: any) => {
  await backup.deleteTarget(req.params.id);
  backup.audit(req.user, 'target.delete', { target: req.params.id }, clientIp(req));
  res.json({ ok: true });
}));

router.post('/backup/targets/:id/password', ...admin, requireReauth, wrap(async (req: any, res: any) => {
  await backup.changeTargetPassword(req.params.id, req.body?.newPassword);
  backup.audit(req.user, 'target.password', { target: req.params.id }, clientIp(req));
  res.json({ ok: true });
}));

router.post('/backup/targets/:id/test', ...admin, wrap(async (req: any, res: any) => {
  res.json(await backup.testTarget(req.params.id));
}));

router.post('/backup/targets/:id/keygen', ...admin, wrap(async (req: any, res: any) => {
  const r = await backup.keygen(req.params.id);
  backup.audit(req.user, 'target.keygen', { target: req.params.id }, clientIp(req));
  res.json(r);
}));

router.get('/backup/targets/:id/snapshots', ...admin, wrap(async (req: any, res: any) => {
  res.json(await backup.listSnapshots(req.params.id));
}));

router.get('/backup/usb-disks', ...admin, wrap(async (_req: any, res: any) => {
  res.json(await backup.usbDisks());
}));

router.get('/backup/audit', ...admin, wrap(async (_req: any, res: any) => {
  res.json(backup.readAudit(200));
}));

// ---------------------------------------------------------------------------
// Tâches
// ---------------------------------------------------------------------------
router.post('/backup/run', ...admin, wrap(async (req: any, res: any) => {
  const job = await backup.startBackup(req.body?.targetId);
  backup.audit(req.user, 'backup.run', { target: req.body?.targetId || 'toutes', job: job.id }, clientIp(req));
  res.json(job);
}));

router.post('/backup/restore', ...admin, requireReauth, wrap(async (req: any, res: any) => {
  const b = req.body || {};
  const job = await backup.startRestore({
    mode: b.mode, appId: b.appId, snapshot: b.snapshot, source: b.source, newNetbirdIdentity: !!b.newNetbirdIdentity,
  });
  backup.audit(req.user, b.mode === 'app' ? 'restore.app' : 'restore.full', {
    app: b.appId || null, snapshot: b.snapshot || 'latest',
    source: b.source?.type === 'import' ? `import:${b.source.importId}` : `target:${b.source?.targetId}`,
    newNetbirdIdentity: !!b.newNetbirdIdentity, job: job.id,
  }, clientIp(req));
  res.json(job);
}));

router.get('/backup/jobs/:id', ...admin, wrap(async (req: any, res: any) => {
  res.json(await backup.jobStatus(req.params.id));
}));

router.post('/backup/jobs/:id/cancel', ...admin, wrap(async (req: any, res: any) => {
  const r = await backup.cancelJob(req.params.id);
  backup.audit(req.user, 'job.cancel', { job: req.params.id }, clientIp(req));
  res.json(r);
}));

router.post('/backup/safety-copies/cleanup', ...admin, requireReauth, wrap(async (req: any, res: any) => {
  const r = await backup.cleanupSafetyCopies();
  backup.audit(req.user, 'safety.cleanup', {}, clientIp(req));
  res.json(r || { ok: true });
}));

// ---------------------------------------------------------------------------
// Téléchargement (export)
// ---------------------------------------------------------------------------
// Pas de ressaisie du mot de passe pour un telechargement (demande produit) : il
// faut une session admin, et le fichier est chiffre avec un mot de passe choisi
// a l'export. Les actions qui modifient ou detruisent restent protegees.
router.post('/backup/export', ...admin, wrap(async (req: any, res: any) => {
  const b = req.body || {};
  const exportReq = { source: b.source === 'live' ? 'live' : b.source, appId: b.appId || undefined, password: b.password };
  backup.exportArgs(exportReq); // validation immédiate (erreur 400 lisible)
  for (const j of exportJobs.values()) {
    if (!FINAL_PHASES.includes(j.phase)) {
      return res.status(409).json({ error: 'Un téléchargement est déjà en préparation : attendez sa fin ou annulez-le.' });
    }
  }

  const job: ExportJob = {
    id: crypto.randomBytes(8).toString('hex'), token: crypto.randomBytes(24).toString('hex'),
    uid: req.user.uid, ip: clientIp(req), req: exportReq, appId: exportReq.appId || null,
    source: exportReq.source === 'live' ? 'live' : `target:${exportReq.source?.targetId}`,
    createdAt: Date.now(), phase: 'prepare', percent: null, bytesDone: 0, bytesTotal: 0, fileSize: null,
    error: null, readyAt: null, endedAt: null, child: null, exited: false, stderrTail: '',
  };
  // Le script demarre tout de suite ; sa sortie (le fichier) reste en attente
  // jusqu'au telechargement (le tube se remplit puis tar patiente).
  job.child = backup.spawnExport(exportReq);
  exportJobs.set(job.id, job);

  let pending = '';
  job.child.stderr.on('data', (d: Buffer) => {
    const text = d.toString();
    job.stderrTail = (job.stderrTail + text).slice(-10000);
    pending += text;
    const lines = pending.split('\n'); pending = lines.pop() || '';
    for (const line of lines) {
      const m = /^@@EXPORT (\w+) ?(.*)$/.exec(line.trim());
      if (!m || FINAL_PHASES.includes(job.phase)) continue;
      const args = m[2].split(' ').map(Number);
      if (m[1] === 'phase') {
        const phase = m[2].split(' ')[0] as ExportPhase;
        if (['prepare', 'encrypt', 'copy', 'ready'].includes(phase)) job.phase = phase;
        if ((phase === 'encrypt' || phase === 'copy') && args[1]) job.bytesTotal = args[1];
        if (phase === 'ready') { job.fileSize = args[1] || null; job.percent = 100; job.readyAt = Date.now(); }
      } else if (m[1] === 'progress') {
        // restic decouvre encore les fichiers au debut : on ne fait jamais reculer la barre
        job.percent = Math.max(job.percent || 0, Math.min(args[0] || 0, 100));
        job.bytesDone = args[1] || 0; if (args[2]) job.bytesTotal = args[2];
      }
    }
  });
  job.child.on('exit', (code: number) => {
    job.exited = true;
    if (code !== 0 && !FINAL_PHASES.includes(job.phase)) {
      const msg = (job.stderrTail.split('\n').reverse().find((l) => l.includes('❌')) || 'Export impossible')
        .replace(/\x1b\[[0-9;]*m/g, '').replace(/^.*❌\s*/, '');
      backup.audit({ uid: job.uid }, 'export.failed', { error: msg }, job.ip);
      exportFail(job, 'error', msg);
    }
  });

  backup.audit(req.user, 'export.prepare', { source: job.source, app: job.appId }, job.ip);
  res.json({ id: job.id });
}));

// Avancement des telechargements (affiche dans la page Sauvegardes)
router.get('/backup/exports', ...admin, (req: any, res: any) => {
  res.json([...exportJobs.values()].sort((a, b) => b.createdAt - a.createdAt).map((j) => exportPublic(j, req.user.uid)));
});

router.post('/backup/exports/:id/cancel', ...admin, (req: any, res: any) => {
  const job = exportJobs.get(req.params.id);
  if (!job) return res.status(404).json({ error: 'Téléchargement introuvable.' });
  exportFail(job, 'cancelled', null);
  backup.audit(req.user, 'export.cancel', { app: job.appId }, clientIp(req));
  res.json(exportPublic(job, req.user.uid));
});

router.delete('/backup/exports/:id', ...admin, (req: any, res: any) => {
  const job = exportJobs.get(req.params.id);
  if (job && FINAL_PHASES.includes(job.phase)) exportJobs.delete(job.id);
  res.json({ ok: true });
});

// Pas de verifyToken ici : le jeton (aléatoire, usage unique) EST l'autorisation,
// ce qui permet un téléchargement natif du navigateur (pas de mise en mémoire).
router.get('/backup/export/:token', (req: any, res: any) => {
  const job = [...exportJobs.values()].find((j) => j.token === req.params.token);
  if (!job || job.phase !== 'ready') {
    return res.status(job ? 409 : 404).json({ error: job ? "Le fichier n'est pas prêt." : 'Lien de téléchargement expiré.' });
  }
  job.phase = 'downloading';
  const date = new Date().toISOString().slice(0, 10);
  const name = `ryvie-${job.appId ? job.appId : 'complet'}-${date}.ryviebackup`;
  res.setHeader('Content-Type', 'application/x-tar');
  res.setHeader('Content-Disposition', `attachment; filename="${name}"`);
  res.setHeader('Cache-Control', 'no-store');

  let finished = false;
  job.child.stdout.on('data', (chunk: Buffer) => {
    if (!res.write(chunk)) { job.child.stdout.pause(); res.once('drain', () => job.child.stdout.resume()); }
  });
  job.child.stdout.on('end', () => {
    const done = () => {
      finished = true;
      if (job.child.exitCode === 0) {
        backup.audit({ uid: job.uid }, 'export.download', { file: name }, job.ip);
        res.end();
        exportJobs.delete(job.id);
      } else {
        res.destroy(); // le navigateur signale un téléchargement échoué
      }
    };
    if (job.exited) done(); else job.child.once('exit', () => done());
  });
  // Téléchargement annulé côté navigateur : on arrête l'export (le script nettoie)
  res.on('close', () => {
    if (!finished) {
      exportFail(job, 'cancelled', 'Téléchargement interrompu dans le navigateur.');
      backup.audit({ uid: job.uid }, 'export.failed', { error: 'téléchargement interrompu' }, job.ip);
    }
  });
});

// ---------------------------------------------------------------------------
// Envoi d'un fichier .ryviebackup par morceaux
// ---------------------------------------------------------------------------
router.post('/backup/uploads', ...admin, requireReauth, wrap(async (req: any, res: any) => {
  const r = await backup.createUpload(req.user.uid, Number(req.body?.size), String(req.body?.name || ''));
  backup.audit(req.user, 'upload.start', { name: req.body?.name, size: Number(req.body?.size) }, clientIp(req));
  res.json(r);
}));

router.get('/backup/uploads/:id', ...admin, wrap(async (req: any, res: any) => {
  res.json(backup.uploadOffset(req.params.id, req.user.uid));
}));

router.put('/backup/uploads/:id', ...admin,
  express.raw({ type: () => true, limit: backup.UPLOAD_CHUNK + 1024 * 1024 }),
  wrap(async (req: any, res: any) => {
    const offset = Number(req.get('x-upload-offset'));
    if (!Number.isFinite(offset) || offset < 0) return res.status(400).json({ error: 'Position manquante.' });
    res.json(backup.appendChunk(req.params.id, req.user.uid, offset, req.body));
  }));

router.delete('/backup/uploads/:id', ...admin, wrap(async (req: any, res: any) => {
  backup.abortUpload(req.params.id, req.user.uid);
  res.json({ ok: true });
}));

router.post('/backup/uploads/:id/complete', ...admin, wrap(async (req: any, res: any) => {
  const r = await backup.completeUpload(req.params.id, req.user.uid, String(req.body?.password || ''));
  backup.audit(req.user, 'import', { import: r?.id, scope: r?.meta?.scope, app: r?.meta?.app || null }, clientIp(req));
  res.json(r);
}));

router.post('/backup/imports/:id/snapshots', ...admin, wrap(async (req: any, res: any) => {
  res.json(await backup.importSnapshots(req.params.id, String(req.body?.password || '')));
}));

router.delete('/backup/imports/:id', ...admin, requireReauth, wrap(async (req: any, res: any) => {
  await backup.deleteImport(req.params.id);
  backup.audit(req.user, 'import.delete', { import: req.params.id }, clientIp(req));
  res.json({ ok: true });
}));

module.exports = router;
