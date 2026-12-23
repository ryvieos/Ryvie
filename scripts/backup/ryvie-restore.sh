#!/usr/bin/env bash
# =============================================================================
# Ryvie — Restauration depuis une sauvegarde restic (créée par ryvie-backup.sh)
# =============================================================================
# Commandes :
#   ryvie-restore.sh list      <source> [--json]                 sauvegardes disponibles
#   ryvie-restore.sh manifest  <source> [--snapshot ID]          contenu d'une sauvegarde (JSON)
#   ryvie-restore.sh full      <source> [--snapshot ID] [options] remet TOUTE la box en état
#   ryvie-restore.sh app <id>  <source> [--snapshot ID] [options] remet UNE app (données + config)
#   ryvie-restore.sh path <chemin> <source> --to <dossier>        extrait un fichier/dossier (sans rien écraser)
#   ryvie-restore.sh cleanup   [--all | --older-than JOURS]      supprime les copies de secours
#   ryvie-restore.sh import    --file F.ryviebackup [--password-stdin] [--delete-source]   importe un fichier
#   ryvie-restore.sh imports | import-delete <id>                liste / supprime les imports
#
# <source> :
#   --target ID                         cible configurée dans /data/config/backup/config.json
#   --repo REPO --password-file F       dépôt quelconque (box neuve, disque USB, ...)
#   --import ID --password-stdin        fichier .ryviebackup importé (voir import)
#        [--env-file F] [--ssh-key F] [--ssh-port N] [--cold]
#     REPO = /chemin | sftp:user@host:/chemin | s3:https://endpoint/bucket/prefix | b2:bucket:prefix | rest:URL | rclone:remote:chemin
#
# Options :
#   --snapshot ID|latest      sauvegarde à utiliser (défaut : latest)
#   --host H                  limiter aux sauvegardes d'une box (défaut : toutes)
#   --new-netbird-identity    (full) garder l'identité réseau de CETTE box (l'ancienne tourne encore) ;
#                             l'IP et les domaines sont réécrits dans les .env et le Caddyfile
#   --no-start                ne pas relancer les services à la fin
#   --force                   passer outre les contrôles (version, espace disque)
#   --yes                     pas de confirmation interactive
#   --dry-run                 analyse + plan, sans rien modifier
#   --json                    résultat final en JSON sur stdout
#
# Sécurité : rien n'est écrasé. La nouvelle version est reconstruite à part
# (/data/.ryvie-restore/<date>/new), puis échangée avec l'ancienne, conservée
# intégralement dans /data/.ryvie-restore/<date>/old (cf. commande cleanup).
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
LOG_TAG="restore"
NETBIRD_LIB="${RYVIE_NETBIRD_LIB:-/var/lib/netbird}"
HEALTH_TIMEOUT="${RYVIE_RESTORE_HEALTH_TIMEOUT:-180}"

usage() { sed -n '3,37p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

CMD="${1:-}"; [ -n "$CMD" ] || usage 1; shift || true
APP_ID=""; REL_PATH=""; IMPORT_ID=""
case "$CMD" in
  app)  APP_ID="${1:-}"; [ -n "$APP_ID" ] && [[ "$APP_ID" != --* ]] || die "Usage : ryvie-restore.sh app <id> <source>"; shift ;;
  import-delete) IMPORT_ID="${1:-}"; [ -n "$IMPORT_ID" ] || die "Usage : ryvie-restore.sh import-delete <id>"; shift ;;
  path) REL_PATH="${1:-}"; [ -n "$REL_PATH" ] && [[ "$REL_PATH" != --* ]] || die "Usage : ryvie-restore.sh path <chemin> <source> --to <dossier>"; shift ;;
esac

SRC_TARGET=""; SRC_REPO=""; SRC_PWD=""; SRC_ENV=""; SRC_KEY=""; SRC_PORT=""; ADHOC_COLD=0
SNAP_WANT="latest"; HOST_FILTER=""; NEW_NB=0; NO_START=0; FORCE=0; ASSUME_YES=0; TO_DIR=""; CLEAN_ALL=0; CLEAN_OLDER=""
PASSWORD_STDIN=0; SRC_IMPORT=""; IMPORT_FILE=""; DELETE_SOURCE=0; PWD_FROM_STDIN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target|-t)            shift; SRC_TARGET="${1:?}" ;;
    --repo)                 shift; SRC_REPO="${1:?}" ;;
    --password-file)        shift; SRC_PWD="${1:?}" ;;
    --env-file)             shift; SRC_ENV="${1:?}" ;;
    --ssh-key)              shift; SRC_KEY="${1:?}" ;;
    --ssh-port)             shift; SRC_PORT="${1:?}" ;;
    --cold)                 ADHOC_COLD=1 ;;
    --snapshot|-s)          shift; SNAP_WANT="${1:?}" ;;
    --host)                 shift; HOST_FILTER="${1:?}" ;;
    --new-netbird-identity) NEW_NB=1 ;;
    --no-start)             NO_START=1 ;;
    --force)                FORCE=1 ;;
    --yes|-y)               ASSUME_YES=1 ;;
    --dry-run)              DRY_RUN=1 ;;
    --json)                 JSON_OUT=1 ;;
    --to)                   shift; TO_DIR="${1:?}" ;;
    --all)                  CLEAN_ALL=1 ;;
    --older-than)           shift; CLEAN_OLDER="${1:?}" ;;
    --import)               shift; SRC_IMPORT="${1:?}" ;;
    --password-stdin)       PASSWORD_STDIN=1 ;;
    --file)                 shift; IMPORT_FILE="${1:?}" ;;
    --delete-source)        DELETE_SOURCE=1 ;;
    -h|--help)              usage 0 ;;
    *)                      die "Argument inattendu : $1" ;;
  esac
  shift
done

if [ "$PASSWORD_STDIN" = 1 ]; then
  [ "$(id -u)" -eq 0 ] || die "Ce script doit être lancé en root (sudo)."
  PWD_FROM_STDIN=$(read_secret_stdin); SRC_PWD="$PWD_FROM_STDIN"
  trap 'on_exit' EXIT
fi
if [ -n "$SRC_IMPORT" ]; then
  [[ "$SRC_IMPORT" =~ ^[0-9]{8}-[0-9]{6}-[0-9]{1,6}$ ]] || die "Identifiant d'import invalide."
  SRC_REPO="$DATA_ROOT/snapshot/backups/imports/$SRC_IMPORT/repo"
  [ -d "$SRC_REPO" ] || die "Import introuvable : $SRC_IMPORT"
fi

# ---------------------------------------------------------------------------
# Source + snapshot + manifest
# ---------------------------------------------------------------------------
open_source() {
  require_root; require_restic; require_cmds jq
  if [ -n "$SRC_TARGET" ]; then
    target_load "$SRC_TARGET"
  elif [ -n "$SRC_REPO" ]; then
    [ -n "$SRC_PWD" ] || die "--repo/--import requiert --password-file ou --password-stdin."
    target_adhoc "$SRC_REPO" "$SRC_PWD" "$SRC_ENV" "$SRC_KEY" "$SRC_PORT"
  else
    die "Source manquante : --target ID ou --repo REPO --password-file F."
  fi
  trap 'on_exit' EXIT
  target_open
  repo_require
  TMPD=$(mktemp -d)
}

SWAP_STARTED=0
on_exit() {
  local rc=$?
  target_close
  [ -n "${PWD_FROM_STDIN:-}" ] && rm -f -- "$PWD_FROM_STDIN"
  [ -n "${TMPD:-}" ] && rm -rf "$TMPD"
  # Échec AVANT l'échange : le dossier de travail ne contient que du neuf partiel → on le retire
  if [ "$rc" != 0 ] && [ -n "${WORK:-}" ] && [ "$SWAP_STARTED" = 0 ] && [ -d "$WORK" ]; then
    delete_tree "$WORK" 2>/dev/null || true
    echo -e "[restore] Les données en place n'ont pas été modifiées." >&2
  fi
  return "$rc"
}

load_snapshot() {
  SNAP=$(resolve_snapshot "$SNAP_WANT" "$HOST_FILTER")
  [ -n "$SNAP" ] || die "Sauvegarde introuvable : $SNAP_WANT"
  M="$TMPD/manifest.json"
  fetch_manifest "$SNAP" "$M" || die "Manifest absent du snapshot ${SNAP:0:8} (sauvegarde d'un ancien format ?)."
  [ "$(jq -r .format "$M")" = "$FORMAT_VERSION" ] || die "Format de sauvegarde non supporté : $(jq -r .format "$M")"
  SNAP_STAGE=$(jq -r .stageDir "$M")
}
mf() { jq -r "$1" "$M"; }

# Entrée du manifest (sous-volume ou racine) contenant le chemin relatif $1
containing_entry() {
  jq -r --arg r "$1" '[.subvolumes[].path | . as $p | select($p == $r or ($r | startswith($p + "/")))] | max_by(length) // empty' "$M"
}
entry_kind()  { jq -r --arg p "$1" '(.subvolumes[] | select(.path == $p) | .kind) // empty' "$M"; }
entry_stage() { jq -r --arg p "$1" '(.subvolumes[] | select(.path == $p) | .stage) // empty' "$M"; }
# Chemin, dans le snapshot restic, du contenu de $1 (relatif à /data)
stage_src() {
  local rel="$1" s st; s=$(containing_entry "$rel")
  [ -n "$s" ] || die "« $rel » ne fait pas partie de cette sauvegarde."
  st=$(entry_stage "$s"); [ -n "$st" ] || die "Entrée inconnue : $s"
  printf '%s/%s%s' "$SNAP_STAGE" "$st" "${rel#"$s"}"
}
# Sous-volumes du manifest strictement sous $1
subvols_under() { jq -r --arg r "$1" '.subvolumes[] | select(.path | startswith($r + "/")) | .path' "$M" | LC_ALL=C sort; }
# ... et seulement ceux qui ne sont pas eux-mêmes sous un autre sous-volume sous $1
top_subvols_under() {
  local all; all=$(subvols_under "$1")
  local p q skip
  while IFS= read -r p; do
    [ -n "$p" ] || continue; skip=0
    while IFS= read -r q; do [ -n "$q" ] && [ "$q" != "$p" ] && [[ "$p" == "$q"/* ]] && skip=1; done <<<"$all"
    if [ "$skip" = 0 ]; then printf '%s\n' "$p"; fi
  done <<<"$all"
}

skip_rel() { [ "$NEW_NB" = 1 ] && { [ "$1" = netbird ] || [[ "$1" == netbird/* ]]; }; }

r_restore() { # $1 = chemin dans le snapshot, $2 = dossier cible
  # Garde-fou : jamais tout le staging d'un coup (un $(...) vide ne doit rien restaurer)
  [[ "$1" == "$SNAP_STAGE"/?* && "$1" != */ && "$1" != *"/$MANIFEST_DIR_NAME"* ]] || die "Chemin de restauration invalide : '$1'"
  [ -n "$2" ] || die "Dossier cible vide."
  if [ "$DRY_RUN" = 1 ]; then echo "  (dry-run) restic restore ${SNAP:0:8}:$1 → $2" >&2; return 0; fi
  rq restore "$SNAP:$1" --target "$2" >/dev/null 2>"$TMPD/restore-err" \
    || die "Échec de restauration de $1 : $(tail -3 "$TMPD/restore-err" | tr '\n' ' ')"
}

apply_meta() { # $1 = rel, $2 = chemin réel
  local meta; meta=$(jq -c --arg p "$1" 'first((.subvolumes[], .dirs[]) | select(.path == $p)) // empty' "$M")
  [ -n "$meta" ] || return 0
  chmod "$(jq -r .mode <<<"$meta")" "$2" 2>/dev/null || true
  chown "$(jq -r '"\(.uid):\(.gid)"' <<<"$meta")" "$2" 2>/dev/null || true
}

# Reconstruit dans $2 l'arbre de l'entrée $1 (racine ou sous-volume) avec TOUS
# ses sous-volumes imbriqués recréés comme sous-volumes.
build_entry_tree() {
  local rel="$1" dest="$2" n p
  if [ "$(entry_kind "$rel")" = subvol ]; then btrfs subvolume create "$dest" >/dev/null; else mkdir -p "$dest"; fi
  local st; st=$(entry_stage "$rel"); [ -n "$st" ] || die "Entrée inconnue : $rel"
  r_restore "$SNAP_STAGE/$st" "$dest"
  apply_meta "$rel" "$dest"
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    skip_rel "$n" && continue
    p="$dest/${n#"$rel"/}"
    if [ -d "$p" ]; then rmdir "$p" 2>/dev/null || die "Emplacement de sous-volume non vide : $p"; fi
    mkdir -p "$(dirname "$p")"
    btrfs subvolume create "$p" >/dev/null
    st=$(entry_stage "$n"); [ -n "$st" ] || die "Entrée inconnue : $n"
    r_restore "$SNAP_STAGE/$st" "$p"
    apply_meta "$n" "$p"
  done < <(subvols_under "$rel")
}

# Sous-volume réel (sur la box) contenant le chemin $1
live_containing_subvol() {
  local p="$1"
  while [ "$p" != "/" ] && [ -n "$p" ]; do is_subvol "$p" && { printf '%s' "$p"; return; }; p=$(dirname "$p"); done
  printf '%s' "$DATA_ROOT"
}

# Met de côté le chemin vivant $1 (rel) dans $WORK/old, sans perte :
#  - sous-volume → simple renommage (instantané)
#  - dossier simple → snapshot lecture-seule du sous-volume qui le contient,
#    sous-volumes imbriqués déplacés, puis suppression
set_aside() {
  local rel="$1" live="$DATA_ROOT/$1" m; m=$(mangle "$rel")
  [ -e "$live" ] || return 0
  mkdir -p "$WORK/old"
  if is_subvol "$live" || [ "$(stat -c %d "$(dirname "$live")")" = "$(stat -c %d "$WORK/old")" ]; then
    # sous-volume, ou dossier simple sur le même sous-volume que le dossier de travail : renommage
    mv -T "$live" "$WORK/old/$m"
  else
    local cont; cont=$(live_containing_subvol "$(dirname "$live")")
    local snapn; snapn="$WORK/old/$(mangle "${cont#"$DATA_ROOT"/}").snapshot"
    [ -e "$snapn" ] || btrfs subvolume snapshot -r "$cont" "$snapn" >/dev/null
    local s
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      # seulement les sous-volumes "de premier niveau" sous $live (les autres suivent leur parent)
      local parent; parent=$(dirname "$s"); local nested=0
      while [ "$parent" != "$live" ] && [ "$parent" != "/" ]; do is_subvol "$parent" && nested=1; parent=$(dirname "$parent"); done
      [ "$nested" = 1 ] && continue
      mv -T "$s" "$WORK/old/$(mangle "${s#"$DATA_ROOT"/}")"
    done < <(list_subvols_under "$live")
    rm -rf --one-file-system "$live"
  fi
}

# ---------------------------------------------------------------------------
# Services
# ---------------------------------------------------------------------------
PM2_BIN="$(command -v pm2 2>/dev/null || echo /usr/local/bin/pm2)"
pm2_as() { local u; u=$(ryvie_user); [ -x "$PM2_BIN" ] || return 0; sudo -u "$u" -H "$PM2_BIN" "$@"; }
docker_ok() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

stop_everything() {
  log "Arrêt des services…"
  pm2_as stop all >/dev/null 2>&1 || true
  [ "$NEW_NB" = 1 ] || systemctl stop netbird 2>/dev/null || true
  docker_ok || return 0
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    docker compose -p "$p" down --timeout 30 >/dev/null 2>&1 || warn "Arrêt incomplet du projet $p"
  done < <(docker compose ls -aq 2>/dev/null)
  local rest; rest=$(docker ps -q)
  # shellcheck disable=SC2086
  [ -z "$rest" ] || docker stop $rest >/dev/null 2>&1 || true
}

# Projets (actuels) appartenant à l'app $1
current_app_projects() {
  docker ps -a --format '{{.Names}}\t{{.Label "com.docker.compose.project"}}' 2>/dev/null \
    | awk -F'\t' -v id="$1" '$1 == "app-" id || index($1, "app-" id "-") == 1 { if ($2 != "") print $2 }' | sort -u
}

# Remet en place les images exactes enregistrées (digest) quand c'est possible
pin_images() { # $1 = json du projet
  local svc img iid dig
  while IFS=$'\t' read -r img iid dig; do
    [ -n "$img" ] || continue
    if docker image inspect "$iid" >/dev/null 2>&1; then
      docker tag "$iid" "$img" >/dev/null 2>&1 || true
    elif [ -n "$dig" ]; then
      if docker pull -q "$dig" >/dev/null 2>&1; then docker tag "$dig" "$img" >/dev/null 2>&1 || true
      else warn "Image exacte indisponible ($dig) : la version actuelle de $img sera utilisée."; fi
    fi
  done < <(jq -r '.services[] | select(.build | not) | [.image, .imageId, (.repoDigests[0] // "")] | @tsv' <<<"$1")
}

start_project() { # $1 = json du projet (manifest)
  local name wd files=() f
  name=$(jq -r .name <<<"$1"); wd=$(jq -r .workingDir <<<"$1")
  while IFS= read -r f; do [ -n "$f" ] && files+=(-f "$f"); done < <(jq -r '.configFiles[]' <<<"$1")
  while IFS= read -r f; do
    [ -z "$f" ] || [ -f "$f" ] || { warn "Projet $name : fichier compose absent ($f) — non relancé."; return 0; }
  done < <(jq -r '.configFiles[]' <<<"$1")
  [ ${#files[@]} -gt 0 ] || { warn "Projet $name : aucun fichier compose enregistré — non relancé."; return 0; }
  pin_images "$1"
  log "  ↑ $name"
  if ! docker compose -p "$name" --project-directory "$wd" "${files[@]}" up -d >"$TMPD/up-$name.log" 2>&1; then
    warn "Échec de relance du projet $name (détails dans $LOG_FILE)"
  fi
  cat "$TMPD/up-$name.log" >>"$LOG_FILE" 2>/dev/null || true
}

ensure_networks() {
  docker network inspect ryvie-network >/dev/null 2>&1 || docker network create ryvie-network >/dev/null 2>&1 || true
}

# Attend que les conteneurs attendus tournent ; remplit HEALTH_FAILED
wait_health() { # $1 = filtre jq sur les projets
  HEALTH_FAILED=()
  local expected c deadline=$(( $(date +%s) + HEALTH_TIMEOUT )) missing
  expected=$(jq -r "[.projects[] | select($1) | .services[] | select(.running) | .container] | .[]" "$M")
  [ -n "$expected" ] || return 0
  while :; do
    missing=()
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] || missing+=("$c")
    done <<<"$expected"
    [ ${#missing[@]} -eq 0 ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && { HEALTH_FAILED=("${missing[@]}"); return 0; }
    sleep 5
  done
}

remap_uids() { # chemins...
  local ou og nu ng u
  ou=$(mf .user.uid); og=$(mf .user.gid); u=$(mf .user.name)
  nu=$(id -u "$u" 2>/dev/null || echo "$ou"); ng=$(id -g "$u" 2>/dev/null || echo "$og")
  [ "$ou" = "$nu" ] && [ "$og" = "$ng" ] && return 0
  log "Ajustement des propriétaires : $u $ou:$og → $nu:$ng"
  local p
  for p in "$@"; do
    [ -e "$p" ] || continue
    chown -R -h --from="$ou" "$nu" "$p"
    chown -R -h --from=":$og" ":$ng" "$p"
  done
}

confirm() {
  [ "$ASSUME_YES" = 1 ] || [ "$DRY_RUN" = 1 ] && return 0
  [ -t 0 ] || die "Confirmation requise : relancez avec --yes."
  local a; read -r -p "Confirmer la restauration ? Tapez « oui » : " a
  [ "$a" = oui ] || die "Abandon."
}

new_workdir() {
  WORK="$RESTORE_WORK_ROOT/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$WORK/new" "$WORK/old"
  jq -n --arg snap "$SNAP" --arg cmd "$CMD" --arg app "$APP_ID" --arg at "$(now_iso)" \
    '{snapshot:$snap, command:$cmd, app:$app, startedAt:$at}' >"$WORK/restore.json"
}

print_summary() {
  echo "" >&2
  echo "=====================================================" >&2
  printf ' Sauvegarde   : %s (%s)\n' "${SNAP:0:8}" "$(mf .createdAt)" >&2
  printf ' Box d'"'"'origine : %s — Ryvie %s%s\n' "$(mf .hostname)" "$(mf .ryvie.version)" \
    "$([ "$(mf .machineId)" = "$(machine_id)" ] && echo ' (cette box)' || echo ' (autre machine)')" >&2
  printf ' Apps         : %s\n' "$(mf '.apps | join(", ")')" >&2
  echo "=====================================================" >&2
}

# ---------------------------------------------------------------------------
# list / manifest
# ---------------------------------------------------------------------------
cmd_list() {
  open_source
  local args=(snapshots --json --tag ryvie); [ -n "$HOST_FILTER" ] && args+=(--host "$HOST_FILTER")
  local list; list=$(rq "${args[@]}")
  if [ "$JSON_OUT" = 1 ]; then
    jq -c 'sort_by(.time) | reverse | map({id, short_id, time, host:.hostname,
      version:([.tags[]? | select(startswith("ryvie-v")) | ltrimstr("ryvie-v")] | first),
      apps:[.tags[]? | select(startswith("app:")) | ltrimstr("app:")]})' <<<"$list"
  else
    jq -r 'sort_by(.time) | reverse | .[] | [.short_id, (.time | .[0:19] | sub("T";" ")), .hostname,
      ([.tags[]? | select(startswith("ryvie-v")) | ltrimstr("ryvie-v")] | first // "?"),
      ([.tags[]? | select(startswith("app:")) | ltrimstr("app:")] | join(","))] | @tsv' <<<"$list" \
      | (printf 'ID\tDATE\tHÔTE\tVERSION\tAPPS\n'; cat) | column -t -s $'\t'
  fi
}

cmd_manifest() { open_source; load_snapshot; jq . "$M"; }

# ---------------------------------------------------------------------------
# full : toute la box
# ---------------------------------------------------------------------------
cmd_full() {
  require_btrfs_data; require_cmds btrfs flock
  open_source; acquire_lock; log_init restore; load_snapshot
  print_summary

  # Contrôles
  [ "$(mf '.scope.app // empty')" = "" ] || die "Cette sauvegarde ne contient que l'app « $(mf .scope.app) » : utilisez la restauration d'app."
  local bver lver; bver=$(mf .ryvie.version); lver=$(ryvie_version)
  if version_gt "$bver" "$lver"; then
    [ "$FORCE" = 1 ] && warn "Sauvegarde faite avec Ryvie $bver, plus récent que cette box ($lver)." \
      || die "Cette sauvegarde vient de Ryvie $bver, plus récent que cette box ($lver). Mettez Ryvie à jour d'abord (ou --force)."
  fi
  local need avail
  need=$( { rq stats "$SNAP" --mode restore-size --json 2>/dev/null || true; } | jq -r '.total_size // 0' 2>/dev/null | head -1)
  [[ "$need" =~ ^[0-9]+$ ]] || need=0   # pipefail : jamais "valeur + valeur de secours" sur deux lignes
  avail=$(df -B1 --output=avail "$DATA_ROOT" | tail -1 | tr -d ' ')
  if [ "$need" -gt 0 ] && [ "$avail" -lt $(( need + need / 10 )) ]; then
    [ "$FORCE" = 1 ] && warn "Espace disque probablement insuffisant." \
      || die "Espace insuffisant : $((need / 1073741824)) Go nécessaires, $((avail / 1073741824)) Go libres (ou --force)."
  fi

  mapfile -t ROOTS < <(jq -r '.subvolumes[] | select(.path | contains("/") | not) | .path' "$M")
  local r; local -a roots=()
  for r in "${ROOTS[@]}"; do skip_rel "$r" || roots+=("$r"); done

  local same_machine=0; [ "$(mf .machineId)" = "$(machine_id)" ] && same_machine=1
  notice "Le contenu actuel de $DATA_ROOT/{$(IFS=,; echo "${roots[*]}")} va être REMPLACÉ (l'ancien est conservé)."
  if [ "$NEW_NB" = 1 ]; then
    notice "Identité réseau de CETTE box conservée : IP et domaines seront réécrits."
  elif [ "$same_machine" = 0 ]; then
    notice "L'identité réseau (NetBird) de l'ancienne box est reprise : l'ancienne box doit être ÉTEINTE."
  fi
  if [ "$DRY_RUN" = 1 ]; then
    log "Plan (dry-run) : reconstruire ${roots[*]} → arrêter les services → échanger → relancer $(jq '[.projects[] | select(.running)] | length' "$M") projets."
    jq -r '.projects[] | select(.running) | "   · \(.name)\(if .appId then " (app " + .appId + ")" else "" end) — \(.configFiles | join(", "))"' "$M" >&2
    return 0
  fi
  confirm

  new_workdir
  log "1/5 Reconstruction à part (les services tournent encore)…"
  for r in "${roots[@]}"; do log "  → $r"; build_entry_tree "$r" "$WORK/new/$(mangle "$r")"; done

  log "2/5 Arrêt des services…"
  stop_everything

  SWAP_STARTED=1
  log "3/5 Échange (ancien conservé dans $WORK/old)…"
  for r in "${roots[@]}"; do
    set_aside "$r"
    mv -T "$WORK/new/$(mangle "$r")" "$DATA_ROOT/$r"
  done
  local abs_roots=(); for r in "${roots[@]}"; do abs_roots+=("$DATA_ROOT/$r"); done
  remap_uids "${abs_roots[@]}"

  log "4/5 Identité réseau…"
  if [ "$NEW_NB" = 1 ]; then
    rewrite_network_identity
  else
    if [ "$NETBIRD_LIB" = /var/lib/netbird ] && [ ! -L "$NETBIRD_LIB" ]; then
      rm -rf "$NETBIRD_LIB"; ln -s "$DATA_ROOT/netbird" "$NETBIRD_LIB"
    fi
  fi

  local failed_json='[]'
  if [ "$NO_START" = 1 ]; then
    warn "Services non relancés (--no-start)."
  else
    log "5/5 Relance des services…"
    systemctl start netbird 2>/dev/null || true
    if docker_ok; then
      ensure_networks
      local pj
      # cœur Ryvie dans /data/config (LDAP d'abord), puis le backend, puis les apps
      while IFS= read -r pj; do start_project "$pj"; done < <(jq -c '.projects[] | select(.running and .inData and (.workingDir | test("/config/ldap$")))' "$M")
      while IFS= read -r pj; do start_project "$pj"; done < <(jq -c --arg d "$DATA_ROOT/config/" '.projects[] | select(.running and .inData and (.workingDir | startswith($d)) and (.workingDir | test("/config/ldap$") | not))' "$M")
      pm2_as restart all >/dev/null 2>&1 || warn "Relance PM2 en échec."
      while IFS= read -r pj; do start_project "$pj"; done < <(jq -c --arg d "$DATA_ROOT/config/" '.projects[] | select(.running and .inData and ((.workingDir | startswith($d)) | not))' "$M")
      log "Vérification des conteneurs (jusqu'à ${HEALTH_TIMEOUT}s)…"
      wait_health '.running and .inData'
      [ ${#HEALTH_FAILED[@]} -eq 0 ] || warn "Conteneurs non démarrés : ${HEALTH_FAILED[*]}"
      failed_json=$(printf '%s\n' "${HEALTH_FAILED[@]}" | jq -Rc . | jq -sc 'map(select(length>0))')
    fi
  fi

  jq --arg at "$(now_iso)" '. + {endedAt:$at}' "$WORK/restore.json" >"$WORK/restore.json.tmp" && mv "$WORK/restore.json.tmp" "$WORK/restore.json"
  if [ "$JSON_OUT" = 1 ]; then
    jq -nc --arg snap "$SNAP" --arg work "$WORK" --argjson failed "$failed_json" \
      --argjson warnings "$(printf '%s\n' "${WARNINGS[@]}" | jq -Rc . | jq -sc 'map(select(length>0))')" \
      '{ok:true, snapshot:$snap, safetyCopy:$work, failedContainers:$failed, warnings:$warnings}'
  fi
  bash "$SCRIPT_DIR/ryvie-backup.sh" schedule-apply >/dev/null 2>&1 || warn "Planification des sauvegardes non réappliquée."
  log "✅ Restauration complète terminée."
  log "   Copie de secours de l'ancien état : $WORK/old (supprimez-la avec : ryvie-restore.sh cleanup)"
}

# --new-netbird-identity : réécrit l'ancienne IP / les anciens domaines par ceux de cette box
rewrite_network_identity() {
  local old_ip new_ip cur_nb="$WORK/old/config/netbird/netbird-data.json"
  old_ip=$(mf .netbird.ip); new_ip=$(ip -4 -o addr show wt0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
  # Conserver le fichier d'enregistrement (domaines) de CETTE box
  if [ -f "$cur_nb" ]; then
    mkdir -p "$DATA_ROOT/config/netbird" "$DATA_ROOT/config/frontend-view"
    cp -a "$cur_nb" "$DATA_ROOT/config/netbird/netbird-data.json"
    cp -a "$cur_nb" "$DATA_ROOT/config/frontend-view/netbird-data.json"
  else
    warn "Pas de netbird-data.json sur cette box : domaines non réécrits."
  fi
  local -a pairs=()
  [ -n "$old_ip" ] && [ -n "$new_ip" ] && [ "$old_ip" != "$new_ip" ] && pairs+=("$old_ip|$new_ip")
  if [ -f "$cur_nb" ]; then
    local k od nd
    while IFS=$'\t' read -r k od; do
      nd=$(jq -r --arg k "$k" '.domains[$k] // empty' "$cur_nb")
      [ -n "$od" ] && [ -n "$nd" ] && [ "$od" != "$nd" ] && pairs+=("$od|$nd")
    done < <(mf '.netbird.domains | to_entries[] | [.key, .value] | @tsv')
  fi
  [ ${#pairs[@]} -gt 0 ] || { log "  Aucune IP/domaine à réécrire."; return 0; }
  local files f pr o n changed=0
  files=$( { find "$DATA_ROOT/apps" -maxdepth 4 \( -name '.env' -o -name '*.env' -o -name 'config.js' \) -type f -not -path '*/node_modules/*' 2>/dev/null
             find "$DATA_ROOT/config" -maxdepth 3 \( -name '.env' -o -name '*.env' -o -name 'Caddyfile' \) -type f 2>/dev/null; } | sort -u)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    local hit=0
    for pr in "${pairs[@]}"; do o="${pr%%|*}"; grep -qF "$o" "$f" && hit=1; done
    [ "$hit" = 1 ] || continue
    for pr in "${pairs[@]}"; do
      o="${pr%%|*}"; n="${pr#*|}"
      sed -i "s/$(printf '%s' "$o" | sed 's/[.[\*^$/]/\\&/g')/$(printf '%s' "$n" | sed 's/[&/\]/\\&/g')/g" "$f"
    done
    log "  réécrit : ${f#"$DATA_ROOT"/}"; changed=$((changed + 1))
  done <<<"$files"
  log "  $changed fichier(s) mis à jour (${pairs[*]})."
}

# ---------------------------------------------------------------------------
# app : une seule application
# ---------------------------------------------------------------------------
cmd_app() {
  valid_id "$APP_ID" || die "Identifiant d'app invalide : $APP_ID"
  require_btrfs_data; require_cmds btrfs flock
  open_source; acquire_lock; log_init restore; load_snapshot
  print_summary

  local scope_app; scope_app=$(mf '.scope.app // empty')
  [ -z "$scope_app" ] || [ "$scope_app" = "$APP_ID" ] || die "Cette sauvegarde ne contient que l'app « $scope_app »."
  jq -e --arg a "$APP_ID" '.apps | index($a)' "$M" >/dev/null || die "L'app « $APP_ID » n'est pas dans cette sauvegarde (apps : $(mf '.apps | join(", ")'))."

  # Périmètre : dossiers de travail des projets compose de l'app + sa config + son manifest
  local -a rels=()
  mapfile -t rels < <(jq -r --arg a "$APP_ID" --arg d "$DATA_ROOT/apps/" '
      [ .projects[] | select(.appId == $a) | .workingDir | select(startswith($d))
        | ltrimstr($d) | split("/")[0] | "apps/" + . ]
      + [ (.subvolumes[], .dirs[]) | .path | select(. == "apps/" + $a or . == "config/" + $a or . == "config/manifests/" + $a) ]
      | unique | .[]' "$M")
  [ ${#rels[@]} -gt 0 ] || die "Impossible de déterminer les dossiers de l'app « $APP_ID »."
  local projects; projects=$(jq -c --arg a "$APP_ID" '[.projects[] | select(.appId == $a)]' "$M")

  notice "Les données de l'app $APP_ID vont être remises à l'état du $(mf .createdAt) :"
  printf '   · %s\n' "${rels[@]}" >&2
  notice "Les comptes utilisateurs créés depuis cette date existent toujours mais n'auront pas de données dans l'app."
  if [ "$DRY_RUN" = 1 ]; then
    jq -r '.[] | "   · relance : \(.name) — \(.configFiles | join(", "))"' <<<"$projects" >&2
    return 0
  fi
  confirm
  new_workdir

  log "1/4 Reconstruction à part (l'app tourne encore)…"
  local rel m n
  local -a deferred=()
  for rel in "${rels[@]}"; do
    m=$(mangle "$rel"); log "  → $rel"
    if [ -n "$(entry_kind "$rel")" ]; then
      build_entry_tree "$rel" "$WORK/new/$m"
    else
      mkdir -p "$WORK/new/$m"
      local src; src=$(stage_src "$rel")
      r_restore "$src" "$WORK/new/$m"
      apply_meta "$rel" "$WORK/new/$m"
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        build_entry_tree "$n" "$WORK/new/$(mangle "$n")"; deferred+=("$n")
      done < <(top_subvols_under "$rel")
    fi
  done

  log "2/4 Arrêt de l'app…"
  local p
  if docker_ok; then
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      docker compose -p "$p" down --timeout 30 >/dev/null 2>&1 || warn "Arrêt incomplet de $p"
    done < <( { current_app_projects "$APP_ID"; jq -r '.[].name' <<<"$projects"; } | sort -u)
  fi

  SWAP_STARTED=1
  log "3/4 Échange (ancien conservé dans $WORK/old)…"
  local -a abs=()
  for rel in "${rels[@]}"; do
    m=$(mangle "$rel")
    set_aside "$rel"
    mkdir -p "$(dirname "$DATA_ROOT/$rel")"
    if is_subvol "$WORK/new/$m" || [ "$(stat -c %d "$WORK/new")" = "$(stat -c %d "$(dirname "$DATA_ROOT/$rel")")" ]; then
      mv -T "$WORK/new/$m" "$DATA_ROOT/$rel"
    else
      # dossier simple : copie reflink (instantanée, sans doubler l'espace) dans le sous-volume parent
      cp -a --reflink=auto "$WORK/new/$m" "$DATA_ROOT/$rel"
      rm -rf "$WORK/new/$m"
    fi
    abs+=("$DATA_ROOT/$rel")
  done
  for n in "${deferred[@]}"; do
    [ -d "$DATA_ROOT/$n" ] && { rmdir "$DATA_ROOT/$n" 2>/dev/null || die "Emplacement non vide : $DATA_ROOT/$n"; }
    mv -T "$WORK/new/$(mangle "$n")" "$DATA_ROOT/$n"
  done
  remap_uids "${abs[@]}"

  local failed_json='[]'
  if [ "$NO_START" = 1 ]; then
    warn "App non relancée (--no-start)."
  else
    log "4/4 Relance…"
    if docker_ok; then
      ensure_networks
      local pj; while IFS= read -r pj; do
        jq -e '.running' <<<"$pj" >/dev/null && start_project "$pj"
      done < <(jq -c '.[]' <<<"$projects")
    fi
    # Le backend réaligne au démarrage les secrets OAuth/domaines des apps (syncAllAppsOAuth)
    local be; be=$(pm2_as jlist 2>/dev/null | jq -r '.[].name | select(startswith("ryvie-backend"))' 2>/dev/null || true)
    for p in $be; do pm2_as restart "$p" >/dev/null 2>&1 || true; done
    if docker_ok; then
      wait_health ".appId == \"$APP_ID\" and .running"
      [ ${#HEALTH_FAILED[@]} -eq 0 ] || warn "Conteneurs non démarrés : ${HEALTH_FAILED[*]}"
      failed_json=$(printf '%s\n' "${HEALTH_FAILED[@]}" | jq -Rc . | jq -sc 'map(select(length>0))')
    fi
  fi
  if [ "$JSON_OUT" = 1 ]; then
    jq -nc --arg snap "$SNAP" --arg app "$APP_ID" --arg work "$WORK" --argjson failed "$failed_json" \
      --argjson warnings "$(printf '%s\n' "${WARNINGS[@]}" | jq -Rc . | jq -sc 'map(select(length>0))')" \
      '{ok:true, snapshot:$snap, app:$app, safetyCopy:$work, failedContainers:$failed, warnings:$warnings}'
  fi
  log "✅ App $APP_ID restaurée. Ancien état conservé : $WORK/old"
}

# ---------------------------------------------------------------------------
# path : extraire un fichier/dossier vers un autre emplacement
# ---------------------------------------------------------------------------
cmd_path() {
  [ -n "$TO_DIR" ] || die "--to <dossier> est requis."
  local rel="${REL_PATH#/}"; rel="${rel#data/}"; rel="${rel%/}"
  [[ "$rel" != *..* ]] && [ -n "$rel" ] || die "Chemin invalide."
  local to; to=$(realpath -m "$TO_DIR")
  local r
  for r in "${BACKUP_ROOTS[@]}"; do
    if { [ "$to" = "$DATA_ROOT/$r" ] || [[ "$to" == "$DATA_ROOT/$r"/* ]]; } && [ "$FORCE" != 1 ]; then
      die "Refus d'extraire à l'intérieur de $DATA_ROOT/$r (données vivantes) : choisissez un autre dossier, ou --force."
    fi
  done
  open_source; log_init restore; load_snapshot
  local name dest; name=$(basename "$rel"); dest="$to/$name"
  [ -e "$dest" ] && [ "$FORCE" != 1 ] && die "$dest existe déjà (ou --force)."
  mkdir -p "$to"
  if [ -n "$(entry_kind "$rel")" ]; then
    # racine ou sous-volume entier
    local st; st=$(entry_stage "$rel"); mkdir -p "$dest"
    r_restore "$SNAP_STAGE/$st" "$dest"
  else
    # fichier ou dossier : on restaure le dossier parent en ne gardant que l'élément visé
    local src parent; src=$(stage_src "$rel"); parent=$(dirname "$src")
    if [ "$DRY_RUN" = 1 ]; then echo "  (dry-run) restic restore ${SNAP:0:8}:$parent --include /$name → $to" >&2
    else
      [[ "$parent" == "$SNAP_STAGE"/?* ]] || die "Chemin invalide."
      rq restore "$SNAP:$parent" --include "/$name" --target "$to" >/dev/null 2>"$TMPD/restore-err" \
        || die "Échec d'extraction : $(tail -3 "$TMPD/restore-err" | tr '\n' ' ')"
      [ -e "$dest" ] || die "« $rel » est introuvable dans cette sauvegarde."
    fi
  fi
  [ "$JSON_OUT" = 1 ] && jq -nc --arg d "$dest" --arg s "$SNAP" '{ok:true, snapshot:$s, path:$d}'
  log "✅ Extrait dans $dest"
}

# ---------------------------------------------------------------------------
# cleanup : copies de secours des restaurations précédentes
# ---------------------------------------------------------------------------
cmd_cleanup() {
  require_root
  [ -d "$RESTORE_WORK_ROOT" ] || { log "Aucune copie de secours."; return 0; }
  local d list=()
  for d in "$RESTORE_WORK_ROOT"/*/; do [ -d "$d" ] && list+=("${d%/}"); done
  [ ${#list[@]} -gt 0 ] || { log "Aucune copie de secours."; return 0; }
  # --older-than JOURS : seulement les copies plus anciennes (nettoyage automatique).
  # L'age vient du nom du dossier (AAAAMMJJ-HHMMSS), sinon de sa date de modification.
  if [ -n "$CLEAN_OLDER" ]; then
    [[ "$CLEAN_OLDER" =~ ^[0-9]+$ ]] || die "--older-than attend un nombre de jours."
    local limit name ts old=()
    limit=$(( $(date +%s) - CLEAN_OLDER * 86400 ))
    for d in "${list[@]}"; do
      name=$(basename "$d")
      if [[ "$name" =~ ^([0-9]{8})-([0-9]{2})([0-9]{2})([0-9]{2}) ]]; then
        ts=$(date -d "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}:${BASH_REMATCH[3]}:${BASH_REMATCH[4]}" +%s 2>/dev/null || echo 0)
      else
        ts=$(stat -c %Y "$d" 2>/dev/null || echo 0)
      fi
      [ "$ts" -gt 0 ] && [ "$ts" -lt "$limit" ] && old+=("$d")
    done
    if [ ${#old[@]} -eq 0 ]; then
      log "Aucune copie de secours de plus de $CLEAN_OLDER jours."
      [ "$JSON_OUT" = 1 ] && jq -nc '{ok:true, deleted:0}'
      return 0
    fi
    list=("${old[@]}"); CLEAN_ALL=1
  fi
  if [ "$CLEAN_ALL" != 1 ]; then
    log "Copies de secours présentes (supprimez-les avec --all) :"
    for d in "${list[@]}"; do printf '   · %s  %s\n' "$(basename "$d")" "$(jq -r '"\(.command) \(.app) snapshot " + (.snapshot[0:8])' "$d/restore.json" 2>/dev/null)" >&2; done
    return 0
  fi
  acquire_lock
  for d in "${list[@]}"; do log "  suppression de $(basename "$d")"; delete_tree "$d"; done
  rmdir "$RESTORE_WORK_ROOT" 2>/dev/null || true
  log "✅ Copies de secours supprimées."
  [ -n "$CLEAN_OLDER" ] && [ "$JSON_OUT" = 1 ] && jq -nc --argjson n "${#list[@]}" '{ok:true, deleted:$n}'
  return 0
}


# ---------------------------------------------------------------------------
# Imports de fichiers .ryviebackup (envoyés depuis le navigateur ou copiés à la main)
# ---------------------------------------------------------------------------
IMPORTS_DIR="$DATA_ROOT/snapshot/backups/imports"
UPLOADS_DIR="$DATA_ROOT/snapshot/backups/uploads"
valid_import_id() { [[ "$1" =~ ^[0-9]{8}-[0-9]{6}-[0-9]{1,6}$ ]]; }

# Vérifie qu'une archive ne contient QUE RYVIE-BACKUP.json et repo/... (fichiers/dossiers simples)
check_archive() {
  local f="$1" names types n
  names=$(tar -tf "$f" 2>/dev/null) || die "Fichier illisible : ce n'est pas une sauvegarde Ryvie."
  types=$(tar -tvf "$f" 2>/dev/null | cut -c1)
  n=$(printf '%s\n' "$names" | grep -c . || true)
  [ "$n" -gt 1 ] || die "Archive vide."
  printf '%s\n' "$names" | grep -qx 'RYVIE-BACKUP.json' || die "Ce fichier n'est pas une sauvegarde Ryvie (RYVIE-BACKUP.json absent)."
  printf '%s\n' "$names" | grep -qx 'repo/config' || die "Sauvegarde incomplète (dépôt absent)."
  if printf '%s\n' "$names" | grep -vqE '^(RYVIE-BACKUP\.json|repo/?|repo/[A-Za-z0-9._/-]+)$'; then die "Contenu inattendu dans l'archive : refusée."; fi
  if printf '%s\n' "$names" | grep -qE '(^|/)\.\.(/|$)'; then die "Chemin dangereux dans l'archive : refusée."; fi
  if printf '%s\n' "$types" | grep -vqE '^[-d]$'; then die "L'archive contient des liens ou fichiers spéciaux : refusée."; fi
}

cmd_import() {
  require_root; require_cmds tar jq
  [ -n "$IMPORT_FILE" ] && [ -f "$IMPORT_FILE" ] || die "--file <fichier.ryviebackup> requis."
  check_archive "$IMPORT_FILE"
  local size; size=$(stat -c %s "$IMPORT_FILE")
  [ "$(data_free_bytes)" -gt $(( size + size / 20 )) ] || die "Espace insuffisant pour importer ce fichier ($((size / 1048576)) Mo)."
  local id dest
  id="$(date +%Y%m%d-%H%M%S)-$((RANDOM % 1000000))"; dest="$IMPORTS_DIR/$id"
  mkdir -p "$dest"; chmod 700 "$IMPORTS_DIR" "$dest"
  tar -xf "$IMPORT_FILE" -C "$dest" --no-same-owner --no-same-permissions || { rm -rf -- "${dest:?}"; die "Extraction impossible."; }
  chmod -R go-rwx "$dest"
  local meta; meta=$(jq -c 'select(.format == "ryviebackup")' "$dest/RYVIE-BACKUP.json" 2>/dev/null || true)
  [ -n "$meta" ] || { rm -rf -- "${dest:?}"; die "Description de sauvegarde invalide."; }
  [ "$DELETE_SOURCE" = 1 ] && rm -f -- "$IMPORT_FILE"
  local pw_ok=null snaps='[]'
  if [ -n "$SRC_PWD" ]; then
    T_PASSWORD_FILE="$SRC_PWD"; T_TYPE=adhoc; T_ID=adhoc
    T_JSON=$(jq -nc --arg r "$dest/repo" '{type:"adhoc", repo:$r}')
    target_open
    local st=0; repo_status || st=$?
    if [ "$st" = 0 ]; then
      pw_ok=true
      snaps=$(rq snapshots --json --tag ryvie | jq -c 'sort_by(.time) | reverse | map({id, short_id, time, host:.hostname,
        version:([.tags[]? | select(startswith("ryvie-v")) | ltrimstr("ryvie-v")] | first),
        apps:[.tags[]? | select(startswith("app:")) | ltrimstr("app:")]})')
    elif [ "$st" = 12 ]; then pw_ok=false
    else rm -rf -- "${dest:?}"; die "Dépôt de l'archive illisible."; fi
  fi
  if [ "$JSON_OUT" = 1 ]; then
    jq -nc --arg id "$id" --argjson meta "$meta" --argjson pw "$pw_ok" --argjson s "$snaps" \
      '{ok:true, id:$id, meta:$meta, passwordOk:$pw, snapshots:$s}'
  fi
  log "✅ Sauvegarde importée : $id ($(jq -r '.scope + (if .app then " " + .app else "" end) + " du " + .createdAt' <<<"$meta"))"
  [ "$pw_ok" = false ] && warn "Mot de passe incorrect pour cette sauvegarde."
  return 0
}

cmd_imports() {
  require_root
  local d out='[]'
  if [ -d "$IMPORTS_DIR" ]; then
    for d in "$IMPORTS_DIR"/*/; do
      [ -f "$d/RYVIE-BACKUP.json" ] || continue
      out=$(jq -c --arg id "$(basename "$d")" --argjson size "$(du -sB1 "$d" | cut -f1)" --slurpfile m "$d/RYVIE-BACKUP.json" \
        '. + [{id:$id, size:$size, meta:$m[0]}]' <<<"$out")
    done
  fi
  if [ "$JSON_OUT" = 1 ]; then printf '%s\n' "$out"; else jq -r '.[] | "\(.id)  \(.meta.scope) \(.meta.app // "")  \(.meta.createdAt)  \(.size / 1048576 | floor) Mo"' <<<"$out"; fi
}

cmd_import_delete() {
  require_root
  valid_import_id "$IMPORT_ID" || die "Identifiant d'import invalide."
  [ -d "$IMPORTS_DIR/$IMPORT_ID" ] || die "Import introuvable."
  rm -rf -- "${IMPORTS_DIR:?}/${IMPORT_ID:?}"
  if [ "$JSON_OUT" = 1 ]; then jq -nc '{ok:true}'; fi
  log "✅ Import $IMPORT_ID supprimé."
}

# Prépare le dossier de réception des envois navigateur (écrit par le backend) ;
# purge les envois abandonnés depuis plus de 2 jours.
cmd_uploads_prepare() {
  require_root
  local u; u=$(ryvie_user)
  mkdir -p "$UPLOADS_DIR"; chown "$u:$u" "$UPLOADS_DIR"; chmod 700 "$UPLOADS_DIR"
  find "$UPLOADS_DIR" -maxdepth 1 -type f -name '*.part' -mtime +2 -delete 2>/dev/null || true
  if [ "$JSON_OUT" = 1 ]; then jq -nc --arg d "$UPLOADS_DIR" '{ok:true, dir:$d}'; else echo "$UPLOADS_DIR"; fi
}

case "$CMD" in
  list)     cmd_list ;;
  import)          cmd_import ;;
  imports)         cmd_imports ;;
  import-delete)   cmd_import_delete ;;
  uploads-prepare) cmd_uploads_prepare ;;
  manifest) cmd_manifest ;;
  full)     cmd_full ;;
  app)      cmd_app ;;
  path)     cmd_path ;;
  cleanup)  cmd_cleanup ;;
  -h|--help|help) usage 0 ;;
  *) die "Commande inconnue : $CMD (list|manifest|full|app|path|cleanup|import|imports|import-delete|uploads-prepare)" ;;
esac
