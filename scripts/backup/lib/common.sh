#!/usr/bin/env bash
# =============================================================================
# Ryvie Backup — bibliothèque commune (sourcée par ryvie-backup.sh / ryvie-restore.sh)
# =============================================================================
# Moteur : snapshots Btrfs lecture-seule (cohérence) + restic (chiffrement,
# déduplication, incrémental, multi-destinations).
#
# Disposition dans le dépôt restic (format 2) :
#   $STAGE_DIR/<chemin-encodé>/...        un dossier par sous-volume sauvegardé
#   $STAGE_DIR/.ryvie-backup/manifest.json
# où <chemin-encodé> = chemin relatif à /data, avec '%' -> '%25' et '/' -> '%2F'
# (ex: apps%2Frpictures). Le chemin STAGE_DIR est TOUJOURS le même pour que
# restic retrouve la sauvegarde parente (incrémental).
# =============================================================================

# ---------- Chemins (surchargeables pour les tests uniquement) ----------
DATA_ROOT="${RYVIE_DATA_ROOT:-/data}"
RYVIE_DIR="${RYVIE_DIR:-/opt/Ryvie}"
BACKUP_CONF_DIR="${RYVIE_BACKUP_CONF_DIR:-$DATA_ROOT/config/backup}"
BACKUP_CONF="$BACKUP_CONF_DIR/config.json"
SECRETS_DIR="$BACKUP_CONF_DIR/secrets"
STATE_DIR="$BACKUP_CONF_DIR/state"
STAGE_DIR="${RYVIE_BACKUP_STAGE_DIR:-$DATA_ROOT/snapshot/backups/stage}"
RESTORE_WORK_ROOT="$DATA_ROOT/.ryvie-restore"
MOUNT_BASE="${RYVIE_BACKUP_MOUNT_BASE:-/mnt/ryvie-backup}"
CACHE_DIR="${RYVIE_BACKUP_CACHE_DIR:-/var/cache/ryvie-backup}"
LOG_DIR="${RYVIE_BACKUP_LOG_DIR:-$DATA_ROOT/logs/backup}"
LOCK_FILE="${RYVIE_BACKUP_LOCK_FILE:-/run/lock/ryvie-backup.lock}"
RESTIC_BIN="${RESTIC_BIN:-restic}"
MANIFEST_DIR_NAME=".ryvie-backup"
FORMAT_VERSION=2

# Racines de /data sauvegardées. docker/, containerd/, logs/, snapshot/ sont
# reconstructibles et exclues. Les sous-volumes imbriqués sont découverts.
BACKUP_ROOTS=(apps config images netbird portainer)
REQUIRED_ROOTS=(apps config)

# Classes S3 "froides" : lecture différée (restauration en heures), pas de prune.
COLD_STORAGE_CLASSES="GLACIER DEEP_ARCHIVE"

# ---------- Sortie ----------
JSON_OUT="${JSON_OUT:-0}"
DRY_RUN="${DRY_RUN:-0}"
_C_RED='\033[0;31m'; _C_GREEN='\033[0;32m'; _C_YELLOW='\033[1;33m'; _C_BLUE='\033[0;34m'; _C_NC='\033[0m'
[ -t 2 ] || { _C_RED=''; _C_GREEN=''; _C_YELLOW=''; _C_BLUE=''; _C_NC=''; }
LOG_TAG="${LOG_TAG:-backup}"
LOG_FILE=""

_log_file() { [ -n "$LOG_FILE" ] && printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2" >>"$LOG_FILE" 2>/dev/null || true; }
log()  { echo -e "${_C_GREEN}[$LOG_TAG]${_C_NC} $*" >&2; _log_file INFO "$*"; }
info() { echo -e "${_C_BLUE}[$LOG_TAG]${_C_NC} $*" >&2; _log_file INFO "$*"; }
notice() { echo -e "${_C_YELLOW}[$LOG_TAG] ⚠️  $*${_C_NC}" >&2; _log_file NOTICE "$*"; }   # à lire, mais pas une anomalie
warn() { echo -e "${_C_YELLOW}[$LOG_TAG] ⚠️  $*${_C_NC}" >&2; _log_file WARN "$*"; WARNINGS+=("$*"); }
die()  {
  echo -e "${_C_RED}[$LOG_TAG] ❌ $*${_C_NC}" >&2; _log_file ERROR "$*"
  # JSON uniquement depuis le shell principal (pas depuis une substitution $(...))
  if [ "$JSON_OUT" = 1 ] && [ "$BASH_SUBSHELL" = 0 ]; then jq -nc --arg e "$*" '{ok:false,error:$e}'; fi
  exit 1
}
declare -a WARNINGS=()
run() { if [ "$DRY_RUN" = 1 ]; then echo "  (dry-run) $*" >&2; else "$@"; fi; }

log_init() { # $1 = nom du journal (backup|restore)
  mkdir -p "$LOG_DIR" 2>/dev/null || return 0
  LOG_FILE="$LOG_DIR/$1.log"
  # Rotation simple : on garde ~5 Mo
  if [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE")" -gt 5242880 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
}

# ---------- Pré-requis ----------
require_root() { [ "$(id -u)" -eq 0 ] || die "Ce script doit être lancé en root (sudo)."; }
require_cmds() { local c; for c in "$@"; do command -v "$c" >/dev/null 2>&1 || die "Commande requise introuvable : $c"; done; }
require_btrfs_data() {
  [ "$(stat -f -c %T "$DATA_ROOT" 2>/dev/null)" = "btrfs" ] || die "$DATA_ROOT n'est pas en Btrfs."
}
require_restic() {
  command -v "$RESTIC_BIN" >/dev/null 2>&1 \
    || die "restic introuvable. Lancez : sudo bash $RYVIE_DIR/scripts/lifecycle/ensure-restic.sh"
}

acquire_lock() {
  mkdir -p "$(dirname "$LOCK_FILE")"
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "Une sauvegarde ou une restauration est déjà en cours (verrou $LOCK_FILE)."
}

# ---------- Utilitaires ----------
mangle()   { local s="${1//%/%25}"; printf '%s' "${s//\//%2F}"; }
unmangle() { local s="${1//%2F//}"; printf '%s' "${s//%25/%}"; }
now_iso()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
machine_id() { cat /etc/machine-id 2>/dev/null || hostname; }
# Identifiant d'hôte restic : stable, unique par box (toutes les box s'appellent "ryvie")
restic_host() { printf 'ryvie-%s' "$(machine_id | cut -c1-12)"; }
ryvie_version() { jq -r '.version // "unknown"' "$RYVIE_DIR/package.json" 2>/dev/null || echo unknown; }
ryvie_user() { stat -c %U "$RYVIE_DIR" 2>/dev/null || echo ryvie; }

# Un sous-volume Btrfs a toujours l'inode 256 à sa racine.
is_subvol() { [ -d "$1" ] && [ "$(stat -c %i "$1" 2>/dev/null)" = 256 ] && [ "$(stat -f -c %T "$1" 2>/dev/null)" = btrfs ]; }

valid_id() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]; }

# Comparaison de versions : renvoie 0 si $1 > $2
version_gt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }

# Supprime récursivement un arbre pouvant contenir des sous-volumes (enfants d'abord).
delete_tree() {
  local p="$1"
  [ -e "$p" ] || return 0
  case "$p" in "$RESTORE_WORK_ROOT"/*|"$STAGE_DIR"|"$STAGE_DIR"/*) : ;; *) die "delete_tree refuse : $p" ;; esac
  local subs
  subs=$(list_subvols_under "$p" | LC_ALL=C sort -r)
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    btrfs property set -ts "$s" ro false >/dev/null 2>&1 || true
    btrfs subvolume delete "$s" >/dev/null 2>&1 || true
  done <<<"$subs"
  if is_subvol "$p"; then
    btrfs property set -ts "$p" ro false >/dev/null 2>&1 || true
    btrfs subvolume delete "$p" >/dev/null 2>&1 || rm -rf --one-file-system "$p"
  else
    rm -rf "$p"
  fi
}

# ---------- Découverte des sous-volumes ----------
# Préfixe (relatif à la racine du FS Btrfs) correspondant à $DATA_ROOT.
_fs_prefix() {
  local first
  first=$(btrfs subvolume show "$DATA_ROOT" 2>/dev/null | head -1 | sed 's/^[[:space:]]*//')
  if [ -z "$first" ] || [ "$first" = "/" ] || [ "$first" = "<FS_TREE>" ]; then printf ''
  else printf '%s/' "${first#/}"; fi
}

# Chemins absolus de tous les sous-volumes situés SOUS $1 (strictement), triés.
list_subvols_under() {
  local base="$1" prefix rel abs
  prefix=$(_fs_prefix)
  btrfs subvolume list "$DATA_ROOT" 2>/dev/null | sed 's/.* path //' | while IFS= read -r rel; do
    [ -n "$prefix" ] && { [[ "$rel" == "$prefix"* ]] || continue; rel="${rel#"$prefix"}"; }
    abs="$DATA_ROOT/$rel"
    if [[ "$abs" == "$base"/* ]] && [ -d "$abs" ]; then printf '%s\n' "$abs"; fi
  done | LC_ALL=C sort
  return 0
}

# Remplit DISCOVERED (tableau "chemin_relatif|kind") : racines + sous-volumes imbriqués,
# parents AVANT enfants. kind = subvol | dir
discover_tree() {
  DISCOVERED=()
  local root abs
  for root in "${BACKUP_ROOTS[@]}"; do
    abs="$DATA_ROOT/$root"
    if [ ! -d "$abs" ]; then
      local r; for r in "${REQUIRED_ROOTS[@]}"; do [ "$r" = "$root" ] && die "$abs introuvable (installation incomplète ?)."; done
      continue
    fi
    if is_subvol "$abs"; then DISCOVERED+=("$root|subvol"); else DISCOVERED+=("$root|dir"); fi
    while IFS= read -r abs; do
      [ -n "$abs" ] || continue
      local rel="${abs#"$DATA_ROOT"/}"
      [[ "/$rel/" == */.ryvie-* ]] && continue   # jamais nos dossiers de travail
      DISCOVERED+=("$rel|subvol")
    done < <(list_subvols_under "$DATA_ROOT/$root")
  done
}

# ---------- Staging (snapshots lecture-seule) ----------
stage_destroy() {
  [ -d "$STAGE_DIR" ] || return 0
  local e
  for e in "$STAGE_DIR"/* "$STAGE_DIR"/.[!.]*; do
    [ -e "$e" ] || continue
    if is_subvol "$e"; then
      btrfs property set -ts "$e" ro false >/dev/null 2>&1 || true
      btrfs subvolume delete "$e" >/dev/null 2>&1 || true
    else
      rm -rf "$e"
    fi
  done
}

stage_create() {
  stage_destroy
  mkdir -p "$STAGE_DIR"
  local item rel kind m
  for item in "${DISCOVERED[@]}"; do
    rel="${item%|*}"; kind="${item##*|}"; m=$(mangle "$rel")
    if [ "$kind" = subvol ]; then
      btrfs subvolume snapshot -r "$DATA_ROOT/$rel" "$STAGE_DIR/$m" >/dev/null \
        || die "Snapshot impossible : $DATA_ROOT/$rel"
    else
      # Dossier simple → copie reflink (instantanée, même FS), sans traverser les sous-volumes
      btrfs subvolume create "$STAGE_DIR/$m" >/dev/null
      cp -ax --reflink=auto "$DATA_ROOT/$rel/." "$STAGE_DIR/$m/"
      btrfs property set -ts "$STAGE_DIR/$m" ro true
    fi
  done
  mkdir -p "$STAGE_DIR/$MANIFEST_DIR_NAME"
}

# ---------- Manifest ----------
# Écrit $STAGE_DIR/.ryvie-backup/manifest.json : tout ce qu'il faut pour remettre
# la box à l'identique (sous-volumes, projets compose, images, identité, versions).
manifest_build() {
  local out="$STAGE_DIR/$MANIFEST_DIR_NAME/manifest.json"
  local subvols_json dirs_json projects_json apps_json netbird_json datav_json uid gid user

  # Sous-volumes + métadonnées de leur racine
  subvols_json=$(for item in "${DISCOVERED[@]}"; do
      rel="${item%|*}"; kind="${item##*|}"
      stat -c '%a %u %g' "$DATA_ROOT/$rel" | jq -Rc --arg p "$rel" --arg k "$kind" --arg m "$(mangle "$rel")" \
        'split(" ") | {path:$p, kind:$k, stage:$m, mode:.[0], uid:(.[1]|tonumber), gid:(.[2]|tonumber)}'
    done | jq -sc .)

  # Dossiers de 1er niveau de apps/ et config/ (métadonnées, utiles à la restauration par app)
  dirs_json=$(for r in apps config config/manifests; do
      [ -d "$DATA_ROOT/$r" ] || continue
      find "$DATA_ROOT/$r" -mindepth 1 -maxdepth 1 -type d ! -name '.ryvie-*' -printf "$r/%f %m %U %G\n"
    done | jq -Rc 'split(" ") | {path:.[0], mode:.[1], uid:(.[2]|tonumber), gid:(.[3]|tonumber)}' | jq -sc .)

  apps_json=$(find "$DATA_ROOT/config/manifests" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | LC_ALL=C sort | jq -Rc . | jq -sc .)
  [ -n "$apps_json" ] || apps_json='[]'

  projects_json=$(collect_compose_projects "$apps_json")

  user=$(ryvie_user); uid=$(id -u "$user" 2>/dev/null || echo 1000); gid=$(id -g "$user" 2>/dev/null || echo 1000)
  local nb_ip; nb_ip=$(ip -4 -o addr show wt0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
  netbird_json=$(jq -c --arg ip "$nb_ip" '{ip:$ip, domains:(.domains // {})}' "$DATA_ROOT/config/netbird/netbird-data.json" 2>/dev/null \
    || jq -nc --arg ip "$nb_ip" '{ip:$ip, domains:{}}')
  datav_json=$(jq -c . "$DATA_ROOT/config/data-version.json" 2>/dev/null || echo null)

  jq -n \
    --argjson format "$FORMAT_VERSION" \
    --arg createdAt "$(now_iso)" \
    --arg hostname "$(hostname)" \
    --arg machineId "$(machine_id)" \
    --arg resticHost "$(restic_host)" \
    --arg version "$(ryvie_version)" \
    --arg git "$(git -C "$RYVIE_DIR" describe --tags --always 2>/dev/null || echo unknown)" \
    --argjson dataVersion "$datav_json" \
    --arg storageMode "$(cat "$DATA_ROOT/config/system/storage-mode" 2>/dev/null || echo unknown)" \
    --arg user "$user" --argjson uid "$uid" --argjson gid "$gid" \
    --argjson netbird "$netbird_json" \
    --argjson subvolumes "$subvols_json" \
    --argjson dirs "$dirs_json" \
    --argjson apps "$apps_json" \
    --argjson projects "$projects_json" \
    --arg stageDir "$STAGE_DIR" \
    '{format:$format, createdAt:$createdAt, hostname:$hostname, machineId:$machineId, resticHost:$resticHost,
      ryvie:{version:$version, git:$git, dataVersion:$dataVersion}, storageMode:$storageMode,
      user:{name:$user, uid:$uid, gid:$gid}, netbird:$netbird, stageDir:$stageDir,
      subvolumes:$subvolumes, dirs:$dirs, apps:$apps, projects:$projects}' >"$out"
  MANIFEST_FILE="$out"
}

# Projets docker compose présents (actifs ou arrêtés) + conteneurs + images (digests).
# Rattache chaque projet à une app Ryvie (conteneurs nommés app-<id>[-...]).
collect_compose_projects() {
  local apps_json="$1"
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then echo '[]'; return; fi
  local ids containers images
  ids=$(docker ps -aq --filter label=com.docker.compose.project)
  [ -n "$ids" ] || { echo '[]'; return; }
  # shellcheck disable=SC2086
  containers=$(docker inspect $ids | jq -c '[.[] | {
      name: (.Name | ltrimstr("/")),
      project: .Config.Labels["com.docker.compose.project"],
      service: .Config.Labels["com.docker.compose.service"],
      workingDir: .Config.Labels["com.docker.compose.project.working_dir"],
      configFiles: (.Config.Labels["com.docker.compose.project.config_files"] // ""),
      image: .Config.Image, imageId: .Image, running: .State.Running }]')
  # shellcheck disable=SC2046
  # Une image peut avoir ete supprimee alors qu'un conteneur l'utilise encore :
  # `docker image inspect` sort alors en erreur (mais liste les autres). Avec
  # pipefail, l'ancien `... || echo '{}'` ajoutait un 2e document JSON et
  # l'export / la sauvegarde echouait ("invalid JSON text passed to --argjson").
  images=$( { docker image inspect $(jq -r '.[].imageId' <<<"$containers" | sort -u) 2>/dev/null || true; } \
    | jq -c 'map({key:.Id, value:{repoDigests:(.RepoDigests // []), repoTags:(.RepoTags // [])}}) | from_entries' 2>/dev/null || true)
  jq -e . >/dev/null 2>&1 <<<"$images" || images='{}'
  jq -c --argjson images "$images" --argjson apps "$apps_json" --arg data "$DATA_ROOT" '
    def appid($n): [ $apps[] | . as $a | select(($n == "app-" + $a) or ($n | startswith("app-" + $a + "-"))) ]
                   | sort_by(length) | last;
    group_by(.project) | map(
      (.[0]) as $f | {
        name: $f.project,
        workingDir: $f.workingDir,
        configFiles: ($f.configFiles | split(",") | map(select(length > 0))),
        running: (any(.[]; .running)),
        appId: ([ .[] | appid(.name) ] | map(select(. != null)) | first),
        inData: ($f.workingDir | startswith($data + "/")),
        services: map({service, container:.name, image, imageId, running,
                       repoDigests: ($images[.imageId].repoDigests // []),
                       build: false})
      })' <<<"$containers" | mark_built_services
}

# Marque les services construits localement (section build: du compose) : leur
# image n'existe sur aucun registre (le "digest" local de containerd ne suffit pas).
mark_built_services() {
  local projects; projects=$(cat)
  local i n name wd files built
  n=$(jq length <<<"$projects")
  for ((i = 0; i < n; i++)); do
    name=$(jq -r ".[$i].name" <<<"$projects"); wd=$(jq -r ".[$i].workingDir" <<<"$projects")
    files=(); while IFS= read -r f; do [ -f "$f" ] && files+=(-f "$f"); done < <(jq -r ".[$i].configFiles[]" <<<"$projects")
    [ ${#files[@]} -gt 0 ] || continue
    built=$( { docker compose -p "$name" --project-directory "$wd" "${files[@]}" config --format json 2>/dev/null || true; } \
      | jq -c '[.services | to_entries[] | select(.value.build != null) | .key]' 2>/dev/null || true)
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$built" || built='[]'
    projects=$(jq -c --argjson i "$i" --argjson b "${built:-[]}" \
      '.[$i].services |= map(.build = (.service as $s | $b | index($s) != null))' <<<"$projects")
  done
  printf '%s' "$projects"
}

# ---------- Configuration des cibles ----------
config_targets_ids() { # cibles actives
  [ -f "$BACKUP_CONF" ] || return 0
  jq -r '.targets[]? | select(.enabled != false) | .id' "$BACKUP_CONF"
}

# Charge une cible depuis la config : T_JSON, T_ID, T_TYPE
target_load() {
  local id="$1"
  valid_id "$id" || die "Identifiant de cible invalide : $id"
  [ -f "$BACKUP_CONF" ] || die "Aucune configuration de sauvegarde ($BACKUP_CONF)."
  T_JSON=$(jq -c --arg id "$id" 'first(.targets[]? | select(.id == $id)) // empty' "$BACKUP_CONF")
  [ -n "$T_JSON" ] || die "Cible inconnue : $id"
  T_ID="$id"; T_TYPE=$(tj .type)
  T_PASSWORD_FILE="$SECRETS_DIR/$id.password"
  T_ENV_FILE="$SECRETS_DIR/$id.env"
}
tj() { jq -r "($1) // empty" <<<"$T_JSON"; }

# Cible ad-hoc (restauration sur une box neuve, sans config) : --repo/--password-file/...
target_adhoc() { # $1=repo $2=password_file $3=env_file $4=ssh_key $5=ssh_port
  T_ID="adhoc"; T_TYPE="adhoc"
  T_JSON=$(jq -nc --arg r "$1" '{id:"adhoc", type:"adhoc", repo:$r}')
  T_PASSWORD_FILE="$2"; T_ENV_FILE="$3"; T_SSH_KEY="${4:-}"; T_SSH_PORT="${5:-22}"
}

# Charge un fichier KEY=VALUE sans l'exécuter (pas de 'source').
load_env_file() {
  local f="$1" line k v
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[3]}"
    v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    case "$k" in
      AWS_*|B2_*|AZURE_*|GOOGLE_*|OS_*|ST_*|RESTIC_REST_*|RCLONE_*|SMB_*) export "$k=$v" ;;
      *) warn "Variable ignorée dans $(basename "$f") : $k" ;;
    esac
  done <"$f"
}

# Prépare l'accès au dépôt : montages éventuels, RESTIC_REPOSITORY, options.
# Remplit RESTIC_OPTS (tableau) et T_COLD (1 si stockage froid).
T_MOUNTED=""
target_open() {
  RESTIC_OPTS=(); T_COLD=0; T_MOUNTED=""
  local repo="" mp sub
  [ -n "${T_PASSWORD_FILE:-}" ] && [ -f "$T_PASSWORD_FILE" ] \
    || die "Mot de passe du dépôt introuvable (${T_PASSWORD_FILE:-non fourni})."
  load_env_file "${T_ENV_FILE:-}"

  case "$T_TYPE" in
    local)
      repo=$(tj .path); [ -n "$repo" ] || die "Cible $T_ID : 'path' manquant."
      [ -d "$(dirname "$repo")" ] || die "Cible $T_ID : $(dirname "$repo") introuvable (disque monté ?)."
      ;;
    usb)
      local uuid fstype; uuid=$(tj .uuid); sub=$(tj '.subpath'); sub="${sub:-ryvie-backup}"
      [ -n "$uuid" ] || die "Cible $T_ID : 'uuid' manquant."
      mp=$(findmnt -rno TARGET -S "UUID=$uuid" 2>/dev/null | head -1 || true)
      if [ -z "$mp" ]; then
        [ -e "/dev/disk/by-uuid/$uuid" ] || die "Disque $uuid non branché."
        mp="$MOUNT_BASE/$T_ID"; mkdir -p "$mp"
        fstype=$(blkid -s TYPE -o value "/dev/disk/by-uuid/$uuid" 2>/dev/null || true)
        if [ "$fstype" = ntfs ]; then
          mount -t ntfs3 "UUID=$uuid" "$mp" 2>/dev/null || mount -t ntfs-3g "UUID=$uuid" "$mp" \
            || die "Montage NTFS impossible ($uuid)."
        else
          mount "UUID=$uuid" "$mp" || die "Montage impossible ($uuid, $fstype)."
        fi
        T_MOUNTED="$mp"
      fi
      repo="$mp/$sub"
      ;;
    smb)
      local host share; host=$(tj .host); share=$(tj .share); sub=$(tj .subpath); sub="${sub:-ryvie-backup}"
      [ -n "$host" ] && [ -n "$share" ] || die "Cible $T_ID : 'host' et 'share' requis."
      command -v mount.cifs >/dev/null 2>&1 || die "cifs-utils manquant (lancez ensure-restic.sh)."
      mp="$MOUNT_BASE/$T_ID"; mkdir -p "$mp"
      if ! mountpoint -q "$mp"; then
        local cred; cred=$(mktemp); chmod 600 "$cred"
        printf 'username=%s\npassword=%s\n' "${SMB_USERNAME:-$(tj .username)}" "${SMB_PASSWORD:-}" >"$cred"
        [ -n "$(tj .domain)" ] && printf 'domain=%s\n' "$(tj .domain)" >>"$cred"
        mount -t cifs "//$host/$share" "$mp" \
          -o "credentials=$cred,vers=$(tj .smbVersion | sed 's/^$/3.0/'),uid=0,gid=0,file_mode=0600,dir_mode=0700,iocharset=utf8" \
          || { rm -f "$cred"; die "Montage SMB impossible : //$host/$share"; }
        rm -f "$cred"; T_MOUNTED="$mp"
      fi
      repo="$mp/$sub"
      ;;
    sftp)
      local host user port path key kh
      host=$(tj .host); user=$(tj .user); port=$(tj .port); port="${port:-22}"; path=$(tj .path)
      [ -n "$host" ] && [ -n "$user" ] && [ -n "$path" ] || die "Cible $T_ID : host, user et path requis."
      key="$SECRETS_DIR/$T_ID.ssh_key"; kh="$SECRETS_DIR/$T_ID.known_hosts"
      [ -f "$key" ] || die "Clé SSH absente : lancez 'ryvie-backup.sh keygen --target $T_ID'."
      RESTIC_OPTS+=(-o "sftp.command=ssh -i $key -p $port -o UserKnownHostsFile=$kh -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ServerAliveInterval=60 $user@$host -s sftp")
      repo="sftp:$user@$host:$path"
      ;;
    s3)
      local ep bucket prefix sc
      ep=$(tj .endpoint); ep="${ep:-s3.amazonaws.com}"; bucket=$(tj .bucket); prefix=$(tj .prefix)
      [ -n "$bucket" ] || die "Cible $T_ID : 'bucket' manquant."
      [[ "$ep" == http*://* ]] || ep="https://$ep"
      repo="s3:$ep/$bucket${prefix:+/$prefix}"
      [ -n "$(tj .region)" ] && export AWS_DEFAULT_REGION="$(tj .region)"
      sc=$(tj .storageClass)
      if [ -n "$sc" ]; then
        RESTIC_OPTS+=(-o "s3.storage-class=$sc")
        [[ " $COLD_STORAGE_CLASSES " == *" $sc "* ]] && T_COLD=1
      fi
      ;;
    b2)
      [ -n "$(tj .bucket)" ] || die "Cible $T_ID : 'bucket' manquant."
      repo="b2:$(tj .bucket):$(tj .prefix)"
      ;;
    rest)
      [ -n "$(tj .url)" ] || die "Cible $T_ID : 'url' manquante."
      repo="rest:$(tj .url)"
      ;;
    rclone)
      [ -n "$(tj .remote)" ] || die "Cible $T_ID : 'remote' manquant."
      [ -f "$SECRETS_DIR/$T_ID.rclone.conf" ] && export RCLONE_CONFIG="$SECRETS_DIR/$T_ID.rclone.conf"
      repo="rclone:$(tj .remote)"
      ;;
    adhoc)
      repo=$(tj .repo)
      if [[ "$repo" == sftp:* ]] && [ -n "${T_SSH_KEY:-}" ]; then
        local ub="${repo#sftp:}"; ub="${ub%%:*}"
        RESTIC_OPTS+=(-o "sftp.command=ssh -i $T_SSH_KEY -p ${T_SSH_PORT:-22} -o StrictHostKeyChecking=accept-new -o BatchMode=yes $ub -s sftp")
      fi
      [ "${ADHOC_COLD:-0}" = 1 ] && T_COLD=1
      ;;
    *) die "Type de cible inconnu : $T_TYPE" ;;
  esac

  if [ "$T_COLD" = 1 ]; then
    # Restauration depuis Glacier/Deep Archive : fonctionnalité expérimentale de restic
    export RESTIC_FEATURES="${RESTIC_FEATURES:+$RESTIC_FEATURES,}s3-restore"
    RESTIC_OPTS+=(-o s3.enable-restore=1 -o "s3.restore-days=$(tj '.restoreDays' | sed 's/^$/7/')" -o "s3.restore-timeout=$(tj '.restoreTimeout' | sed 's/^$/48h/')")
  fi

  local lim; lim=$(tj '.limitUploadKiB'); [ -n "$lim" ] && [ "$lim" != 0 ] && RESTIC_OPTS+=(--limit-upload "$lim")
  lim=$(tj '.limitDownloadKiB'); [ -n "$lim" ] && [ "$lim" != 0 ] && RESTIC_OPTS+=(--limit-download "$lim")

  export RESTIC_REPOSITORY="$repo"
  export RESTIC_PASSWORD_FILE="$T_PASSWORD_FILE"
  export RESTIC_CACHE_DIR="$CACHE_DIR"
  mkdir -p "$CACHE_DIR"
}

target_close() {
  if [ -n "${T_MOUNTED:-}" ]; then
    sync
    umount "$T_MOUNTED" 2>/dev/null || umount -l "$T_MOUNTED" 2>/dev/null || true
    rmdir "$T_MOUNTED" 2>/dev/null || true
    T_MOUNTED=""
  fi
}

rq() { "$RESTIC_BIN" "${RESTIC_OPTS[@]}" "$@"; }

# 0 = dépôt OK, 10 = dépôt inexistant, 12 = mauvais mot de passe, autre = inaccessible
repo_status() {
  local rc=0
  rq cat config >/dev/null 2>"$CACHE_DIR/.last-err" || rc=$?
  return "$rc"
}

repo_require() { # dépôt existant obligatoire
  local rc=0; repo_status || rc=$?
  case "$rc" in
    0) ;;
    10) die "Aucun dépôt de sauvegarde à cet emplacement ($RESTIC_REPOSITORY)." ;;
    12) die "Mot de passe du dépôt incorrect." ;;
    *) die "Dépôt inaccessible ($RESTIC_REPOSITORY) : $(tail -3 "$CACHE_DIR/.last-err" 2>/dev/null | tr '\n' ' ')" ;;
  esac
}

# ---------- Snapshots restic ----------
# Résout "latest" ou un id court → id complet du snapshot (tag ryvie).
resolve_snapshot() { # $1 = id|latest  $2 = host (optionnel)
  local want="$1" host="${2:-}" args=(--json --tag ryvie)
  [ -n "$host" ] && args+=(--host "$host")
  local list; list=$(rq snapshots "${args[@]}") || die "Lecture des sauvegardes impossible."
  if [ "$want" = latest ]; then
    jq -r 'sort_by(.time) | last | .id // empty' <<<"$list"
  else
    jq -r --arg w "$want" '[.[] | select(.id == $w or .short_id == $w or (.id | startswith($w)))] | if length == 1 then .[0].id else empty end' <<<"$list"
  fi
}

# Lit le manifest d'un snapshot → $1 (fichier local)
fetch_manifest() { # $1=snap $2=out
  local stage
  for stage in "$STAGE_DIR" "/data/snapshot/backups/stage"; do
    rq dump "$1" "$stage/$MANIFEST_DIR_NAME/manifest.json" >"$2" 2>/dev/null && jq -e '.format' "$2" >/dev/null 2>&1 && return 0
  done
  return 1
}

# ---------- État par cible ----------
state_get() { jq -r "($2) // empty" "$STATE_DIR/$1.json" 2>/dev/null || true; }
state_merge() { # $1=id $2=json à fusionner
  mkdir -p "$STATE_DIR"
  local f="$STATE_DIR/$1.json" cur
  cur=$(cat "$f" 2>/dev/null || echo '{}')
  jq -c --argjson add "$2" '. * $add' <<<"$cur" >"$f.tmp" && mv -f "$f.tmp" "$f"
}
days_since() { # $1 = date ISO ; vide → très grand
  [ -n "$1" ] || { echo 99999; return; }
  echo $(( ( $(date +%s) - $(date -d "$1" +%s 2>/dev/null || echo 0) ) / 86400 ))
}

# ---------- Secrets passés par stdin ----------
# Lit UNE ligne sur stdin et l'écrit dans un fichier root 0600 (jamais en argument
# de commande ni dans un fichier lisible par le backend). Affiche le chemin.
RUNTIME_DIR="${RYVIE_BACKUP_RUNTIME_DIR:-/run/ryvie-backup}"
read_secret_stdin() {
  mkdir -p "$RUNTIME_DIR"; chmod 700 "$RUNTIME_DIR"
  local f; f=$(mktemp "$RUNTIME_DIR/secret.XXXXXX"); chmod 600 "$f"
  local line; IFS= read -r line || true
  [ -n "$line" ] || { rm -f "$f"; die "Mot de passe vide."; }
  printf '%s\n' "$line" >"$f"
  printf '%s' "$f"
}

# ---------- Périmètre d'une app (à partir d'un manifest) ----------
# Chemins relatifs à /data appartenant à l'app : dossiers de ses projets compose
# dans apps/, apps/<id>, config/<id>, config/manifests/<id>.
app_rels() { # $1 = manifest, $2 = app id
  jq -r --arg a "$2" --arg d "$DATA_ROOT/apps/" '
      [ .projects[] | select(.appId == $a) | .workingDir | select(startswith($d))
        | ltrimstr($d) | split("/")[0] | "apps/" + . ]
      + [ (.subvolumes[], .dirs[]) | .path | select(. == "apps/" + $a or . == "config/" + $a or . == "config/manifests/" + $a) ]
      | unique | .[]' "$1"
}

# Chemins du staging à sauvegarder pour couvrir le chemin relatif $2 (manifest $1) :
# son propre emplacement + tous les sous-volumes imbriqués dessous.
stage_paths_for_rel() { # $1 = manifest, $2 = rel, $3 = stage dir
  jq -r --arg r "$2" --arg s "$3" '
      ([.subvolumes[] | . as $e | select($e.path == $r or ($r | startswith($e.path + "/")))] | max_by(.path | length)) as $c
      | if $c == null then empty else
          ($s + "/" + $c.stage + ($r | ltrimstr($c.path))),
          (.subvolumes[] | select(.path | startswith($r + "/")) | $s + "/" + .stage)
        end' "$1"
}

# Mo libres sur /data
data_free_bytes() { df -B1 --output=avail "$DATA_ROOT" | tail -1 | tr -d ' '; }
