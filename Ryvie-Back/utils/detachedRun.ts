export {};

const { execFileSync, execSync } = require('child_process');
const os = require('os');

/**
 * Lance une commande longue HORS du service systemd de PM2 (pm2-<user>.service).
 *
 * Pourquoi : le backend tourne dans le cgroup de pm2-<user>.service. Tout ce
 * qu'il lance (même avec nohup/setsid) reste dans ce cgroup. Si le daemon PM2
 * s'arrête (pm2 update, pm2 kill, restart du service...), systemd considère
 * le service arrêté et tue TOUT le cgroup : c'est ainsi qu'une mise à jour de
 * Ryvie s'est tuée elle-même en plein milieu (sans rollback).
 *
 * `systemd-run` crée une unité transitoire séparée : la commande survit à
 * tout redémarrage de PM2. KillMode=process : si la commande laisse des
 * processus derrière elle (ex. un daemon PM2 démarré par `pm2 start`), ils ne
 * sont pas tués à la fin de l'unité. Repli sur setsid/nohup si systemd-run
 * n'est pas utilisable (hors systemd, sudo refusé...).
 *
 * @returns {{ unit: string | null, pid: number | null }}
 */
function runDetached(
  name: string,
  command: string[],
  options: { cwd?: string; env?: Record<string, string | undefined> } = {},
): { unit: string | null; pid: number | null } {
  const user = os.userInfo();
  const unit = `${name}-${Date.now()}`;
  const env: Record<string, string | undefined> = {
    HOME: user.homedir,
    USER: user.username,
    PATH: process.env.PATH,
    PM2_HOME: process.env.PM2_HOME,
    GITHUB_TOKEN: process.env.GITHUB_TOKEN,
    ...options.env,
  };

  try {
    const args = [
      '-n',
      'systemd-run',
      `--unit=${unit}`,
      '--collect',
      '--quiet',
      '--property=KillMode=process',
      `--uid=${user.uid}`,
      `--gid=${user.gid}`,
      ...(options.cwd ? [`--working-directory=${options.cwd}`] : []),
      ...Object.entries(env)
        .filter(([, value]) => value !== undefined && value !== '')
        .map(([key, value]) => `--setenv=${key}=${value}`),
      '--',
      ...command,
    ];
    execFileSync('sudo', args, { stdio: 'ignore', timeout: 15000 });

    let pid: number | null = null;
    try {
      const out = execFileSync('systemctl', ['show', '-p', 'MainPID', '--value', `${unit}.service`], {
        encoding: 'utf8',
        timeout: 5000,
      }).trim();
      pid = parseInt(out, 10) || null;
    } catch (_) {}

    console.log(`[detachedRun] ✅ ${command[0]} lancé hors de PM2 (unité ${unit}, PID ${pid ?? '?'})`);
    return { unit, pid };
  } catch (error: any) {
    console.warn(`[detachedRun] ⚠️ systemd-run indisponible (${error.message}), repli sur setsid/nohup`);
    const quoted = command.map(arg => `'${String(arg).replace(/'/g, `'\\''`)}'`).join(' ');
    const out = execSync(`setsid nohup ${quoted} > /dev/null 2>&1 < /dev/null & echo $!`, {
      cwd: options.cwd,
      encoding: 'utf8',
      env: { ...process.env, ...options.env },
    }).trim();
    return { unit: null, pid: parseInt(out, 10) || null };
  }
}

module.exports = { runDetached };
