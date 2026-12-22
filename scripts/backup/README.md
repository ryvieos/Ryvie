# Sauvegarde et restauration Ryvie

Moteur : **snapshots Btrfs lecture-seule** (copie cohérente, sans arrêter les apps)
+ **restic** (chiffrement, déduplication, incrémental, nombreuses destinations).
Version de restic figée par `scripts/lifecycle/ensure-restic.sh`, appelé par
`prod.sh` / `dev.sh` à chaque mise à jour.

| Script | Rôle |
|---|---|
| `ryvie-backup.sh` | sauvegarder, tester une cible, lister, vérifier, appliquer la rétention |
| `ryvie-restore.sh` | restaurer toute la box, une app, ou extraire un fichier |
| `ryvie-job.sh` | exécute sauvegardes/restaurations en tâche de fond (unité systemd transitoire) |
| `lib/common.sh` | code commun (découverte, staging, manifest, cibles) |

Interface : **Réglages → Sauvegardes** (admins), composant
`Ryvie-Front/src/components/settings/BackupSettings.tsx`, API `Ryvie-Back/routes/system/backup.ts`
→ `services/system/backupService.ts`. Le backend n'appelle que ces scripts (via sudo).

## Ce qui est sauvegardé

`/data/apps`, `/data/config`, `/data/images`, `/data/netbird`, `/data/portainer`,
**avec tous leurs sous-volumes imbriqués** (à n'importe quelle profondeur).
Cela couvre : données et `.env` des apps, LDAP, Keycloak (sa base), Caddy
(config + certificats), secrets du backend, identité NetBird et domaines,
manifests, catalogue, préférences, IA (LiteLLM), état des migrations.

Non sauvegardé (reconstructible) : `/data/docker`, `/data/containerd`,
`/data/logs`, `/data/snapshot`, le code `/opt/Ryvie`, la config système
(recréés par `install.sh`), Redis (sessions : il faudra se reconnecter).

Chaque sauvegarde embarque un **manifest** (`.ryvie-backup/manifest.json`) :
version de Ryvie, uid/gid de l'utilisateur `ryvie`, IP et domaines NetBird,
liste des sous-volumes et de leurs droits, et **les projets docker compose
réellement présents** (fichiers compose utilisés, état, images avec digest,
images construites localement, rattachement à une app).

## Configuration

`/data/config/backup/config.json` (lu par les scripts, écrit par l'interface) :

```json
{
  "version": 1,
  "targets": [
    { "id": "usb", "name": "Disque USB", "type": "usb", "uuid": "1234-ABCD", "subpath": "ryvie-backup" },
    { "id": "pc", "name": "PC du salon", "type": "smb", "host": "192.168.1.20", "share": "Sauvegardes", "username": "jules" },
    { "id": "vps", "name": "Serveur externe", "type": "sftp", "host": "backup.example.org", "port": 22, "user": "ryvie", "path": "/srv/ryvie" },
    { "id": "s3", "name": "Stockage en ligne", "type": "s3", "endpoint": "s3.fr-par.scw.cloud", "bucket": "ma-box", "prefix": "ryvie", "region": "fr-par" },
    { "id": "archive", "name": "Archive froide", "type": "s3", "bucket": "ma-box-archive", "storageClass": "DEEP_ARCHIVE",
      "retention": { "monthly": 24 }, "prune": "never", "enabled": false }
  ]
}
```

### Types de cibles

| type | champs | secrets (`/data/config/backup/secrets/<id>.*`) |
|---|---|---|
| `local` | `path` (dossier déjà monté) | — |
| `usb` | `uuid`, `subpath` (défaut `ryvie-backup`) — monté/démonté automatiquement, NTFS/exFAT/ext4… | — |
| `smb` | `host`, `share`, `subpath`, `username`, `domain`, `smbVersion` (défaut 3.0) | `.env` : `SMB_PASSWORD=` (+ `SMB_USERNAME=`) |
| `sftp` | `host`, `port`, `user`, `path` | `.ssh_key` (créée par `keygen`), `.known_hosts` (auto) |
| `s3` | `endpoint` (défaut AWS), `bucket`, `prefix`, `region`, `storageClass` | `.env` : `AWS_ACCESS_KEY_ID=`, `AWS_SECRET_ACCESS_KEY=` |
| `b2` | `bucket`, `prefix` | `.env` : `B2_ACCOUNT_ID=`, `B2_ACCOUNT_KEY=` |
| `rest` | `url` (restic rest-server) | `.env` : `RESTIC_REST_USERNAME=`, `RESTIC_REST_PASSWORD=` |
| `rclone` | `remote` (ex `gdrive:ryvie`) | `.rclone.conf` |

Toutes les cibles : `<id>.password` (**mot de passe du dépôt**, obligatoire — à
noter aussi hors de la box, sans lui la sauvegarde est illisible).
Fichiers de secrets en `root:root 0600`, dossier `secrets/` en `0700`.

### Options communes

| champ | défaut | rôle |
|---|---|---|
| `enabled` | `true` | inclure dans `run` sans `--target` |
| `retention` | `{"last":3,"daily":7,"weekly":4,"monthly":12}` | aussi `hourly`, `yearly`, `within` (ex `"30d"`) |
| `prune` | `auto` | `auto` (hebdo, jamais en stockage froid), `always`, `never`, ou un nombre de jours |
| `check.everyDays` | `7` | vérification d'intégrité périodique (0 = jamais) |
| `check.readDataSubset` | `2%` | part des données relues à chaque vérification (`none` = métadonnées seules) |
| `excludes` | `[]` | `/apps/x/cache` = chemin relatif à /data ; `*.tmp` = motif restic |
| `compression` | `auto` | `off`, `auto`, `max` |
| `limitUploadKiB` / `limitDownloadKiB` | — | limite de débit |
| `restoreDays` / `restoreTimeout` | `7` / `48h` | stockage froid uniquement |

### Stockage froid (S3 `GLACIER` / `DEEP_ARCHIVE`)
Les données vont en classe froide, les métadonnées restent en standard (lister
les sauvegardes reste instantané). Pas de prune ni de relecture des données
(coûteux). Restaurer prend **de 1 à 48 h** (fonction expérimentale de restic,
activée automatiquement). À utiliser comme **copie d'archive**, pas comme copie
principale. `GLACIER_IR` n'est pas « froid » : il fonctionne comme du standard.

## Commandes

```bash
# Sauvegarde (toutes les cibles actives, un seul jeu de snapshots pour toutes)
sudo scripts/backup/ryvie-backup.sh run [--target ID]... [--json]
sudo scripts/backup/ryvie-backup.sh test --target ID [--json]
sudo scripts/backup/ryvie-backup.sh snapshots --target ID [--all-hosts] [--json]
sudo scripts/backup/ryvie-backup.sh check --target ID [--read-data-subset 10%]
sudo scripts/backup/ryvie-backup.sh forget --target ID [--prune] [--dry-run]
sudo scripts/backup/ryvie-backup.sh keygen --target ID     # sftp : affiche la clé publique à autoriser
sudo scripts/backup/ryvie-backup.sh unlock --target ID

# Restauration
sudo scripts/backup/ryvie-restore.sh list     --target ID
sudo scripts/backup/ryvie-restore.sh manifest --target ID --snapshot 1a2b3c4d
sudo scripts/backup/ryvie-restore.sh full     --target ID [--snapshot ID] [--new-netbird-identity] [--dry-run]
sudo scripts/backup/ryvie-restore.sh app rpictures --target ID --snapshot 1a2b3c4d
sudo scripts/backup/ryvie-restore.sh path apps/rpictures/library/photo.jpg --target ID --to /data/restaure
sudo scripts/backup/ryvie-restore.sh cleanup [--all]

# Box neuve (pas encore de config) : indiquer le dépôt directement
sudo scripts/backup/ryvie-restore.sh full --repo /mnt/usb/ryvie-backup --password-file /root/mdp.txt
sudo scripts/backup/ryvie-restore.sh full --repo sftp:ryvie@backup.example.org:/srv/ryvie \
     --password-file /root/mdp.txt --ssh-key /root/.ssh/id_ed25519
sudo scripts/backup/ryvie-restore.sh full --repo s3:https://s3.fr-par.scw.cloud/ma-box/ryvie \
     --password-file /root/mdp.txt --env-file /root/s3.env
```

Codes de sortie de `run` : `0` OK, `1` erreur générale, `2` au moins une cible en échec.
Avec `--json`, le résultat final est un objet JSON sur stdout (logs sur stderr) ;
l'état par cible est aussi tenu dans `/data/config/backup/state/<id>.json`
(`lastSuccess`, `lastRun`, `lastPrune`, `lastCheck`…). Journal : `/data/logs/backup/`.

## Scénarios de restauration

| Situation | Commande |
|---|---|
| Une app est cassée (mise à jour ratée, données abîmées) | `app <id> --snapshot <avant>` |
| Retrouver un fichier supprimé | `path <chemin> --to <dossier>` |
| Disque mort, même box réinstallée | `install.sh` puis `full --repo …` |
| Nouvelle box, **ancienne éteinte** | `install.sh` puis `full --repo …` (reprend identité réseau et domaines) |
| Nouvelle box, **ancienne toujours allumée** | `full --repo … --new-netbird-identity` (IP et domaines réécrits dans les `.env` et le Caddyfile) |

### Déroulé d'une restauration complète
1. Contrôles : version (refus si la sauvegarde vient d'un Ryvie plus récent), espace disque.
2. **Reconstruction à part** dans `/data/.ryvie-restore/<date>/new` pendant que tout tourne encore,
   chaque sous-volume recréé comme sous-volume.
3. Arrêt des services (PM2, projets compose, NetBird).
4. Échange : l'ancien état est **déplacé intact** dans `/data/.ryvie-restore/<date>/old`, le nouveau prend sa place.
5. Propriétaires réalignés si l'uid de `ryvie` diffère ; identité NetBird appliquée.
6. Relance : LDAP → autres services du cœur → backend (Caddy, Keycloak, resynchro OAuth des apps)
   → **exactement les projets compose enregistrés**, avec les images au même digest quand le registre
   les fournit encore (sinon version actuelle du tag, avec avertissement ; images locales reconstruites).
7. Vérification que les conteneurs attendus tournent.

### Restauration d'une app
Périmètre : dossiers des projets compose de l'app dans `/data/apps`, `config/<id>`,
`config/manifests/<id>`. Seuls les conteneurs de l'app sont arrêtés. Le backend est
redémarré pour réaligner le secret OAuth et les domaines (`syncAllAppsOAuth`).
Les comptes créés depuis la sauvegarde existent toujours mais n'ont pas de données dans l'app.

## Format du dépôt (format 2)
Chemin sauvegardé fixe : `/data/snapshot/backups/stage/` (indispensable à l'incrémental).
Un dossier par sous-volume, nom = chemin relatif à `/data` encodé (`%`→`%25`, `/`→`%2F`),
ex. `apps%2Frpictures`. Tags restic : `ryvie`, `fmt2`, `ryvie-v<version>`, `app:<id>`.
Hôte restic : `ryvie-<12 premiers caractères du machine-id>` (toutes les box s'appellent
`ryvie`) ; plusieurs box peuvent partager un même dépôt, la rétention ne touche que
les sauvegardes de la box courante.

Les sauvegardes de l'ancien script (rsync / btrfs send, « format 1 ») ne sont pas relues.

## Télécharger / importer un fichier `.ryviebackup`

Un fichier `.ryviebackup` est une archive tar contenant `RYVIE-BACKUP.json`
(description non sensible : portée, app, date, version) et `repo/`, un dépôt
restic **chiffré avec le mot de passe choisi pour le fichier**.

```bash
# État actuel, toute la box ou une seule app (mot de passe du fichier sur stdin)
echo "$MDP" | sudo ryvie-backup.sh export --live [--app rpictures] --password-stdin -o box.ryviebackup
# Une sauvegarde existante d'une destination
echo "$MDP" | sudo ryvie-backup.sh export --target usb --snapshot 1a2b3c4d --password-stdin -o box.ryviebackup
# Import (contrôle du contenu : uniquement fichiers/dossiers, pas de lien ni de "..")
echo "$MDP" | sudo ryvie-restore.sh import --file box.ryviebackup --password-stdin --json
echo "$MDP" | sudo ryvie-restore.sh app rpictures --import <id> --password-stdin --yes
```

Un export limité à une app ne peut servir qu'à restaurer cette app. Préparer un
export demande temporairement autant d'espace libre que les données exportées
(dossier `/data/snapshot/backups/export-*`, supprimé à la fin) ; un import, la
taille du fichier (dans `/data/snapshot/backups/imports/<id>`).

Depuis le navigateur : le téléchargement est un flux direct (jeton à usage
unique, 5 min) ; l'envoi se fait par morceaux de 16 Mo avec reprise
(`/data/snapshot/backups/uploads/`, purgé après 48 h).

## Tâches de fond (`ryvie-job.sh`)

Une restauration complète arrête le backend : sauvegardes et restaurations
lancées depuis l'interface tournent donc dans une unité systemd transitoire
`ryvie-job-<id>`, indépendante de PM2. État et journal : `/var/lib/ryvie-backup/jobs/<id>/`
(`status.json`, `log`, `result.out`), relus par le backend après son redémarrage.
Seules `backup run|check|forget` et `restore full|app|cleanup` sont autorisées ; une
restauration ne peut pas être annulée en cours (état incohérent). La planification
(`schedule` dans la config) installe `ryvie-backup.timer`, qui passe aussi par `ryvie-job.sh`.

## Sécurité

- Tout est réservé aux **admins** ; restaurer, télécharger, importer, modifier ou
  supprimer une destination exige en plus de **ressaisir son mot de passe** (vérifié
  par LDAP, jeton de 5 minutes, limité contre les essais répétés).
- Les secrets (mots de passe de dépôt, clés S3/B2, mot de passe SMB, clé SSH) sont en
  `root 0600` et **jamais renvoyés** au navigateur ; ils passent par stdin, jamais en argument.
- La configuration est validée et nettoyée par `config-set` (types, caractères
  autorisés, pas de `..`, pas d'option SSH injectable).
- Journal d'audit : `/data/logs/backup-audit.jsonl` (visible dans l'interface).
