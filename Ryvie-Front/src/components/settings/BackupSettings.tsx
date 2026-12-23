import React from 'react';
import { FontAwesomeIcon } from '@fortawesome/react-fontawesome';
import {
  faHardDrive, faCloud, faServer, faFolderOpen, faNetworkWired, faCloudArrowUp, faClockRotateLeft, faDownload,
  faGear, faCircleCheck, faTriangleExclamation, faCircleXmark, faEllipsisVertical, faPlus, faArrowRotateLeft,
  faBoxArchive, faXmark, faLock, faPlay, faFileArrowUp, faRotate, faPen, faTrash, faKey, faShieldHalved,
  faChevronDown, faChevronRight, faCopy, faBoxOpen,
} from '@fortawesome/free-solid-svg-icons';
import { faUsb, faWindows } from '@fortawesome/free-brands-svg-icons';
import axios from '../../utils/setupAxios';
import urlsConfig from '../../config/urls';
import { useLanguage } from '../../contexts/LanguageContext';
import '../../styles/components/BackupSettings.css';

const { getServerUrl } = urlsConfig;

/**
 * Gestion des sauvegardes (page /settings/backups, admins uniquement).
 * Les actions sensibles demandent de ressaisir son mot de passe (jeton de 5 min
 * côté backend) ; les secrets ne sont jamais renvoyés par le serveur.
 */

type TargetType = 'local' | 'usb' | 'smb' | 'sftp' | 's3' | 'b2' | 'rest' | 'rclone';
interface Target {
  id: string; name?: string; type: TargetType; enabled?: boolean;
  path?: string; uuid?: string; subpath?: string; host?: string; share?: string; username?: string; domain?: string;
  port?: number; user?: string; endpoint?: string; bucket?: string; prefix?: string; region?: string; storageClass?: string;
  url?: string; remote?: string; retention?: Record<string, number>;
  secrets?: { password: boolean; credentials: boolean; sshKey: boolean; rclone: boolean };
  state?: any;
}
interface Snapshot { id: string; short_id: string; time: string; host: string; version?: string; apps: string[] }
interface Job { id: string; script: string; command: string; state: string; error?: string; result?: any; logTail?: string }
interface Status {
  resticVersion: string | null;
  schedule: { enabled: boolean; frequency: 'daily' | 'weekly'; time: string; weekday: string; nextRun: string | null };
  targets: Target[]; jobs: Job[]; runningJob: Job | null;
  imports: { id: string; size: number; meta: any }[];
  safetyCopies: { id: string; command?: string; app?: string; snapshot?: string }[];
  apps: string[]; freeBytes: number | null;
}
type Source = { type: 'target'; targetId: string } | { type: 'import'; importId: string; password: string };
type Api = (method: 'get' | 'post' | 'put' | 'delete', p: string, data?: any, opts?: { sensitive?: boolean; timeout?: number }) => Promise<any>;
type Tr = (k: string, p?: Record<string, string | number>) => string;
type Say = (kind: 'ok' | 'err' | 'info', text: string) => void;

const TYPES: { type: TargetType; icon: any; color: string }[] = [
  { type: 'usb', icon: faUsb, color: '#7c3aed' },
  { type: 'smb', icon: faWindows, color: '#2563eb' },
  { type: 'sftp', icon: faServer, color: '#0f766e' },
  { type: 's3', icon: faCloud, color: '#d97706' },
  { type: 'b2', icon: faCloud, color: '#dc2626' },
  { type: 'local', icon: faFolderOpen, color: '#0284c7' },
  { type: 'rest', icon: faNetworkWired, color: '#4b5563' },
  { type: 'rclone', icon: faCloudArrowUp, color: '#db2777' },
];
const typeMeta = (t: TargetType) => TYPES.find((x) => x.type === t) || TYPES[0];

// Champs par type : `main` toujours visibles, `adv` dans « Options avancées »
const FIELDS: Record<TargetType, { main: { key: string; required?: boolean }[]; adv: string[] }> = {
  local: { main: [{ key: 'path', required: true }], adv: [] },
  usb: { main: [{ key: 'uuid', required: true }], adv: ['subpath'] },
  smb: { main: [{ key: 'host', required: true }, { key: 'share', required: true }, { key: 'username', required: true }], adv: ['subpath', 'domain'] },
  sftp: { main: [{ key: 'host', required: true }, { key: 'user', required: true }, { key: 'path', required: true }], adv: ['port'] },
  s3: { main: [{ key: 'endpoint' }, { key: 'bucket', required: true }], adv: ['prefix', 'region', 'storageClass'] },
  b2: { main: [{ key: 'bucket', required: true }], adv: ['prefix'] },
  rest: { main: [{ key: 'url', required: true }], adv: [] },
  rclone: { main: [{ key: 'remote', required: true }], adv: [] },
};
const SECRET_FIELDS: Record<string, string[]> = {
  smb: ['SMB_PASSWORD'], s3: ['AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY'],
  b2: ['B2_ACCOUNT_ID', 'B2_ACCOUNT_KEY'], rest: ['RESTIC_REST_USERNAME', 'RESTIC_REST_PASSWORD'],
};
const CONFIG_KEYS = ['id', 'name', 'type', 'enabled', 'retention', 'prune', 'check', 'excludes', 'compression', 'limitUploadKiB',
  'path', 'uuid', 'subpath', 'host', 'share', 'username', 'domain', 'smbVersion', 'port', 'user', 'endpoint', 'bucket', 'prefix',
  'region', 'storageClass', 'url', 'remote'];
const WEEKDAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

const fmtBytes = (n?: number | null) => {
  if (n === null || n === undefined) return '—';
  const u = ['o', 'Ko', 'Mo', 'Go', 'To']; let i = 0; let v = n;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return `${v.toFixed(v < 10 && i > 0 ? 1 : 0)} ${u[i]}`;
};
const cleanTarget = (t: Target) => Object.fromEntries(Object.entries(t).filter(([k, v]) => CONFIG_KEYS.includes(k) && v !== '' && v !== undefined && v !== null));
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const sameSource = (a: Source | null, b: Source) => !!a && a.type === b.type
  && (a.type === 'target' ? a.targetId === (b as any).targetId : a.importId === (b as any).importId);

type ExportJob = {
  id: string; appId: string | null; source: string; createdAt: number;
  phase: 'prepare' | 'encrypt' | 'copy' | 'ready' | 'downloading' | 'error' | 'cancelled';
  percent: number | null; bytesDone: number; bytesTotal: number; fileSize: number | null;
  error: string | null; mine: boolean; url: string | null;
};
const EXPORT_ACTIVE = ['prepare', 'encrypt', 'copy', 'ready', 'downloading'];

function triggerDownload(url: string) {
  const a = document.createElement('a');
  a.href = url; a.rel = 'noopener'; document.body.appendChild(a); a.click(); a.remove();
}

function useTimeFormat(language: string) {
  return React.useMemo(() => {
    const lang = language || 'fr';
    const rtf = new Intl.RelativeTimeFormat(lang, { numeric: 'auto' });
    const rel = (iso?: string | null) => {
      if (!iso) return '';
      const diff = (new Date(iso).getTime() - Date.now()) / 1000;
      const abs = Math.abs(diff);
      if (abs < 60) return rtf.format(Math.round(diff), 'second');
      if (abs < 3600) return rtf.format(Math.round(diff / 60), 'minute');
      if (abs < 86400) return rtf.format(Math.round(diff / 3600), 'hour');
      if (abs < 86400 * 30) return rtf.format(Math.round(diff / 86400), 'day');
      return rtf.format(Math.round(diff / (86400 * 30)), 'month');
    };
    const day = (iso?: string) => (iso ? new Date(iso).toLocaleDateString(lang, { weekday: 'short', day: 'numeric', month: 'short' }) : '');
    const hour = (iso?: string) => (iso ? new Date(iso).toLocaleTimeString(lang, { hour: '2-digit', minute: '2-digit' }) : '');
    return { rel, day, hour };
  }, [language]);
}
type TF = ReturnType<typeof useTimeFormat>;

// ===========================================================================
const BackupSettings: React.FC<{ accessMode: string }> = ({ accessMode }) => {
  const { t, language } = useLanguage();
  const tb: Tr = (k, p) => t(`settings.backup.${k}`, p);
  const tf = useTimeFormat(language);
  const serverUrl = getServerUrl(accessMode || 'private');

  const [status, setStatus] = React.useState<Status | null>(null);
  const [loading, setLoading] = React.useState(true);
  const [error, setError] = React.useState<string | null>(null);
  const [toast, setToast] = React.useState<{ kind: 'ok' | 'err' | 'info'; text: string } | null>(null);
  const [tab, setTab] = React.useState<'targets' | 'restore' | 'file' | 'settings'>('targets');
  const [restoreSource, setRestoreSource] = React.useState<Source | null>(null);
  const say: Say = (kind, text) => setToast({ kind, text });

  // --- Ressaisie du mot de passe ---
  const reauthRef = React.useRef<{ token: string; exp: number } | null>(null);
  const [reauth, setReauth] = React.useState<null | { resolve: (tok: string | null) => void }>(null);
  const getReauth = React.useCallback((): Promise<string | null> => {
    const cur = reauthRef.current;
    if (cur && cur.exp > Date.now() + 10000) return Promise.resolve(cur.token);
    return new Promise((resolve) => setReauth({ resolve }));
  }, []);

  const api: Api = React.useCallback(async (method, p, data, opts = {}) => {
    const headers: any = {};
    if (opts.sensitive) {
      const tok = await getReauth();
      if (!tok) throw new Error(tb('cancelled'));
      headers['X-Reauth-Token'] = tok;
    }
    try {
      const r = await axios.request({ method, url: `${serverUrl}${p}`, data, headers, timeout: opts.timeout || 60000 });
      return r.data;
    } catch (err: any) {
      if (err?.response?.data?.code === 'REAUTH_REQUIRED') reauthRef.current = null;
      if (err?.response?.status === 404 && !err?.response?.data?.error) throw new Error(tb('apiMissing'));
      throw new Error(err?.response?.data?.error || err?.message || tb('genericError'));
    }
  }, [serverUrl, getReauth]); // eslint-disable-line react-hooks/exhaustive-deps

  // Telechargements en preparation : suivis ici, annulables, lances tout seuls quand prets
  const [exports, setExports] = React.useState<ExportJob[]>([]);
  const launched = React.useRef<Set<string>>(new Set());
  const loadExports = React.useCallback(async () => {
    try {
      const r = await axios.get(`${serverUrl}/api/backup/exports`, { timeout: 15000 });
      const jobs: ExportJob[] = Array.isArray(r.data) ? r.data : [];
      setExports(jobs);
      for (const j of jobs) {
        if (j.mine && j.phase === 'ready' && j.url && !launched.current.has(j.id)) {
          launched.current.add(j.id);
          triggerDownload(`${serverUrl}${j.url}`);
        }
      }
    } catch (_) { /* suivi best effort */ }
  }, [serverUrl]);
  React.useEffect(() => { loadExports(); }, [loadExports]);
  const exportsActive = exports.some((j) => EXPORT_ACTIVE.includes(j.phase));
  React.useEffect(() => {
    if (!exportsActive) return undefined;
    const timer = setInterval(loadExports, 1500);
    return () => clearInterval(timer);
  }, [exportsActive, loadExports]);
  const exportStarted = React.useCallback(() => { say('info', tb('exportStarted')); loadExports(); }, [loadExports]); // eslint-disable-line react-hooks/exhaustive-deps
  const cancelExport = async (id: string) => {
    try { await axios.post(`${serverUrl}/api/backup/exports/${id}/cancel`, {}, { timeout: 15000 }); } catch (_) { /* deja termine */ }
    loadExports();
  };
  const dismissExport = async (id: string) => {
    try { await axios.delete(`${serverUrl}/api/backup/exports/${id}`, { timeout: 15000 }); } catch (_) { /* ignore */ }
    setExports((list) => list.filter((j) => j.id !== id));
  };

  const load = React.useCallback(async () => {
    try { setStatus(await api('get', '/api/backup/status')); setError(null); } catch (e: any) { setError(e.message); } finally { setLoading(false); }
  }, [api]);
  React.useEffect(() => { load(); }, [load]);

  // --- Tâche en cours (suivie même pendant un redémarrage du serveur) ---
  const [jobId, setJobId] = React.useState<string | null>(null);
  const [job, setJob] = React.useState<Job | null>(null);
  const [serverDown, setServerDown] = React.useState(false);
  const [showLog, setShowLog] = React.useState(false);
  React.useEffect(() => { if (status?.runningJob && !jobId) setJobId(status.runningJob.id); }, [status, jobId]);
  React.useEffect(() => {
    if (!jobId) return undefined;
    let stop = false;
    (async () => {
      while (!stop) {
        try {
          const j = await api('get', `/api/backup/jobs/${jobId}`, undefined, { timeout: 15000 });
          if (stop) break;
          setJob(j); setServerDown(false);
          if (!['running', 'queued'].includes(j.state)) {
            load();
            if (j.state === 'succeeded') say('ok', tb(`done_${j.script}_${j.command}`));
            else if (j.state !== 'cancelled') say('err', j.error || tb('jobFailed'));
            break;
          }
        } catch (_) { setServerDown(true); }
        await sleep(2500);
      }
    })();
    return () => { stop = true; };
  }, [jobId]); // eslint-disable-line react-hooks/exhaustive-deps
  const running = !!job && ['running', 'queued'].includes(job.state);
  const startJob = (id: string, script: string, command: string) => {
    setToast(null); setShowLog(false); setJob({ id, script, command, state: 'queued' }); setJobId(id);
  };

  const runBackup = async (targetId?: string) => {
    try { const r = await api('post', '/api/backup/run', { targetId }); startJob(r.id, 'backup', 'run'); } catch (e: any) { say('err', e.message); }
  };
  const saveConfig = async (targets: Target[], secrets: any = {}, schedule?: any) => {
    const s = await api('put', '/api/backup/config', { schedule: schedule || status?.schedule, targets: targets.map(cleanTarget), secrets }, { sensitive: true, timeout: 120000 });
    setStatus(s);
  };
  const openRestore = (src: Source) => { setRestoreSource(src); setTab('restore'); };

  // --- Fenêtres ---
  const [wizard, setWizard] = React.useState<null | { target?: Target }>(null);
  const [restoreWiz, setRestoreWiz] = React.useState<null | { snap: Snapshot; source: Source }>(null);
  const [downloadSnap, setDownloadSnap] = React.useState<null | { targetId: string; snap: Snapshot }>(null);
  const [unlockImport, setUnlockImport] = React.useState<null | string>(null);

  if (loading) return <div className="bk"><div className="bk-hero"><FontAwesomeIcon icon={faRotate} className="bk-spin" /> {t('common.loading')}</div></div>;
  if (error || !status) return <div className="bk"><div className="bk-alert err"><FontAwesomeIcon icon={faCircleXmark} /> {error || tb('genericError')}</div></div>;

  // --- État global ---
  const lastSuccess = status.targets.map((x) => x.state?.lastSuccess).filter(Boolean).sort().pop();
  const failing = status.targets.filter((x) => x.state?.lastRun && x.state.lastRun.ok === false);
  const stale = !lastSuccess || Date.now() - new Date(lastSuccess).getTime() > 8 * 86400000;
  let heroKind = 'ok'; let heroIcon = faCircleCheck; let heroTitle = tb('heroOk');
  if (running) { heroKind = 'run'; heroIcon = faRotate; heroTitle = tb(`running_${job!.script}_${job!.command}`); }
  else if (!status.targets.length) { heroKind = 'warn'; heroIcon = faShieldHalved; heroTitle = tb('heroNone'); }
  else if (failing.length) { heroKind = 'err'; heroIcon = faCircleXmark; heroTitle = tb('heroFailing'); }
  else if (stale) { heroKind = 'warn'; heroIcon = faTriangleExclamation; heroTitle = tb('heroStale'); }
  const fullRestoreDone = job?.state === 'succeeded' && job.script === 'restore' && job.command === 'full';

  return (
    <div className="bk">
      {!status.resticVersion && <div className="bk-alert warn"><FontAwesomeIcon icon={faTriangleExclamation} /> {tb('resticMissing')}</div>}

      {/* ---------- Bandeau d'état ---------- */}
      <div className="bk-hero">
        <div className={`bk-hero-icon ${heroKind}`}><FontAwesomeIcon icon={heroIcon} className={running ? 'bk-spin' : undefined} /></div>
        <div className="bk-hero-text">
          <div className="bk-hero-title">{heroTitle}</div>
          <div className="bk-hero-sub">
            {running ? (
              <span>{serverDown ? tb('serverRestarting') : tb('pleaseWait')}</span>
            ) : (
              <>
                {status.targets.length > 0 && <span><FontAwesomeIcon icon={faClockRotateLeft} /> {lastSuccess ? tf.rel(lastSuccess) : tb('never')}</span>}
                {status.schedule.enabled && status.schedule.nextRun && <span><FontAwesomeIcon icon={faPlay} /> {tb('next')} {tf.rel(status.schedule.nextRun)}</span>}
                {failing.length > 0 && <span style={{ color: 'var(--bk-err)' }}>{failing.map((f) => f.name || f.id).join(', ')}</span>}
              </>
            )}
          </div>
        </div>
        {running ? (
          job?.script === 'backup' && <button className="bk-btn" onClick={() => api('post', `/api/backup/jobs/${job.id}/cancel`).catch((e) => say('err', e.message))}>{t('common.cancel')}</button>
        ) : status.targets.length ? (
          <button className="bk-btn primary lg" onClick={() => runBackup()}><FontAwesomeIcon icon={faPlay} /> {tb('backupNow')}</button>
        ) : (
          <button className="bk-btn primary lg" onClick={() => setWizard({})}><FontAwesomeIcon icon={faPlus} /> {tb('addTarget')}</button>
        )}
        {running && (
          <>
            <div className="bk-progress indeterminate"><div /></div>
            {job?.script === 'restore' && job?.command === 'full' && <div className="bk-muted">{tb('fullRestoreRunning')}</div>}
            {job?.logTail && (
              <button className="bk-link" onClick={() => setShowLog(!showLog)}>
                <FontAwesomeIcon icon={showLog ? faChevronDown : faChevronRight} /> {tb('details')}
              </button>
            )}
            {showLog && job?.logTail && <pre className="bk-joblog">{job.logTail.split('\n').slice(-12).join('\n')}</pre>}
          </>
        )}
      </div>

      {toast && (
        <div className={`bk-alert ${toast.kind}`}>
          <FontAwesomeIcon icon={toast.kind === 'ok' ? faCircleCheck : toast.kind === 'err' ? faCircleXmark : faTriangleExclamation} />
          <span>{toast.text}</span>
          {fullRestoreDone && <button className="bk-btn sm" onClick={() => window.location.reload()}>{tb('reload')}</button>}
          <button className="bk-alert-close" onClick={() => setToast(null)}><FontAwesomeIcon icon={faXmark} /></button>
        </div>
      )}

      {/* ---------- Téléchargements en préparation ---------- */}
      {exports.map((j) => {
        const what = j.appId || tb('fullBox');
        const final = j.phase === 'error' || j.phase === 'cancelled';
        const text = j.phase === 'prepare' ? tb('exportPhasePrepare')
          : j.phase === 'encrypt' ? tb('exportPhaseEncrypt', { pct: j.percent ?? 0, done: fmtBytes(j.bytesDone), total: fmtBytes(j.bytesTotal) })
          : j.phase === 'copy' ? tb('exportPhaseCopy')
          : j.phase === 'ready' ? tb('exportPhaseReady')
          : j.phase === 'downloading' ? tb('exportPhaseDownloading', { size: fmtBytes(j.fileSize) })
          : j.phase === 'error' ? tb('exportPhaseError', { error: j.error || '' })
          : tb('exportPhaseCancelled') + (j.error ? ` (${j.error})` : '');
        return (
          <div key={j.id} className={`bk-alert ${j.phase === 'error' ? 'err' : final ? 'warn' : 'info'}`} style={{ display: 'block' }}>
            <div style={{ display: 'flex', alignItems: 'center', gap: 10, flexWrap: 'wrap' }}>
              <FontAwesomeIcon icon={final ? (j.phase === 'error' ? faCircleXmark : faXmark) : j.phase === 'downloading' ? faDownload : faRotate}
                className={!final && j.phase !== 'downloading' ? 'bk-spin' : undefined} />
              <div style={{ flex: 1, minWidth: 200 }}>
                <b>{tb('exportJobTitle', { what })}</b>
                <div style={{ fontSize: 13, opacity: 0.85 }}>{text}</div>
              </div>
              {j.mine && j.phase === 'ready' && j.url && (
                <button className="bk-btn sm" onClick={() => triggerDownload(`${serverUrl}${j.url}`)}><FontAwesomeIcon icon={faDownload} /> {tb('exportDownloadNow')}</button>
              )}
              {!final && j.phase !== 'downloading' && (
                <button className="bk-btn sm" onClick={() => cancelExport(j.id)}>{t('common.cancel')}</button>
              )}
              {final && <button className="bk-alert-close" onClick={() => dismissExport(j.id)}><FontAwesomeIcon icon={faXmark} /></button>}
            </div>
            {!final && (
              <div className="bk-progress" style={{ marginTop: 8 }}>
                <div style={{ width: `${j.phase === 'encrypt' ? (j.percent ?? 0) : j.phase === 'prepare' || j.phase === 'copy' ? 3 : 100}%`, transition: 'width .6s ease' }} />
              </div>
            )}
          </div>
        );
      })}

      {/* ---------- Onglets ---------- */}
      <div className="bk-tabs" role="tablist">
        {([
          ['targets', faHardDrive, status.targets.length],
          ['restore', faArrowRotateLeft, 0],
          ['file', faFileArrowUp, status.imports.length],
          ['settings', faGear, 0],
        ] as [typeof tab, any, number][]).map(([id, icon, count]) => (
          <button key={id} role="tab" className={`bk-tab ${tab === id ? 'active' : ''}`} onClick={() => setTab(id)}>
            <FontAwesomeIcon icon={icon} /> <span className="bk-tab-label">{tb(`tab_${id}`)}</span>
            {count > 0 && <span className="bk-count">{count}</span>}
          </button>
        ))}
      </div>

      {tab === 'targets' && (
        <TargetsTab tb={tb} t={t} tf={tf} api={api} status={status} running={running} say={say} reload={load}
          onAdd={() => setWizard({})} onEdit={(target) => setWizard({ target })} onBackup={runBackup}
          onHistory={(id) => openRestore({ type: 'target', targetId: id })} />
      )}
      {tab === 'restore' && (
        <RestoreTab tb={tb} tf={tf} api={api} status={status} running={running}
          source={restoreSource || (status.targets[0] ? { type: 'target', targetId: status.targets[0].id } : null)}
          onSource={setRestoreSource} onUnlockImport={setUnlockImport}
          onRestore={(snap, source) => setRestoreWiz({ snap, source })}
          onDownload={(targetId, snap) => setDownloadSnap({ targetId, snap })} />
      )}
      {tab === 'file' && (
        <FileTab tb={tb} t={t} tf={tf} api={api} status={status} serverUrl={serverUrl} say={say} reload={load}
          onImported={(importId, password) => openRestore({ type: 'import', importId, password })}
          onExportStarted={exportStarted} />
      )}
      {tab === 'settings' && <SettingsTab tb={tb} t={t} tf={tf} api={api} status={status} say={say} saveConfig={saveConfig} reload={load} />}

      {/* ---------- Fenêtres ---------- */}
      {wizard && (
        <TargetWizard tb={tb} t={t} api={api} initial={wizard.target} onClose={() => setWizard(null)}
          onSave={async (target, secrets) => {
            await saveConfig([...status.targets.filter((x) => x.id !== target.id), target], secrets);
            setWizard(null); say('ok', tb('targetSaved'));
          }} />
      )}
      {restoreWiz && (
        <RestoreWizard tb={tb} t={t} tf={tf} snap={restoreWiz.snap} onClose={() => setRestoreWiz(null)}
          onConfirm={async (mode, appId, newNb) => {
            try {
              const r = await api('post', '/api/backup/restore', { mode, appId, snapshot: restoreWiz.snap.id, source: restoreWiz.source, newNetbirdIdentity: newNb }, { sensitive: true });
              setRestoreWiz(null); startJob(r.id, 'restore', mode); window.scrollTo({ top: 0, behavior: 'smooth' });
            } catch (e: any) { say('err', e.message); setRestoreWiz(null); }
          }} />
      )}
      {downloadSnap && (
        <DownloadModal tb={tb} t={t} tf={tf} api={api} serverUrl={serverUrl} snap={downloadSnap.snap}
          source={{ targetId: downloadSnap.targetId, snapshot: downloadSnap.snap.id }}
          onClose={() => setDownloadSnap(null)} onStarted={() => { setDownloadSnap(null); exportStarted(); }} />
      )}
      {unlockImport && (
        <PasswordModal t={t} title={tb('filePassword')} icon={faLock} onClose={() => setUnlockImport(null)}
          onSubmit={async (pw) => { setRestoreSource({ type: 'import', importId: unlockImport, password: pw }); setUnlockImport(null); }} />
      )}
      {reauth && (
        <PasswordModal t={t} title={tb('reauthTitle')} icon={faShieldHalved} hint={tb('reauthHint')} autoComplete="current-password"
          onClose={() => { reauth.resolve(null); setReauth(null); }}
          onSubmit={async (pw) => {
            // _noAuthRedirect : une erreur ici (mot de passe refuse...) s'affiche dans la
            // fenetre ; elle ne doit ni deconnecter ni etre rejouee par l'intercepteur global
            const r = await axios.post(`${serverUrl}/api/backup/reauth`, { password: pw }, { timeout: 20000, _noAuthRedirect: true } as any)
              .catch((err: any) => { throw new Error(err?.response?.data?.error || tb('reauthError')); });
            reauthRef.current = { token: r.data.reauthToken, exp: Date.now() + r.data.expiresIn * 1000 };
            reauth.resolve(r.data.reauthToken); setReauth(null);
          }} />
      )}
    </div>
  );
};

// ===========================================================================
// Onglet Destinations
// ===========================================================================
const TargetsTab: React.FC<{
  tb: Tr; t: any; tf: TF; api: Api; status: Status; running: boolean; say: Say; reload: () => void;
  onAdd: () => void; onEdit: (t: Target) => void; onBackup: (id: string) => void; onHistory: (id: string) => void;
}> = ({ tb, t, tf, api, status, running, say, reload, onAdd, onEdit, onBackup, onHistory }) => {
  const [menu, setMenu] = React.useState<string | null>(null);
  const [testing, setTesting] = React.useState<string | null>(null);
  const [pubKey, setPubKey] = React.useState<null | { target: Target; key: string }>(null);

  const test = async (tg: Target) => {
    setTesting(tg.id);
    try {
      const r = await api('post', `/api/backup/targets/${tg.id}/test`, {}, { timeout: 200000 });
      say(r.ok ? 'ok' : 'err', `${tg.name || tg.id} : ${r.message}`);
    } catch (e: any) { say('err', e.message); } finally { setTesting(null); }
  };
  const keygen = async (tg: Target) => {
    try { const r = await api('post', `/api/backup/targets/${tg.id}/keygen`, {}); setPubKey({ target: tg, key: r.publicKey }); } catch (e: any) { say('err', e.message); }
  };
  const remove = async (tg: Target) => {
    if (!window.confirm(tb('deleteTargetConfirm', { name: tg.name || tg.id }))) return;
    try { await api('delete', `/api/backup/targets/${tg.id}`, undefined, { sensitive: true }); reload(); } catch (e: any) { say('err', e.message); }
  };

  return (
    <div className="bk-grid">
      {status.targets.map((tg) => {
        const meta = typeMeta(tg.type);
        const st = tg.state || {};
        const failed = st.lastRun && st.lastRun.ok === false;
        const dot = tg.enabled === false ? 'off' : failed || !tg.secrets?.password ? 'err' : st.lastSuccess ? 'ok' : 'warn';
        const label = tg.enabled === false ? tb('disabled') : !tg.secrets?.password ? tb('missingPassword')
          : failed ? tb('lastFailed') : st.lastSuccess ? tf.rel(st.lastSuccess) : tb('neverBacked');
        return (
          <div key={tg.id} className="bk-card">
            <div className="bk-card-head">
              <div className="bk-type-icon" style={{ background: `${meta.color}1f`, color: meta.color }}><FontAwesomeIcon icon={meta.icon} /></div>
              <div style={{ flex: 1, minWidth: 0 }}>
                <div className="bk-card-title">{tg.name || tg.id}</div>
                <div className="bk-card-sub">{tb(`type_${tg.type}`)}{st.lastRun?.totalBytes ? ` · ${fmtBytes(st.lastRun.totalBytes)}` : ''}</div>
              </div>
              <button className="bk-icon-btn" aria-label="menu" onClick={() => setMenu(menu === tg.id ? null : tg.id)}><FontAwesomeIcon icon={faEllipsisVertical} /></button>
            </div>
            <div className="bk-card-foot">
              <span className="bk-status" title={failed ? st.lastRun.error : undefined}><span className={`bk-dot ${dot}`} />{label}</span>
              <div className="bk-actions">
                <button className="bk-icon-btn" title={tb('test')} disabled={testing === tg.id} onClick={() => test(tg)}>
                  <FontAwesomeIcon icon={faRotate} className={testing === tg.id ? 'bk-spin' : undefined} />
                </button>
                <button className="bk-icon-btn" title={tb('tab_restore')} onClick={() => onHistory(tg.id)}><FontAwesomeIcon icon={faClockRotateLeft} /></button>
                <button className="bk-icon-btn" title={tb('backupThis')} disabled={running || !tg.secrets?.password} onClick={() => onBackup(tg.id)}><FontAwesomeIcon icon={faPlay} /></button>
              </div>
            </div>
            {failed && <div className="bk-muted" style={{ color: 'var(--bk-err)', fontSize: 12.5 }}>{st.lastRun.error}</div>}
            {menu === tg.id && (
              <>
                <div className="bk-menu-overlay" onClick={() => setMenu(null)} />
                <div className="bk-menu">
                  <button onClick={() => { setMenu(null); onEdit({ ...tg }); }}><FontAwesomeIcon icon={faPen} /> {t('common.edit')}</button>
                  {tg.type === 'sftp' && <button onClick={() => { setMenu(null); keygen(tg); }}><FontAwesomeIcon icon={faKey} /> {tb('sshKey')}</button>}
                  <button className="danger" onClick={() => { setMenu(null); remove(tg); }}><FontAwesomeIcon icon={faTrash} /> {t('common.delete')}</button>
                </div>
              </>
            )}
          </div>
        );
      })}
      <div className="bk-card add" role="button" tabIndex={0} onClick={onAdd} onKeyDown={(e) => { if (e.key === 'Enter') onAdd(); }}>
        <div className="bk-add-icon"><FontAwesomeIcon icon={faPlus} /></div>
        {tb('addTarget')}
      </div>
      {pubKey && (
        <Modal title={tb('sshKey')} icon={faKey} onClose={() => setPubKey(null)}
          footer={<button className="bk-btn primary" onClick={() => { navigator.clipboard?.writeText(pubKey.key); say('ok', tb('copied')); }}><FontAwesomeIcon icon={faCopy} /> {tb('copy')}</button>}>
          <div className="bk-muted">{tb('sshKeyHint', { user: pubKey.target.user || '', host: pubKey.target.host || '' })}</div>
          <textarea className="bk-input" readOnly rows={4} value={pubKey.key} style={{ fontFamily: 'monospace', fontSize: 12 }} />
        </Modal>
      )}
    </div>
  );
};

// ===========================================================================
// Onglet Restaurer
// ===========================================================================
const RestoreTab: React.FC<{
  tb: Tr; tf: TF; api: Api; status: Status; running: boolean; source: Source | null;
  onSource: (s: Source) => void; onUnlockImport: (id: string) => void;
  onRestore: (s: Snapshot, src: Source) => void; onDownload: (targetId: string, s: Snapshot) => void;
}> = ({ tb, tf, api, status, running, source, onSource, onUnlockImport, onRestore, onDownload }) => {
  const [snaps, setSnaps] = React.useState<Snapshot[] | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [err, setErr] = React.useState<string | null>(null);
  const key = source ? JSON.stringify(source) : '';

  React.useEffect(() => {
    if (!source) return undefined;
    let cancelled = false;
    setSnaps(null); setErr(null); setBusy(true);
    const p = source.type === 'target'
      ? api('get', `/api/backup/targets/${source.targetId}/snapshots`, undefined, { timeout: 600000 })
      : api('post', `/api/backup/imports/${source.importId}/snapshots`, { password: source.password }, { timeout: 300000 });
    p.then((l) => { if (!cancelled) setSnaps(l); })
      .catch((e) => { if (!cancelled) setErr(e.message); })
      .finally(() => { if (!cancelled) setBusy(false); });
    return () => { cancelled = true; };
  }, [key]); // eslint-disable-line react-hooks/exhaustive-deps

  if (!status.targets.length && !status.imports.length) {
    return <div className="bk-list"><div className="bk-empty"><div className="bk-empty-icon"><FontAwesomeIcon icon={faBoxOpen} /></div>{tb('noSource')}</div></div>;
  }

  return (
    <>
      <div className="bk-chips">
        {status.targets.map((tg) => (
          <button key={tg.id} className={`bk-chip ${sameSource(source, { type: 'target', targetId: tg.id }) ? 'active' : ''}`} onClick={() => onSource({ type: 'target', targetId: tg.id })}>
            <FontAwesomeIcon icon={typeMeta(tg.type).icon} /> {tg.name || tg.id}
          </button>
        ))}
        {status.imports.map((im) => (
          <button key={im.id} className={`bk-chip ${sameSource(source, { type: 'import', importId: im.id, password: '' }) ? 'active' : ''}`} onClick={() => onUnlockImport(im.id)}>
            <FontAwesomeIcon icon={faBoxArchive} /> {im.meta?.scope === 'app' ? im.meta.app : tb('fullBox')} · {tf.day(im.meta?.createdAt)}
          </button>
        ))}
      </div>
      <div className="bk-list">
        {!source && <div className="bk-empty">{tb('pickSource')}</div>}
        {busy && <div className="bk-empty"><FontAwesomeIcon icon={faRotate} className="bk-spin" /></div>}
        {err && <div className="bk-row"><div className="bk-alert err" style={{ width: '100%' }}><FontAwesomeIcon icon={faCircleXmark} /> {err}</div></div>}
        {snaps && snaps.length === 0 && <div className="bk-empty"><div className="bk-empty-icon"><FontAwesomeIcon icon={faBoxOpen} /></div>{tb('noSnapshots')}</div>}
        {snaps && source && snaps.map((sn) => (
          <div key={sn.id} className="bk-row">
            <div className="bk-row-date">
              <b>{tf.day(sn.time)} · {tf.hour(sn.time)}</b>
              <small>{tf.rel(sn.time)}</small>
            </div>
            <div className="bk-row-main">
              {sn.apps.map((a) => <span key={a} className="bk-tag">{a}</span>)}
              {sn.version && <span className="bk-tag muted">v{sn.version}</span>}
            </div>
            {source.type === 'target' && (
              <button className="bk-icon-btn" title={tb('download')} onClick={() => onDownload(source.targetId, sn)}><FontAwesomeIcon icon={faDownload} /></button>
            )}
            <button className="bk-btn sm primary" disabled={running} onClick={() => onRestore(sn, source)}>
              <FontAwesomeIcon icon={faArrowRotateLeft} /> {tb('restore')}
            </button>
          </div>
        ))}
      </div>
    </>
  );
};

// ===========================================================================
// Onglet Fichier (télécharger / importer)
// ===========================================================================
const FileTab: React.FC<{
  tb: Tr; t: any; tf: TF; api: Api; status: Status; serverUrl: string; say: Say; reload: () => Promise<void>;
  onImported: (importId: string, password: string) => void;
  onExportStarted: () => void;
}> = ({ tb, t, tf, api, status, serverUrl, say, reload, onImported, onExportStarted }) => {
  // Suppression d'un fichier importe (il reste sinon proposable a la restauration)
  const [delBusy, setDelBusy] = React.useState<string | null>(null);
  const deleteImport = async (im: Status['imports'][number]) => {
    const what = im.meta?.scope === 'app' ? im.meta.app : tb('fullBox');
    if (!window.confirm(tb('importDeleteConfirm', { name: `${what} · ${tf.day(im.meta?.createdAt)}` }))) return;
    setDelBusy(im.id);
    try {
      await api('delete', `/api/backup/imports/${im.id}`, undefined, { sensitive: true });
      say('ok', tb('importDeleted'));
      await reload();
    } catch (e: any) { say('err', e.message); } finally { setDelBusy(null); }
  };
  const [scope, setScope] = React.useState('full');
  const [pw, setPw] = React.useState('');
  const [pw2, setPw2] = React.useState('');
  const [dlBusy, setDlBusy] = React.useState(false);
  const download = async () => {
    if (pw.length < 8) { say('err', tb('pwTooShort')); return; }
    if (pw !== pw2) { say('err', tb('pwMismatch')); return; }
    setDlBusy(true);
    try {
      await api('post', '/api/backup/export', { source: 'live', appId: scope === 'full' ? undefined : scope, password: pw });
      onExportStarted(); setPw(''); setPw2('');
    } catch (e: any) { say('err', e.message); } finally { setDlBusy(false); }
  };

  const [file, setFile] = React.useState<File | null>(null);
  const [over, setOver] = React.useState(false);
  const [ipw, setIpw] = React.useState('');
  const [progress, setProgress] = React.useState<null | { pct: number; phase: 'upload' | 'import' }>(null);
  const cancelRef = React.useRef(false);
  const inputRef = React.useRef<HTMLInputElement>(null);

  const doImport = async () => {
    if (!file) return;
    cancelRef.current = false;
    let uploadId: string | null = null;
    try {
      const init = await api('post', '/api/backup/uploads', { size: file.size, name: file.name }, { sensitive: true });
      uploadId = init.uploadId;
      let offset = 0;
      setProgress({ pct: 0, phase: 'upload' });
      while (offset < file.size) {
        if (cancelRef.current) throw new Error(tb('cancelled'));
        const blob = file.slice(offset, offset + init.chunkSize);
        for (let attempt = 1; ; attempt++) {
          try {
            const r = await axios.put(`${serverUrl}/api/backup/uploads/${uploadId}`, blob, {
              headers: { 'Content-Type': 'application/octet-stream', 'X-Upload-Offset': String(offset) }, timeout: 300000,
            });
            offset = r.data.offset; break;
          } catch (err: any) {
            if (err?.response?.status === 409 && typeof err.response.data?.offset === 'number') { offset = err.response.data.offset; break; }
            if (attempt >= 6 || cancelRef.current) throw new Error(err?.response?.data?.error || tb('uploadFailed'));
            await sleep(2000 * attempt);
          }
        }
        setProgress({ pct: Math.round((offset / file.size) * 100), phase: 'upload' });
      }
      setProgress({ pct: 100, phase: 'import' });
      const res = await api('post', `/api/backup/uploads/${uploadId}/complete`, { password: ipw }, { timeout: 6 * 3600 * 1000 });
      uploadId = null;
      setProgress(null); setFile(null);
      await reload();
      if (res.passwordOk === false) { say('err', tb('importBadPassword')); return; }
      say('ok', tb('importDone'));
      const p = ipw; setIpw('');
      onImported(res.id, p);
    } catch (e: any) {
      say('err', e.message); setProgress(null);
      if (uploadId) axios.delete(`${serverUrl}/api/backup/uploads/${uploadId}`).catch(() => undefined);
    }
  };

  return (
    <div className="bk-tiles">
      <div className="bk-tile">
        <div className="bk-tile-head">
          <div className="bk-type-icon"><FontAwesomeIcon icon={faDownload} /></div>
          <div><div className="bk-tile-title">{tb('downloadTitle')}</div><div className="bk-tile-sub">{tb('downloadSub')}</div></div>
        </div>
        <div className="bk-field">
          <label>{tb('content')}</label>
          <select className="bk-select" value={scope} onChange={(e) => setScope(e.target.value)}>
            <option value="full">{tb('fullBox')}</option>
            {status.apps.map((a) => <option key={a} value={a}>{a}</option>)}
          </select>
        </div>
        <div className="bk-form">
          <div className="bk-field"><label>{tb('filePassword')}</label><input className="bk-input" type="password" autoComplete="new-password" value={pw} onChange={(e) => setPw(e.target.value)} /></div>
          <div className="bk-field"><label>{tb('confirm')}</label><input className="bk-input" type="password" autoComplete="new-password" value={pw2} onChange={(e) => setPw2(e.target.value)} /></div>
        </div>
        <button className="bk-btn primary" disabled={dlBusy || !pw || !pw2} onClick={download}>
          <FontAwesomeIcon icon={dlBusy ? faRotate : faDownload} className={dlBusy ? 'bk-spin' : undefined} /> {tb('download')}
        </button>
      </div>

      <div className="bk-tile">
        <div className="bk-tile-head">
          <div className="bk-type-icon"><FontAwesomeIcon icon={faFileArrowUp} /></div>
          <div><div className="bk-tile-title">{tb('importTitle')}</div><div className="bk-tile-sub">{tb('importSub')}</div></div>
        </div>
        {progress ? (
          <>
            <div className="bk-progress"><div style={{ width: `${progress.pct}%` }} /></div>
            <div className="bk-muted">{progress.phase === 'upload' ? tb('uploading', { pct: progress.pct }) : tb('importing')}</div>
            {progress.phase === 'upload' && <div><button className="bk-btn" onClick={() => { cancelRef.current = true; }}>{t('common.cancel')}</button></div>}
          </>
        ) : (
          <>
            <div className={`bk-drop ${over ? 'over' : ''}`} role="button" tabIndex={0}
              onClick={() => inputRef.current?.click()} onKeyDown={(e) => { if (e.key === 'Enter') inputRef.current?.click(); }}
              onDragOver={(e) => { e.preventDefault(); setOver(true); }} onDragLeave={() => setOver(false)}
              onDrop={(e) => { e.preventDefault(); setOver(false); const f = e.dataTransfer.files?.[0]; if (f) setFile(f); }}>
              <div className="bk-drop-icon"><FontAwesomeIcon icon={faFileArrowUp} /></div>
              {file ? <><b>{file.name}</b><div className="bk-muted">{fmtBytes(file.size)}</div></> : tb('dropHere')}
              <input ref={inputRef} type="file" accept=".ryviebackup" hidden onChange={(e) => { const f = e.target.files?.[0]; if (f) setFile(f); }} />
            </div>
            {file && status.freeBytes !== null && file.size * 2.1 > status.freeBytes && (
              <div className="bk-alert warn"><FontAwesomeIcon icon={faTriangleExclamation} /> {tb('notEnoughSpace')}</div>
            )}
            <div className="bk-field"><label>{tb('filePassword')}</label><input className="bk-input" type="password" value={ipw} onChange={(e) => setIpw(e.target.value)} /></div>
            <button className="bk-btn primary" disabled={!file || !ipw} onClick={doImport}><FontAwesomeIcon icon={faFileArrowUp} /> {tb('importBtn')}</button>
          </>
        )}
      </div>
      {status.imports.length > 0 && (
        <div className="bk-tile" style={{ gridColumn: '1 / -1' }}>
          <div className="bk-tile-head">
            <div className="bk-type-icon"><FontAwesomeIcon icon={faBoxArchive} /></div>
            <div><div className="bk-tile-title">{tb('importsTitle')}</div><div className="bk-tile-sub">{tb('importsSub')}</div></div>
          </div>
          {status.imports.map((im) => (
            <div key={im.id} style={{ display: 'flex', alignItems: 'center', gap: 12, padding: '8px 0', borderTop: '1px solid rgba(0,0,0,0.06)' }}>
              <FontAwesomeIcon icon={faBoxArchive} style={{ opacity: 0.6 }} />
              <div style={{ flex: 1 }}>
                <b>{im.meta?.scope === 'app' ? im.meta.app : tb('fullBox')}</b>
                <div className="bk-muted">{tf.day(im.meta?.createdAt)} · {fmtBytes(im.size)}</div>
              </div>
              <button className="bk-btn danger sm" disabled={delBusy === im.id} onClick={() => deleteImport(im)}>
                <FontAwesomeIcon icon={delBusy === im.id ? faRotate : faTrash} className={delBusy === im.id ? 'bk-spin' : ''} /> {t('common.delete')}
              </button>
            </div>
          ))}
        </div>
      )}
    </div>
  );
};

// ===========================================================================
// Onglet Réglages (automatique, copies de secours, journal)
// ===========================================================================
const SettingsTab: React.FC<{
  tb: Tr; t: any; tf: TF; api: Api; status: Status; say: Say;
  saveConfig: (targets: Target[], secrets?: any, schedule?: any) => Promise<void>; reload: () => void;
}> = ({ tb, t, tf, api, status, say, saveConfig, reload }) => {
  const [sched, setSched] = React.useState({ ...status.schedule });
  const dirty = (['enabled', 'frequency', 'time', 'weekday'] as const).some((k) => sched[k] !== status.schedule[k]);
  const [busy, setBusy] = React.useState(false);
  const [audit, setAudit] = React.useState<any[] | null>(null);
  const [showAudit, setShowAudit] = React.useState(false);

  const save = async () => {
    setBusy(true);
    try { await saveConfig(status.targets, {}, { enabled: sched.enabled, frequency: sched.frequency, time: sched.time, weekday: sched.weekday }); say('ok', tb('saved')); }
    catch (e: any) { say('err', e.message); } finally { setBusy(false); }
  };
  const cleanup = async () => {
    if (!window.confirm(tb('safetyCleanupConfirm'))) return;
    try { await api('post', '/api/backup/safety-copies/cleanup', {}, { sensitive: true, timeout: 900000 }); reload(); say('ok', tb('safetyCleaned')); } catch (e: any) { say('err', e.message); }
  };
  const toggleAudit = async () => {
    const n = !showAudit; setShowAudit(n);
    if (n && !audit) { try { setAudit(await api('get', '/api/backup/audit')); } catch (e: any) { say('err', e.message); } }
  };

  return (
    <div className="bk-tiles" style={{ gridTemplateColumns: '1fr' }}>
      <div className="bk-tile">
        <div className="bk-switch-row">
          <div className="bk-tile-head">
            <div className="bk-type-icon"><FontAwesomeIcon icon={faClockRotateLeft} /></div>
            <div>
              <div className="bk-tile-title">{tb('autoTitle')}</div>
              <div className="bk-tile-sub">{status.schedule.enabled && status.schedule.nextRun ? `${tb('next')} ${tf.rel(status.schedule.nextRun)}` : tb('autoOff')}</div>
            </div>
          </div>
          <label className="switch"><input type="checkbox" checked={!!sched.enabled} onChange={(e) => setSched({ ...sched, enabled: e.target.checked })} /><span className="slider"></span></label>
        </div>
        {sched.enabled && (
          <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap', alignItems: 'center' }}>
            <div className="bk-segment">
              {(['daily', 'weekly'] as const).map((f) => (
                <button key={f} className={sched.frequency === f ? 'active' : ''} onClick={() => setSched({ ...sched, frequency: f })}>{tb(f)}</button>
              ))}
            </div>
            {sched.frequency === 'weekly' && (
              <select className="bk-select" style={{ width: 'auto' }} value={sched.weekday} onChange={(e) => setSched({ ...sched, weekday: e.target.value })}>
                {WEEKDAYS.map((d) => <option key={d} value={d}>{tb(`day_${d}`)}</option>)}
              </select>
            )}
            <input className="bk-input" style={{ width: 'auto' }} type="time" value={sched.time} onChange={(e) => setSched({ ...sched, time: e.target.value })} />
          </div>
        )}
        {sched.enabled && !status.targets.some((x) => x.enabled !== false) && <div className="bk-alert warn"><FontAwesomeIcon icon={faTriangleExclamation} /> {tb('autoNoTarget')}</div>}
        {dirty && <div><button className="bk-btn primary" disabled={busy} onClick={save}>{t('common.save')}</button></div>}
      </div>

      <div className="bk-tile">
        <div className="bk-switch-row">
          <div className="bk-tile-head">
            <div className="bk-type-icon"><FontAwesomeIcon icon={faBoxArchive} /></div>
            <div>
              <div className="bk-tile-title">{tb('safetyTitle')}</div>
              <div className="bk-tile-sub">{status.safetyCopies.length ? tb('safetyCount', { n: status.safetyCopies.length }) : tb('safetyNone')} · {tb('safetyAutoDelete')}</div>
            </div>
          </div>
          {status.safetyCopies.length > 0 && <button className="bk-btn danger sm" onClick={cleanup}><FontAwesomeIcon icon={faTrash} /> {t('common.delete')}</button>}
        </div>
      </div>

      <div className="bk-tile">
        <button className="bk-link" onClick={toggleAudit}><FontAwesomeIcon icon={showAudit ? faChevronDown : faChevronRight} /> {tb('auditTitle')}</button>
        {showAudit && (
          <div style={{ maxHeight: 280, overflow: 'auto' }}>
            {audit && audit.length === 0 && <div className="bk-muted">{tb('auditEmpty')}</div>}
            {(audit || []).map((a, i) => (
              <div key={i} className="bk-muted" style={{ padding: '6px 0', borderBottom: '1px solid var(--bk-border)' }}>
                {tf.day(a.at)} {tf.hour(a.at)} · <b style={{ color: 'var(--bk-text)' }}>{a.user}</b> {tb(`audit_${a.action.replace(/\./g, '_')}`)}
                {a.app ? ` (${a.app})` : ''}{a.target ? ` (${a.target})` : ''}
              </div>
            ))}
          </div>
        )}
      </div>
    </div>
  );
};

// ===========================================================================
// Fenêtres
// ===========================================================================
const Modal: React.FC<{ title: string; icon?: any; onClose: () => void; footer?: React.ReactNode; size?: 'sm'; steps?: [number, number]; children: React.ReactNode }> =
  ({ title, icon, onClose, footer, size, steps, children }) => (
    <div className="bk-overlay bk-modal-root" onMouseDown={(e) => { if (e.target === e.currentTarget) onClose(); }}>
      <div className={`bk-modal ${size || ''}`} role="dialog" aria-modal="true">
        <div className="bk-modal-head">
          {icon && <div className="bk-type-icon"><FontAwesomeIcon icon={icon} /></div>}
          <div className="bk-modal-title">{title}</div>
          <button className="bk-icon-btn" aria-label="close" onClick={onClose}><FontAwesomeIcon icon={faXmark} /></button>
        </div>
        {steps && <div className="bk-steps">{Array.from({ length: steps[1] }).map((_, i) => <span key={i} className={i < steps[0] ? 'done' : ''} />)}</div>}
        <div className="bk-modal-body">{children}</div>
        {footer && <div className="bk-modal-foot">{footer}</div>}
      </div>
    </div>
  );

const PasswordModal: React.FC<{ t: any; title: string; icon: any; hint?: string; autoComplete?: string; onClose: () => void; onSubmit: (pw: string) => Promise<void> }> =
  ({ t, title, icon, hint, autoComplete, onClose, onSubmit }) => {
    const [pw, setPw] = React.useState('');
    const [err, setErr] = React.useState<string | null>(null);
    const [busy, setBusy] = React.useState(false);
    const submit = async (e?: React.FormEvent) => {
      e?.preventDefault();
      if (!pw) return;
      setBusy(true); setErr(null);
      try { await onSubmit(pw); } catch (x: any) { setErr(x.message); setPw(''); } finally { setBusy(false); }
    };
    return (
      <Modal title={title} icon={icon} size="sm" onClose={onClose}
        footer={<><button className="bk-btn ghost" onClick={onClose}>{t('common.cancel')}</button>
          <button className="bk-btn primary" disabled={busy || !pw} onClick={() => submit()}>{t('common.confirm')}</button></>}>
        {hint && <div className="bk-muted">{hint}</div>}
        <form onSubmit={submit}><input className="bk-input" type="password" autoFocus autoComplete={autoComplete || 'off'} value={pw} onChange={(e) => setPw(e.target.value)} /></form>
        {err && <div className="bk-alert err"><FontAwesomeIcon icon={faCircleXmark} /> {err}</div>}
      </Modal>
    );
  };

// --- Assistant d'ajout / modification d'une destination ---
const TargetWizard: React.FC<{ tb: Tr; t: any; api: Api; initial?: Target; onClose: () => void; onSave: (t: Target, secrets: any) => Promise<void> }> =
  ({ tb, t, api, initial, onClose, onSave }) => {
    const isNew = !initial;
    const [step, setStep] = React.useState(isNew ? 1 : 2);
    const [tg, setTg] = React.useState<Target>(initial || { id: `t${Date.now().toString(36).slice(-6)}`, type: 'usb', name: '', enabled: true, retention: { daily: 7, weekly: 4, monthly: 12 } });
    const [env, setEnv] = React.useState<Record<string, string>>({});
    const [rclone, setRclone] = React.useState('');
    const [pw, setPw] = React.useState('');
    const [pw2, setPw2] = React.useState('');
    const [changePw, setChangePw] = React.useState(false);
    const [adv, setAdv] = React.useState(false);
    const [disks, setDisks] = React.useState<any[] | null>(null);
    const [err, setErr] = React.useState<string | null>(null);
    const [busy, setBusy] = React.useState(false);
    const set = (k: string, v: any) => setTg((x) => ({ ...x, [k]: v }));
    const f = FIELDS[tg.type];
    const meta = typeMeta(tg.type);

    React.useEffect(() => {
      if (tg.type === 'usb' && step === 2 && disks === null) api('get', '/api/backup/usb-disks').then(setDisks).catch(() => setDisks([]));
    }, [tg.type, step]); // eslint-disable-line react-hooks/exhaustive-deps

    const validStep2 = () => {
      for (const x of f.main) if (x.required && !(tg as any)[x.key]) { setErr(tb('fieldRequired', { field: tb(`field_${x.key}`) })); return false; }
      if (isNew && (SECRET_FIELDS[tg.type] || []).some((k) => !env[k])) { setErr(tb('credentialsRequired')); return false; }
      return true;
    };
    const finish = async () => {
      setErr(null);
      if (isNew || changePw) {
        if (pw.length < 8) { setErr(tb('pwTooShort')); return; }
        if (pw !== pw2) { setErr(tb('pwMismatch')); return; }
      }
      const s: any = {};
      if (isNew) s.password = pw;
      if (Object.values(env).some(Boolean)) s.env = env;
      if (rclone.trim()) s.rclone = rclone;
      const target: Target = { ...tg, name: tg.name || tb(`type_${tg.type}`), port: tg.port ? Number(tg.port) : undefined };
      setBusy(true);
      try {
        await onSave(target, Object.keys(s).length ? { [tg.id]: s } : {});
        if (!isNew && changePw) await api('post', `/api/backup/targets/${tg.id}/password`, { newPassword: pw }, { sensitive: true, timeout: 300000 });
      } catch (e: any) { setErr(e.message); } finally { setBusy(false); }
    };

    const field = (key: string, required?: boolean) => (
      <div className="bk-field" key={key}>
        <label>{tb(`field_${key}`)}{required ? ' *' : ''}</label>
        {key === 'storageClass' ? (
          <select className="bk-select" value={tg.storageClass || ''} onChange={(e) => set('storageClass', e.target.value)}>
            <option value="">{tb('storageStandard')}</option>
            <option value="GLACIER_IR">Glacier Instant Retrieval</option>
            <option value="GLACIER">{tb('storageCold')} — Glacier</option>
            <option value="DEEP_ARCHIVE">{tb('storageCold')} — Deep Archive</option>
          </select>
        ) : key === 'uuid' ? (
          <select className="bk-select" value={tg.uuid || ''} onChange={(e) => set('uuid', e.target.value)}>
            <option value="">{disks === null ? t('common.loading') : disks.length ? tb('chooseDisk') : tb('noDisk')}</option>
            {(disks || []).map((d) => <option key={d.uuid} value={d.uuid}>{d.label || d.device} — {fmtBytes(d.size)} ({d.fstype})</option>)}
            {tg.uuid && !(disks || []).some((d) => d.uuid === tg.uuid) && <option value={tg.uuid}>{tg.uuid}</option>}
          </select>
        ) : (
          <input className="bk-input" type={key === 'port' ? 'number' : 'text'} value={(tg as any)[key] ?? ''} placeholder={tb(`ph_${key}`)} onChange={(e) => set(key, e.target.value)} />
        )}
      </div>
    );

    const footer = (
      <>
        {isNew && step > 1 && <button className="bk-btn ghost" onClick={() => { setErr(null); setStep(step - 1); }}>{tb('back')}</button>}
        {step === 2 && (isNew
          ? <button className="bk-btn primary" onClick={() => { setErr(null); if (validStep2()) setStep(3); }}>{tb('nextStep')}</button>
          : <button className="bk-btn primary" disabled={busy} onClick={() => { setErr(null); if (validStep2()) finish(); }}>{t('common.save')}</button>)}
        {step === 3 && <button className="bk-btn primary" disabled={busy} onClick={finish}>{busy && <FontAwesomeIcon icon={faRotate} className="bk-spin" />} {tb('create')}</button>}
      </>
    );

    return (
      <Modal title={isNew ? (step === 1 ? tb('chooseType') : tb(`type_${tg.type}`)) : (tg.name || tb(`type_${tg.type}`))}
        icon={step > 1 ? meta.icon : faPlus} onClose={onClose} steps={isNew ? [step, 3] : undefined} footer={step > 1 ? footer : undefined}>
        {step === 1 && (
          <div className="bk-choice-grid">
            {TYPES.map((x) => (
              <button key={x.type} className={`bk-choice ${tg.type === x.type ? 'selected' : ''}`}
                onClick={() => { setTg({ ...tg, type: x.type }); setDisks(null); setEnv({}); setErr(null); setStep(2); }}>
                <div className="bk-type-icon" style={{ background: `${x.color}1f`, color: x.color }}><FontAwesomeIcon icon={x.icon} /></div>
                {tb(`type_${x.type}`)}
                <small>{tb(`typeShort_${x.type}`)}</small>
              </button>
            ))}
          </div>
        )}

        {step === 2 && (
          <>
            <div className="bk-form">
              <div className="bk-field full"><label>{tb('field_name')}</label>
                <input className="bk-input" value={tg.name || ''} placeholder={tb(`type_${tg.type}`)} onChange={(e) => set('name', e.target.value)} /></div>
              {f.main.map((x) => field(x.key, x.required))}
              {(SECRET_FIELDS[tg.type] || []).map((k) => (
                <div className="bk-field" key={k}>
                  <label>{tb(`env_${k}`)}{isNew ? ' *' : ''}</label>
                  <input className="bk-input" type="password" autoComplete="off" placeholder={!isNew ? tb('unchanged') : ''} value={env[k] || ''} onChange={(e) => setEnv({ ...env, [k]: e.target.value })} />
                </div>
              ))}
              {tg.type === 'rclone' && (
                <div className="bk-field full"><label>rclone.conf</label>
                  <textarea className="bk-input" rows={4} style={{ fontFamily: 'monospace' }} value={rclone} onChange={(e) => setRclone(e.target.value)} /></div>
              )}
            </div>
            {(tg.storageClass === 'GLACIER' || tg.storageClass === 'DEEP_ARCHIVE') && <div className="bk-alert warn"><FontAwesomeIcon icon={faTriangleExclamation} /> {tb('coldWarning')}</div>}
            <button className="bk-link" onClick={() => setAdv(!adv)}><FontAwesomeIcon icon={adv ? faChevronDown : faChevronRight} /> {tb('advanced')}</button>
            {adv && (
              <>
                {f.adv.length > 0 && <div className="bk-form">{f.adv.map((k) => field(k))}</div>}
                <div className="bk-field"><label>{tb('retention')}</label>
                  <div style={{ display: 'flex', gap: 14, flexWrap: 'wrap' }}>
                    {['daily', 'weekly', 'monthly'].map((k) => (
                      <label key={k} className="bk-check" style={{ cursor: 'default' }}>
                        <input className="bk-input" style={{ width: 72 }} type="number" min={0} max={999} value={(tg.retention || {})[k] ?? 0}
                          onChange={(e) => set('retention', { ...(tg.retention || {}), [k]: Math.max(0, Number(e.target.value) || 0) })} />
                        <span className="bk-muted">{tb(`ret_${k}`)}</span>
                      </label>
                    ))}
                  </div>
                </div>
                <label className="bk-check"><input type="checkbox" checked={tg.enabled !== false} onChange={(e) => set('enabled', e.target.checked)} /> {tb('enabledTarget')}</label>
                {!isNew && !changePw && <button className="bk-link" onClick={() => setChangePw(true)}><FontAwesomeIcon icon={faKey} /> {tb('changeRepoPassword')}</button>}
                {!isNew && changePw && (
                  <div className="bk-form">
                    <div className="bk-field"><label>{tb('newRepoPassword')}</label><input className="bk-input" type="password" autoComplete="new-password" value={pw} onChange={(e) => setPw(e.target.value)} /></div>
                    <div className="bk-field"><label>{tb('confirm')}</label><input className="bk-input" type="password" autoComplete="new-password" value={pw2} onChange={(e) => setPw2(e.target.value)} /></div>
                  </div>
                )}
              </>
            )}
          </>
        )}

        {step === 3 && (
          <>
            <div style={{ textAlign: 'center', padding: '6px 0' }}>
              <div className="bk-hero-icon run" style={{ margin: '0 auto 10px' }}><FontAwesomeIcon icon={faLock} /></div>
              <div className="bk-tile-title">{tb('repoPassword')}</div>
              <div className="bk-muted" style={{ marginTop: 4 }}>{tb('repoPasswordSub')}</div>
            </div>
            <div className="bk-form">
              <div className="bk-field"><label>{tb('password')}</label><input className="bk-input" type="password" autoFocus autoComplete="new-password" value={pw} onChange={(e) => setPw(e.target.value)} /></div>
              <div className="bk-field"><label>{tb('confirm')}</label><input className="bk-input" type="password" autoComplete="new-password" value={pw2} onChange={(e) => setPw2(e.target.value)} /></div>
            </div>
            <div className="bk-alert warn"><FontAwesomeIcon icon={faTriangleExclamation} /> {tb('repoPasswordWarn')}</div>
          </>
        )}
        {err && <div className="bk-alert err"><FontAwesomeIcon icon={faCircleXmark} /> {err}</div>}
      </Modal>
    );
  };

// --- Assistant de restauration ---
const RestoreWizard: React.FC<{ tb: Tr; t: any; tf: TF; snap: Snapshot; onClose: () => void; onConfirm: (mode: 'full' | 'app', appId: string | undefined, newNb: boolean) => Promise<void> }> =
  ({ tb, t, tf, snap, onClose, onConfirm }) => {
    const [choice, setChoice] = React.useState<string | null>(snap.apps.length === 1 ? snap.apps[0] : null); // id d'app ou '__full__'
    const [typed, setTyped] = React.useState('');
    const [newNb, setNewNb] = React.useState(false);
    const [adv, setAdv] = React.useState(false);
    const [busy, setBusy] = React.useState(false);
    const full = choice === '__full__';
    const word = tb('confirmWord');
    const ok = !!choice && (!full || typed.trim().toUpperCase() === word.toUpperCase());
    return (
      <Modal title={tb('restoreTitle')} icon={faArrowRotateLeft} onClose={onClose}
        footer={<>
          <button className="bk-btn ghost" onClick={onClose}>{t('common.cancel')}</button>
          <button className={`bk-btn ${full ? 'danger' : 'primary'}`} disabled={!ok || busy}
            onClick={async () => { setBusy(true); await onConfirm(full ? 'full' : 'app', full ? undefined : (choice as string), newNb); setBusy(false); }}>
            <FontAwesomeIcon icon={faArrowRotateLeft} /> {tb('restore')}
          </button>
        </>}>
        <div className="bk-muted"><FontAwesomeIcon icon={faClockRotateLeft} /> {tf.day(snap.time)} · {tf.hour(snap.time)} ({tf.rel(snap.time)})</div>
        <div className="bk-choice-grid">
          {snap.apps.map((a) => (
            <button key={a} className={`bk-choice ${choice === a ? 'selected' : ''}`} onClick={() => setChoice(a)}>
              <div className="bk-type-icon"><FontAwesomeIcon icon={faBoxOpen} /></div>{a}<small>{tb('thisAppOnly')}</small>
            </button>
          ))}
          <button className={`bk-choice danger ${full ? 'selected' : ''}`} onClick={() => setChoice('__full__')}>
            <div className="bk-type-icon" style={{ background: 'var(--bk-err-soft)', color: 'var(--bk-err)' }}><FontAwesomeIcon icon={faServer} /></div>
            {tb('fullBox')}<small>{tb('everything')}</small>
          </button>
        </div>
        {choice && !full && <div className="bk-alert info"><FontAwesomeIcon icon={faShieldHalved} /> {tb('appRestoreNote')}</div>}
        {full && (
          <>
            <div className="bk-alert err"><FontAwesomeIcon icon={faTriangleExclamation} /> {tb('fullRestoreNote')}</div>
            <div className="bk-field"><label>{tb('typeToConfirm', { word })}</label>
              <input className="bk-input" value={typed} onChange={(e) => setTyped(e.target.value)} placeholder={word} /></div>
            <button className="bk-link" onClick={() => setAdv(!adv)}><FontAwesomeIcon icon={adv ? faChevronDown : faChevronRight} /> {tb('advanced')}</button>
            {adv && (
              <label className="bk-check"><input type="checkbox" checked={newNb} onChange={(e) => setNewNb(e.target.checked)} />
                <span>{tb('newNetbirdIdentity')}<div className="bk-muted">{tb('newNetbirdIdentityHint')}</div></span></label>
            )}
          </>
        )}
      </Modal>
    );
  };

// --- Téléchargement d'une sauvegarde existante ---
const DownloadModal: React.FC<{ tb: Tr; t: any; tf: TF; api: Api; serverUrl: string; snap: Snapshot; source: { targetId: string; snapshot: string }; onClose: () => void; onStarted: () => void }> =
  ({ tb, t, tf, api, serverUrl, snap, source, onClose, onStarted }) => {
    const [pw, setPw] = React.useState('');
    const [pw2, setPw2] = React.useState('');
    const [err, setErr] = React.useState<string | null>(null);
    const [busy, setBusy] = React.useState(false);
    const go = async () => {
      if (pw.length < 8) { setErr(tb('pwTooShort')); return; }
      if (pw !== pw2) { setErr(tb('pwMismatch')); return; }
      setBusy(true); setErr(null);
      try { await api('post', '/api/backup/export', { source, password: pw }); onStarted(); }
      catch (e: any) { setErr(e.message); } finally { setBusy(false); }
    };
    return (
      <Modal title={tb('downloadTitle')} icon={faDownload} size="sm" onClose={onClose}
        footer={<><button className="bk-btn ghost" onClick={onClose}>{t('common.cancel')}</button>
          <button className="bk-btn primary" disabled={busy || !pw || !pw2} onClick={go}><FontAwesomeIcon icon={faDownload} /> {tb('download')}</button></>}>
        <div className="bk-muted"><FontAwesomeIcon icon={faClockRotateLeft} /> {tf.day(snap.time)} · {tf.hour(snap.time)}</div>
        <div className="bk-field"><label>{tb('filePassword')}</label><input className="bk-input" type="password" autoFocus autoComplete="new-password" value={pw} onChange={(e) => setPw(e.target.value)} /></div>
        <div className="bk-field"><label>{tb('confirm')}</label><input className="bk-input" type="password" autoComplete="new-password" value={pw2} onChange={(e) => setPw2(e.target.value)} /></div>
        <div className="bk-muted">{tb('filePasswordSub')}</div>
        {err && <div className="bk-alert err"><FontAwesomeIcon icon={faCircleXmark} /> {err}</div>}
      </Modal>
    );
  };

export default BackupSettings;
