export {};
/**
 * Sauvegardes Ryvie — couche backend.
 *
 * Le backend ne touche jamais lui-même aux données, à btrfs ni à restic : il
 * appelle les scripts de scripts/backup/ via sudo (comme snapshot.sh), avec des
 * arguments en tableau (pas de shell) et les mots de passe sur stdin (jamais en
 * argument ni dans un fichier lisible). Les tâches longues (sauvegarde,
 * restauration) tournent dans une unité systemd indépendante (ryvie-job.sh) :
 * une restauration complète arrête le backend lui-même.
 */
const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { RYVIE_DIR } = require('../../config/paths');

const SCRIPTS_DIR = path.join(RYVIE_DIR, 'scripts', 'backup');
const SCRIPTS: Record<string, string> = {
  backup: path.join(SCRIPTS_DIR, 'ryvie-backup.sh'),
  restore: path.join(SCRIPTS_DIR, 'ryvie-restore.sh'),
  job: path.join(SCRIPTS_DIR, 'ryvie-job.sh'),
};
const CONF_DIR = '/data/config/backup';
const CONF_FILE = path.join(CONF_DIR, 'config.json');
const STATE_DIR = path.join(CONF_DIR, 'state');
const SECRETS_DIR = path.join(CONF_DIR, 'secrets');
const UPLOADS_DIR = '/data/snapshot/backups/uploads';
const SAFETY_DIR = '/data/.ryvie-restore';
const MANIFESTS_DIR = '/data/config/manifests';
const AUDIT_FILE = '/data/logs/backup-audit.jsonl';

const ID_RE = /^[a-z0-9][a-z0-9_-]{0,31}$/;
const SNAP_RE = /^([0-9a-f]{8,64}|latest)$/;
const IMPORT_RE = /^[0-9]{8}-[0-9]{6}-[0-9]{1,6}$/;
const JOB_RE = /^[a-z0-9][a-z0-9-]{5,63}$/;
const TARGET_TYPES = ['local', 'usb', 'smb', 'sftp', 's3', 'b2', 'rest', 'rclone'];
// Variables d'identifiants acceptées par type (écrites dans secrets/<id>.env)
const ENV_KEYS: Record<string, string[]> = {
  s3: ['AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY'],
  b2: ['B2_ACCOUNT_ID', 'B2_ACCOUNT_KEY'],
  smb: ['SMB_PASSWORD'],
  rest: ['RESTIC_REST_USERNAME', 'RESTIC_REST_PASSWORD'],
};

class BackupError extends Error {
  status: number;
  constructor(message: string, status = 400) { super(message); this.status = status; }
}

// ---------------------------------------------------------------------------
// Exécution des scripts
// ---------------------------------------------------------------------------
interface RunResult { code: number; stdout: string; stderr: string }

function runScript(script: 'backup' | 'restore' | 'job', args: string[], opts: { input?: string; timeoutMs?: number } = {}): Promise<RunResult> {
  return new Promise((resolve) => {
    const child = spawn('sudo', ['-n', SCRIPTS[script], ...args], { stdio: ['pipe', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    const timer = setTimeout(() => child.kill('SIGTERM'), opts.timeoutMs || 120000);
    child.stdout.on('data', (d: Buffer) => { stdout += d.toString(); });
    child.stderr.on('data', (d: Buffer) => { stderr += d.toString(); });
    child.on('error', (e: any) => { clearTimeout(timer); resolve({ code: 127, stdout, stderr: String(e?.message || e) }); });
    child.on('close', (code: number) => { clearTimeout(timer); resolve({ code: code ?? 1, stdout, stderr }); });
    if (opts.input !== undefined) child.stdin.write(opts.input);
    child.stdin.end();
  });
}

/** Dernière ligne JSON de stdout */
function lastJson(stdout: string): any {
  const lines = stdout.split('\n').map((l) => l.trim()).filter((l) => l.startsWith('{') || l.startsWith('['));
  for (let i = lines.length - 1; i >= 0; i--) {
    try { return JSON.parse(lines[i]); } catch (_) { /* ligne suivante */ }
  }
  return null;
}

/** Message d'erreur lisible (ligne ❌ du script) */
function scriptError(r: RunResult, fallback: string): string {
  const json = lastJson(r.stdout);
  if (json && json.error) return json.error;
  const line = r.stderr.split('\n').reverse().find((l) => l.includes('❌'));
  if (line) return line.replace(/\x1b\[[0-9;]*m/g, '').replace(/^.*❌\s*/, '').trim();
  return fallback;
}

async function runJson(script: 'backup' | 'restore' | 'job', args: string[], opts: { input?: string; timeoutMs?: number } = {}, fallback = 'Opération impossible') {
  const r = await runScript(script, args, opts);
  const json = lastJson(r.stdout);
  if (r.code !== 0 && !(json && json.ok !== false && r.code === 2)) {
    throw new BackupError(scriptError(r, fallback), 400);
  }
  return json;
}

// ---------------------------------------------------------------------------
// Lecture de l'état (fichiers lisibles sans privilège)
// ---------------------------------------------------------------------------
function readJsonFile(file: string, def: any): any {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch (_) { return def; }
}

function readConfig(): any {
  const c = readJsonFile(CONF_FILE, null) || {};
  return {
    version: 1,
    schedule: c.schedule || { enabled: false, frequency: 'daily', time: '03:30', weekday: 'Sun' },
    targets: Array.isArray(c.targets) ? c.targets : [],
  };
}

async function secretsPresence(): Promise<Set<string>> {
  // Le dossier des secrets est root 0700 : on liste seulement les noms de fichiers.
  return new Promise((resolve) => {
    const child = spawn('sudo', ['-n', 'ls', '-1', SECRETS_DIR], { stdio: ['ignore', 'pipe', 'ignore'] });
    let out = '';
    child.stdout.on('data', (d: Buffer) => { out += d.toString(); });
    child.on('close', () => resolve(new Set(out.split('\n').map((l) => l.trim()).filter(Boolean))));
    child.on('error', () => resolve(new Set()));
  });
}

function nextScheduledRun(): Promise<string | null> {
  return new Promise((resolve) => {
    const child = spawn('systemctl', ['show', 'ryvie-backup.timer', '-p', 'NextElapseUSecRealtime', '--value'], { stdio: ['ignore', 'pipe', 'ignore'] });
    let out = '';
    child.stdout.on('data', (d: Buffer) => { out += d.toString(); });
    child.on('close', () => {
      const v = out.trim();
      const d = v && v !== 'n/a' ? new Date(v.replace(/^[A-Za-z]{3} /, '')) : null;
      resolve(d && !isNaN(d.getTime()) ? d.toISOString() : null);
    });
    child.on('error', () => resolve(null));
  });
}

function resticVersion(): Promise<string | null> {
  return new Promise((resolve) => {
    const child = spawn('restic', ['version'], { stdio: ['ignore', 'pipe', 'ignore'] });
    let out = '';
    child.stdout.on('data', (d: Buffer) => { out += d.toString(); });
    child.on('close', (code: number) => resolve(code === 0 ? (out.split(' ')[1] || null) : null));
    child.on('error', () => resolve(null));
  });
}

function freeBytes(dir = '/data'): number | null {
  try {
    const st = fs.statfsSync(dir);
    return Number(st.bavail) * Number(st.bsize);
  } catch (_) { return null; }
}

function installedApps(): string[] {
  try {
    return fs.readdirSync(MANIFESTS_DIR, { withFileTypes: true })
      .filter((d: any) => d.isDirectory() && ID_RE.test(d.name)).map((d: any) => d.name).sort();
  } catch (_) { return []; }
}

function safetyCopies(): any[] {
  try {
    return fs.readdirSync(SAFETY_DIR, { withFileTypes: true })
      .filter((d: any) => d.isDirectory())
      .map((d: any) => ({ id: d.name, ...readJsonFile(path.join(SAFETY_DIR, d.name, 'restore.json'), {}) }))
      .sort((a: any, b: any) => (a.id < b.id ? 1 : -1));
  } catch (_) { return []; }
}

/** Cible telle qu'exposée au navigateur : jamais de secret, seulement leur présence. */
function publicTarget(t: any, secrets: Set<string>) {
  return {
    ...t,
    enabled: t.enabled !== false,
    secrets: {
      password: secrets.has(`${t.id}.password`),
      credentials: secrets.has(`${t.id}.env`),
      sshKey: secrets.has(`${t.id}.ssh_key`),
      rclone: secrets.has(`${t.id}.rclone.conf`),
    },
    state: readJsonFile(path.join(STATE_DIR, `${t.id}.json`), {}),
  };
}

async function getStatus() {
  const config = readConfig();
  const [secrets, nextRun, restic, jobsRes, importsRes] = await Promise.all([
    secretsPresence(),
    nextScheduledRun(),
    resticVersion(),
    runScript('job', ['list'], { timeoutMs: 15000 }),
    runScript('restore', ['imports', '--json'], { timeoutMs: 30000 }),
  ]);
  const jobs = lastJson(jobsRes.stdout) || [];
  return {
    resticVersion: restic,
    schedule: { ...config.schedule, nextRun },
    targets: config.targets.map((t: any) => publicTarget(t, secrets)),
    jobs,
    runningJob: jobs.find((j: any) => j.state === 'running' || j.state === 'queued') || null,
    imports: lastJson(importsRes.stdout) || [],
    safetyCopies: safetyCopies(),
    apps: installedApps(),
    freeBytes: freeBytes(),
  };
}

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------
/**
 * Enregistre la configuration. `secrets` : { [targetId]: { password?, env?: {K: V}, rclone? } }
 * Une nouvelle cible doit fournir son mot de passe (8 caractères minimum).
 */
async function saveConfig(body: any) {
  const current = readConfig();
  const targets = Array.isArray(body?.targets) ? body.targets : null;
  if (!targets) throw new BackupError('Liste des destinations manquante.');
  const secrets = body.secrets || {};
  const existingIds = new Set(current.targets.map((t: any) => t.id));
  const present = await secretsPresence();
  for (const t of targets) {
    if (!t || !ID_RE.test(t.id || '')) throw new BackupError('Identifiant de destination invalide.');
    if (!TARGET_TYPES.includes(t.type)) throw new BackupError(`Type de destination inconnu : ${t.type}`);
    const pw = secrets[t.id]?.password;
    if (!existingIds.has(t.id) && !present.has(`${t.id}.password`) && !(typeof pw === 'string' && pw.length >= 8)) {
      throw new BackupError(`La destination « ${t.name || t.id} » a besoin d'un mot de passe (8 caractères minimum).`);
    }
  }
  const payload = JSON.stringify({ version: 1, schedule: body.schedule || current.schedule, targets });
  await runJson('backup', ['config-set', '--json'], { input: payload }, 'Configuration refusée');

  for (const [id, s] of Object.entries<any>(secrets)) {
    if (!ID_RE.test(id) || !targets.some((t: any) => t.id === id)) continue;
    if (typeof s.password === 'string' && s.password.length > 0 && !present.has(`${id}.password`)) {
      if (/[\r\n]/.test(s.password)) throw new BackupError('Mot de passe invalide.');
      await runJson('backup', ['secret-set', '--target', id, '--kind', 'password', '--json'], { input: `${s.password}\n` });
    }
    if (s.env && typeof s.env === 'object') {
      const type = targets.find((t: any) => t.id === id)?.type;
      const allowed = ENV_KEYS[type] || [];
      const lines = Object.entries<any>(s.env)
        .filter(([k, v]) => allowed.includes(k) && typeof v === 'string' && v.length > 0 && !/[\r\n]/.test(v))
        .map(([k, v]) => `${k}=${v}`);
      if (lines.length) await runJson('backup', ['secret-set', '--target', id, '--kind', 'env', '--json'], { input: lines.join('\n') + '\n' });
    }
    if (typeof s.rclone === 'string' && s.rclone.trim()) {
      await runJson('backup', ['secret-set', '--target', id, '--kind', 'rclone', '--json'], { input: s.rclone });
    }
  }
  // Destinations retirées
  for (const old of current.targets) {
    if (!targets.some((t: any) => t.id === old.id)) {
      await runJson('backup', ['target-delete', '--target', old.id, '--json']);
    }
  }
  return getStatus();
}

async function deleteTarget(id: string) {
  if (!ID_RE.test(id)) throw new BackupError('Identifiant invalide.');
  await runJson('backup', ['target-delete', '--target', id, '--json']);
}

async function changeTargetPassword(id: string, newPassword: string) {
  if (!ID_RE.test(id)) throw new BackupError('Identifiant invalide.');
  if (typeof newPassword !== 'string' || newPassword.length < 8 || /[\r\n]/.test(newPassword)) {
    throw new BackupError('Mot de passe trop court (8 caractères minimum).');
  }
  await runJson('backup', ['passwd', '--target', id, '--json'], { input: `${newPassword}\n`, timeoutMs: 300000 });
}

async function testTarget(id: string) {
  if (!ID_RE.test(id)) throw new BackupError('Identifiant invalide.');
  const r = await runScript('backup', ['test', '--target', id, '--json'], { timeoutMs: 180000 });
  return lastJson(r.stdout) || { ok: false, status: 'error', message: scriptError(r, 'Test impossible') };
}

async function keygen(id: string) {
  if (!ID_RE.test(id)) throw new BackupError('Identifiant invalide.');
  return runJson('backup', ['keygen', '--target', id, '--json'], {}, 'Génération de clé impossible');
}

async function usbDisks() {
  const r = await runScript('backup', ['usb-disks'], { timeoutMs: 15000 });
  return lastJson(r.stdout) || [];
}

async function listSnapshots(id: string) {
  if (!ID_RE.test(id)) throw new BackupError('Identifiant invalide.');
  return runJson('backup', ['snapshots', '--target', id, '--all-hosts', '--json'], { timeoutMs: 600000 }, 'Lecture des sauvegardes impossible');
}

// ---------------------------------------------------------------------------
// Tâches (sauvegarde / restauration) — indépendantes du backend
// ---------------------------------------------------------------------------
function newJobId(kind: string) {
  return `${kind}-${Date.now().toString(36)}-${crypto.randomBytes(3).toString('hex')}`;
}

async function startJob(kind: string, cmd: string[], password?: string) {
  const id = newJobId(kind);
  const args = ['start', id];
  if (password) args.push('--password-stdin');
  args.push('--', ...cmd);
  await runJson('job', args, { input: password ? `${password}\n` : undefined, timeoutMs: 30000 }, 'Lancement impossible');
  return { id };
}

async function startBackup(targetId?: string) {
  const cmd = ['backup', 'run', '--json'];
  if (targetId) {
    if (!ID_RE.test(targetId)) throw new BackupError('Identifiant invalide.');
    cmd.push('--target', targetId);
  }
  return startJob('backup', cmd);
}

interface RestoreRequest {
  mode: 'full' | 'app';
  appId?: string;
  snapshot?: string;
  source: { type: 'target'; targetId: string } | { type: 'import'; importId: string; password: string };
  newNetbirdIdentity?: boolean;
}

async function startRestore(r: RestoreRequest) {
  const snapshot = r.snapshot || 'latest';
  if (!SNAP_RE.test(snapshot)) throw new BackupError('Sauvegarde invalide.');
  const cmd = ['restore', r.mode === 'app' ? 'app' : 'full'];
  if (r.mode === 'app') {
    if (!ID_RE.test(r.appId || '')) throw new BackupError('App invalide.');
    cmd.push(r.appId);
  } else if (r.mode !== 'full') {
    throw new BackupError('Mode de restauration invalide.');
  }
  let password: string | undefined;
  if (r.source?.type === 'target') {
    if (!ID_RE.test(r.source.targetId || '')) throw new BackupError('Destination invalide.');
    cmd.push('--target', r.source.targetId);
  } else if (r.source?.type === 'import') {
    if (!IMPORT_RE.test(r.source.importId || '')) throw new BackupError('Import invalide.');
    if (!r.source.password) throw new BackupError('Mot de passe de la sauvegarde requis.');
    cmd.push('--import', r.source.importId);
    password = r.source.password;
  } else {
    throw new BackupError('Source de restauration invalide.');
  }
  cmd.push('--snapshot', snapshot, '--yes', '--json');
  if (r.mode === 'full' && r.newNetbirdIdentity) cmd.push('--new-netbird-identity');
  return startJob(r.mode === 'app' ? 'restore-app' : 'restore-full', cmd, password);
}

async function jobStatus(id: string) {
  if (!JOB_RE.test(id)) throw new BackupError('Tâche invalide.');
  return runJson('job', ['status', id], { timeoutMs: 15000 }, 'Tâche introuvable');
}

async function cancelJob(id: string) {
  if (!JOB_RE.test(id)) throw new BackupError('Tâche invalide.');
  return runJson('job', ['cancel', id], { timeoutMs: 60000 });
}

async function cleanupSafetyCopies() {
  return runJson('restore', ['cleanup', '--all', '--json'], { timeoutMs: 900000 }, 'Nettoyage impossible');
}

// ---------------------------------------------------------------------------
// Export (téléchargement navigateur) — flux direct, rien n'est stocké en plus
// ---------------------------------------------------------------------------
interface ExportRequest { source: 'live' | { targetId: string; snapshot?: string }; appId?: string; password: string }

function exportArgs(req: ExportRequest): string[] {
  if (typeof req.password !== 'string' || req.password.length < 8 || /[\r\n]/.test(req.password)) {
    throw new BackupError('Mot de passe du fichier trop court (8 caractères minimum).');
  }
  const args = ['export', '--password-stdin', '--output', '-'];
  if (req.source === 'live') {
    args.push('--live');
    if (req.appId) {
      if (!ID_RE.test(req.appId)) throw new BackupError('App invalide.');
      args.push('--app', req.appId);
    }
  } else {
    const s = req.source;
    if (!s || !ID_RE.test(s.targetId || '')) throw new BackupError('Destination invalide.');
    if (req.appId) throw new BackupError("L'export d'une seule app se fait depuis l'état actuel.");
    const snap = s.snapshot || 'latest';
    if (!SNAP_RE.test(snap)) throw new BackupError('Sauvegarde invalide.');
    args.push('--target', s.targetId, '--snapshot', snap);
  }
  return args;
}

/** Lance l'export et renvoie le processus (stdout = archive). */
function spawnExport(req: ExportRequest) {
  const args = exportArgs(req);
  const child = spawn('sudo', ['-n', SCRIPTS.backup, ...args], { stdio: ['pipe', 'pipe', 'pipe'] });
  child.stdin.write(`${req.password}\n`);
  child.stdin.end();
  return child;
}

// ---------------------------------------------------------------------------
// Envoi de fichiers .ryviebackup par morceaux (reprise possible)
// ---------------------------------------------------------------------------
const UPLOAD_CHUNK = 16 * 1024 * 1024;
const MAX_UPLOAD = 4 * 1024 ** 4; // 4 To
const uploads = new Map<string, { uid: string; size: number; file: string; name: string; createdAt: number }>();

async function createUpload(uid: string, size: number, name: string) {
  if (!Number.isFinite(size) || size <= 0 || size > MAX_UPLOAD) throw new BackupError('Taille de fichier invalide.');
  if (typeof name !== 'string' || !/\.ryviebackup$/i.test(name)) throw new BackupError('Choisissez un fichier .ryviebackup.');
  await runJson('restore', ['uploads-prepare', '--json'], {}, "Préparation de l'envoi impossible");
  const free = freeBytes('/data');
  // le fichier + son extraction : ~2x sa taille, le temps de l'import
  if (free !== null && free < size * 2.1) {
    throw new BackupError(`Espace insuffisant : ${Math.ceil((size * 2.1) / 1024 ** 3)} Go nécessaires, ${Math.floor(free / 1024 ** 3)} Go libres.`);
  }
  const id = crypto.randomBytes(16).toString('hex');
  const file = path.join(UPLOADS_DIR, `${id}.part`);
  fs.writeFileSync(file, '', { mode: 0o600 });
  uploads.set(id, { uid, size, file, name, createdAt: Date.now() });
  return { uploadId: id, chunkSize: UPLOAD_CHUNK, offset: 0 };
}

function getUpload(id: string, uid: string) {
  if (!/^[0-9a-f]{32}$/.test(id)) throw new BackupError('Envoi inconnu.', 404);
  const u = uploads.get(id);
  if (!u || u.uid !== uid || !fs.existsSync(u.file)) throw new BackupError('Envoi inconnu ou expiré.', 404);
  return u;
}

function uploadOffset(id: string, uid: string) {
  const u = getUpload(id, uid);
  return { offset: fs.statSync(u.file).size, size: u.size };
}

function appendChunk(id: string, uid: string, offset: number, chunk: Buffer) {
  const u = getUpload(id, uid);
  const current = fs.statSync(u.file).size;
  if (offset !== current) {
    const e: any = new BackupError('Position incorrecte', 409); e.offset = current; throw e;
  }
  if (!Buffer.isBuffer(chunk) || chunk.length === 0) throw new BackupError('Morceau vide.');
  if (current + chunk.length > u.size) throw new BackupError('Le fichier dépasse la taille annoncée.');
  fs.appendFileSync(u.file, chunk);
  return { offset: current + chunk.length, size: u.size };
}

function abortUpload(id: string, uid: string) {
  const u = getUpload(id, uid);
  try { fs.unlinkSync(u.file); } catch (_) { /* déjà supprimé */ }
  uploads.delete(id);
}

async function completeUpload(id: string, uid: string, password: string) {
  const u = getUpload(id, uid);
  if (fs.statSync(u.file).size !== u.size) throw new BackupError('Envoi incomplet.');
  const args = ['import', '--file', u.file, '--delete-source', '--json'];
  const input = password ? `${password}\n` : undefined;
  if (password) args.splice(1, 0, '--password-stdin');
  const res = await runJson('restore', args, { input, timeoutMs: 6 * 3600 * 1000 }, 'Import impossible');
  uploads.delete(id);
  return res;
}

async function importSnapshots(importId: string, password: string) {
  if (!IMPORT_RE.test(importId)) throw new BackupError('Import invalide.');
  if (!password) throw new BackupError('Mot de passe requis.');
  return runJson('restore', ['list', '--import', importId, '--password-stdin', '--json'], { input: `${password}\n`, timeoutMs: 300000 }, 'Lecture impossible');
}

async function deleteImport(importId: string) {
  if (!IMPORT_RE.test(importId)) throw new BackupError('Import invalide.');
  return runJson('restore', ['import-delete', importId, '--json']);
}

// Copies de secours des restaurations (/data/.ryvie-restore) : supprimées
// automatiquement après 7 jours (elles pèsent la taille de ce qui a été restauré).
const SAFETY_COPY_MAX_DAYS = 7;
async function autoCleanupSafetyCopies() {
  try {
    const r = await runJson('restore', ['cleanup', '--older-than', String(SAFETY_COPY_MAX_DAYS), '--json'],
      { timeoutMs: 900000 }, 'Nettoyage automatique des copies de secours impossible');
    if (r?.deleted) {
      console.log(`[backup] ${r.deleted} copie(s) de secours de plus de ${SAFETY_COPY_MAX_DAYS} jours supprimée(s)`);
      audit({ uid: 'système' }, 'safety.autocleanup', { deleted: r.deleted, olderThanDays: SAFETY_COPY_MAX_DAYS });
    }
  } catch (e: any) {
    // Ex. une sauvegarde ou une restauration en cours (verrou) : nouvel essai demain
    console.warn('[backup] nettoyage automatique des copies de secours :', e?.message);
  }
}
setTimeout(autoCleanupSafetyCopies, 10 * 60 * 1000).unref();
setInterval(autoCleanupSafetyCopies, 24 * 3600 * 1000).unref();

// Envois abandonnés (backend redémarré ou navigateur fermé) : nettoyés après 48 h
setInterval(() => {
  const limit = Date.now() - 48 * 3600 * 1000;
  for (const [id, u] of uploads) {
    if (u.createdAt < limit) { try { fs.unlinkSync(u.file); } catch (_) { /* */ } uploads.delete(id); }
  }
}, 3600 * 1000).unref();

// ---------------------------------------------------------------------------
// Journal d'audit
// ---------------------------------------------------------------------------
function audit(user: any, action: string, details: Record<string, any> = {}, ip?: string) {
  const entry = { at: new Date().toISOString(), user: user?.uid || 'inconnu', action, ip: ip || null, ...details };
  try { fs.appendFileSync(AUDIT_FILE, JSON.stringify(entry) + '\n', { mode: 0o640 }); } catch (e: any) {
    console.error('[backup] audit impossible :', e?.message);
  }
}

function readAudit(limit = 100): any[] {
  try {
    return fs.readFileSync(AUDIT_FILE, 'utf8').trim().split('\n').slice(-limit).reverse()
      .map((l: string) => { try { return JSON.parse(l); } catch (_) { return null; } }).filter(Boolean);
  } catch (_) { return []; }
}

module.exports = {
  BackupError, ID_RE, SNAP_RE, IMPORT_RE, JOB_RE, TARGET_TYPES, ENV_KEYS, UPLOAD_CHUNK,
  readConfig, getStatus, saveConfig, deleteTarget, changeTargetPassword, testTarget, keygen, usbDisks, listSnapshots,
  startBackup, startRestore, jobStatus, cancelJob, cleanupSafetyCopies,
  exportArgs, spawnExport,
  createUpload, uploadOffset, appendChunk, abortUpload, completeUpload, importSnapshots, deleteImport,
  audit, readAudit,
};
