#!/usr/bin/env bash
# =============================================================================
# Ryvie — Sauvegarde (restic + snapshots Btrfs)
# =============================================================================
# Sauvegarde cohérente de /data (apps, config, images, netbird, portainer — avec
# tous leurs sous-volumes imbriqués) vers une ou plusieurs destinations,
# chiffrée et incrémentale. Les cibles sont décrites dans
#   /data/config/backup/config.json        (voir scripts/backup/README.md)
#   /data/config/backup/secrets/<id>.*     (mot de passe, identifiants, clé SSH)
#
# Usage :
#   ryvie-backup.sh run       [--target ID]... [--json]   sauvegarde (toutes les cibles actives par défaut)
#   ryvie-backup.sh init      --target ID                 crée le dépôt sur la cible
#   ryvie-backup.sh test      --target ID [--json]        vérifie l'accès à la cible
#   ryvie-backup.sh snapshots --target ID [--all-hosts] [--json]
#   ryvie-backup.sh check     --target ID [--read-data-subset 5%]
#   ryvie-backup.sh forget    --target ID [--prune]       applique la rétention maintenant
#   ryvie-backup.sh keygen    --target ID                 (sftp) génère la clé SSH, affiche la clé publique
#   ryvie-backup.sh unlock    --target ID                 retire un verrou restic orphelin
#   ryvie-backup.sh export    --password-stdin (--live [--app ID] | --target ID [--snapshot ID]) [--output F|-]
#   Gestion (backend) : config-set (JSON stdin) | secret-set --target ID --kind password|env|rclone (stdin)
#                       passwd --target ID (stdin) | target-delete --target ID | schedule-apply | usb-disks
#
# Restauration : voir ryvie-restore.sh
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
LOG_TAG="backup"

usage() { sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

CMD="${1:-}"; [ -n "$CMD" ] || usage 1; shift || true
declare -a TARGETS=()
ALL_HOSTS=0; DO_PRUNE=0; READ_SUBSET=""; PASSWORD_STDIN=0; LIVE=0; APP=""; OUTPUT=""; SNAP_WANT="latest"; FORCE=0; SECRET_KIND=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target|-t)        shift; TARGETS+=("${1:?--target requiert un identifiant}") ;;
    --json)             JSON_OUT=1 ;;
    --dry-run)          DRY_RUN=1 ;;
    --all-hosts)        ALL_HOSTS=1 ;;
    --prune)            DO_PRUNE=1 ;;
    --read-data-subset) shift; READ_SUBSET="${1:?}" ;;
    --password-stdin)   PASSWORD_STDIN=1 ;;
    --live)             LIVE=1 ;;
    --app)              shift; APP="${1:?}"; valid_id "$APP" || die "App invalide." ;;
    --output|-o)        shift; OUTPUT="${1:?}" ;;
    --snapshot|-s)      shift; SNAP_WANT="${1:?}" ;;
    --kind)             shift; SECRET_KIND="${1:?}" ;;
    --force)            FORCE=1 ;;
    -h|--help)          usage 0 ;;
    *)                  die "Argument inattendu : $1" ;;
  esac
  shift
done

one_target() {
  [ ${#TARGETS[@]} -eq 1 ] || die "Cette commande requiert exactement une cible (--target ID)."
  target_load "${TARGETS[0]}"
}

# ---------------------------------------------------------------------------
# Exclusions : un motif commençant par '/' est un chemin relatif à /data
# (ex: /apps/rpictures/thumbs) → traduit vers le chemin dans le staging.
# Les autres motifs sont passés tels quels à restic (ex: *.tmp, node_modules).
# ---------------------------------------------------------------------------
exclude_args() {
  EXCLUDE_ARGS=()
  local pat rel best item s
  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    if [[ "$pat" == /* ]]; then
      rel="${pat#/}"; best=""
      for item in "${DISCOVERED[@]}"; do
        s="${item%|*}"
        if [ "$rel" = "$s" ] || [[ "$rel" == "$s"/* ]]; then
          [ ${#s} -gt ${#best} ] && best="$s"
        fi
      done
      if [ -z "$best" ]; then warn "Exclusion hors périmètre ignorée : $pat"; continue; fi
      EXCLUDE_ARGS+=(--exclude "$STAGE_DIR/$(mangle "$best")${rel#"$best"}")
    else
      EXCLUDE_ARGS+=(--exclude "$pat")
    fi
  done < <(tj '.excludes[]?')
}

retention_args() {
  RET_ARGS=()
  local r; r=$(tj '.retention')
  [ -n "$r" ] || r='{"last":3,"daily":7,"weekly":4,"monthly":12}'
  local k v
  for k in last hourly daily weekly monthly yearly; do
    v=$(jq -r --arg k "$k" '.[$k] // 0' <<<"$r")
    [ "$v" != 0 ] && RET_ARGS+=("--keep-$k" "$v")
  done
  local within; within=$(jq -r '.within // empty' <<<"$r"); [ -n "$within" ] && RET_ARGS+=(--keep-within "$within")
  [ ${#RET_ARGS[@]} -gt 0 ] || RET_ARGS=(--keep-last 3)
}

prune_due() { # politique : auto | always | never | <jours>
  local pol; pol=$(tj '.prune'); pol="${pol:-auto}"
  case "$pol" in
    never)  return 1 ;;
    always) return 0 ;;
    auto)   [ "$T_COLD" = 1 ] && return 1; [ "$(days_since "$(state_get "$T_ID" .lastPrune)")" -ge 7 ] ;;
    *)      [[ "$pol" =~ ^[0-9]+$ ]] || return 1; [ "$(days_since "$(state_get "$T_ID" .lastPrune)")" -ge "$pol" ] ;;
  esac
}

check_due() {
  local every; every=$(tj '.check.everyDays'); every="${every:-7}"
  [ "$every" = 0 ] && return 1
  [ "$T_COLD" = 1 ] && [ "$(tj '.check.enabled')" != true ] && return 1
  [ "$(days_since "$(state_get "$T_ID" .lastCheck)")" -ge "$every" ]
}

# ---------------------------------------------------------------------------
# Sauvegarde vers UNE cible (exécutée dans un sous-shell : un échec n'arrête pas
# les autres cibles). Écrit son résultat JSON dans $1.
# ---------------------------------------------------------------------------
backup_one() {
  local id="$1" out="$2" t0 rc=0 summary snap
  t0=$(date +%s)
  JSON_OUT=0
  trap 'target_close' EXIT
  target_load "$id"
  log "━━ Cible « $(tj .name | sed "s/^$/$id/") » ($T_TYPE)"
  target_open

  local st=0; repo_status || st=$?
  case "$st" in
    0) ;;
    10) log "  Dépôt absent → initialisation"; rq init >/dev/null 2>&1 || die "Initialisation du dépôt impossible." ;;
    12) die "Mot de passe du dépôt incorrect." ;;
    *)  die "Cible injoignable : $(tail -2 "$CACHE_DIR/.last-err" 2>/dev/null | tr '\n' ' ')" ;;
  esac

  exclude_args
  local args=(backup "$STAGE_DIR" --host "$(restic_host)" --json "${BACKUP_TAGS[@]}" "${EXCLUDE_ARGS[@]}")
  local comp; comp=$(tj .compression); [ -n "$comp" ] && args+=(--compression "$comp")
  [ "$DRY_RUN" = 1 ] && args+=(--dry-run)

  log "  Envoi des données…"
  summary=$(rq "${args[@]}" 2>"$CACHE_DIR/.backup-err" | jq -c 'select(.message_type == "summary")' | tail -1) || rc=$?
  # restic : 3 = sauvegarde créée mais certains fichiers illisibles
  if [ -z "$summary" ]; then
    die "Échec de la sauvegarde : $(tail -3 "$CACHE_DIR/.backup-err" 2>/dev/null | tr '\n' ' ')"
  fi
  grep -q 'error' "$CACHE_DIR/.backup-err" 2>/dev/null && warn "Certains fichiers n'ont pas pu être lus (voir $LOG_FILE)." && cat "$CACHE_DIR/.backup-err" >>"$LOG_FILE" 2>/dev/null || true
  snap=$(jq -r '.snapshot_id // empty' <<<"$summary")
  log "  ✓ Snapshot ${snap:0:8} — $(jq -r '((.data_added // 0) / 1048576 | floor | tostring) + " Mo ajoutés, " + ((.total_bytes_processed // 0) / 1048576 | floor | tostring) + " Mo au total"' <<<"$summary")"

  local pruned=false checked=null
  if [ "$DRY_RUN" != 1 ]; then
    retention_args
    local fargs=(forget --host "$(restic_host)" --tag ryvie --group-by host,paths "${RET_ARGS[@]}")
    if prune_due; then fargs+=(--prune); pruned=true; log "  Rotation + nettoyage (prune)…"; else log "  Rotation…"; fi
    rq "${fargs[@]}" >/dev/null 2>"$CACHE_DIR/.forget-err" || warn "Rotation en échec : $(tail -2 "$CACHE_DIR/.forget-err" | tr '\n' ' ')"
    [ "$pruned" = true ] && state_merge "$id" "{\"lastPrune\":\"$(now_iso)\"}"

    if check_due; then
      local sub; sub=$(tj '.check.readDataSubset'); sub="${sub:-2%}"; [ "$sub" = none ] && sub=""; [ "$T_COLD" = 1 ] && sub=""
      log "  Vérification d'intégrité${sub:+ (lecture de $sub des données)}…"
      if rq check ${sub:+--read-data-subset "$sub"} >/dev/null 2>"$CACHE_DIR/.check-err"; then
        checked=true; state_merge "$id" "{\"lastCheck\":\"$(now_iso)\",\"lastCheckOk\":true}"
      else
        checked=false; state_merge "$id" "{\"lastCheck\":\"$(now_iso)\",\"lastCheckOk\":false}"
        warn "La vérification du dépôt a détecté un problème : $(tail -3 "$CACHE_DIR/.check-err" | tr '\n' ' ')"
      fi
    fi
  fi

  local dur=$(( $(date +%s) - t0 ))
  local res
  res=$(jq -c --arg id "$id" --argjson dur "$dur" --argjson pruned "$pruned" --argjson checked "$checked" \
    --argjson warnings "$(printf '%s\n' "${WARNINGS[@]}" | jq -Rc . | jq -sc 'map(select(length>0))')" \
    '{id:$id, ok:true, snapshot:.snapshot_id, dataAdded:(.data_added // 0), totalBytes:(.total_bytes_processed // 0),
      filesNew:(.files_new // 0), filesChanged:(.files_changed // 0), durationSec:$dur, pruned:$pruned, checked:$checked,
      warnings:$warnings}' <<<"$summary")
  printf '%s' "$res" >"$out"
  [ "$DRY_RUN" = 1 ] || state_merge "$id" "{\"lastRun\":$res,\"lastSuccess\":\"$(now_iso)\",\"lastSnapshot\":\"$snap\"}"
}

cmd_run() {
  require_root; require_cmds jq btrfs flock; require_restic; require_btrfs_data
  [ ${#TARGETS[@]} -gt 0 ] || mapfile -t TARGETS < <(config_targets_ids)
  [ ${#TARGETS[@]} -gt 0 ] || die "Aucune cible de sauvegarde configurée ($BACKUP_CONF)."
  acquire_lock; log_init backup
  local started; started=$(now_iso)
  trap 'stage_destroy' EXIT

  log "Préparation : snapshots lecture-seule de /data…"
  discover_tree
  stage_create
  manifest_build
  log "  $(jq '.subvolumes | length' "$MANIFEST_FILE") zones, $(jq '.projects | length' "$MANIFEST_FILE") projets docker, apps : $(jq -r '.apps | join(", ")' "$MANIFEST_FILE")"
  local local_only; local_only=$(jq -r '[.projects[] | select(.running) | .services[] | select(.build) | .image] | unique | join(", ")' "$MANIFEST_FILE")
  [ -n "$local_only" ] && warn "Images construites localement (reconstruites depuis les sources à la restauration) : $local_only"

  BACKUP_TAGS=(--tag ryvie --tag "fmt$FORMAT_VERSION" --tag "ryvie-v$(ryvie_version)")
  local a; while IFS= read -r a; do [ -n "$a" ] && BACKUP_TAGS+=(--tag "app:$a"); done < <(jq -r '.apps[]' "$MANIFEST_FILE")

  local tmpdir; tmpdir=$(mktemp -d)
  local id fails=0 results=()
  for id in "${TARGETS[@]}"; do
    if ( backup_one "$id" "$tmpdir/$id.json" ); then
      results+=("$(cat "$tmpdir/$id.json")")
    else
      fails=$((fails + 1))
      local err; err=$(grep -E 'ERROR' "$LOG_FILE" 2>/dev/null | tail -1 | sed 's/^.*\[ERROR\] //')
      results+=("$(jq -nc --arg id "$id" --arg e "${err:-échec}" '{id:$id, ok:false, error:$e}')")
      [ "$DRY_RUN" = 1 ] || state_merge "$id" "$(jq -nc --arg e "${err:-échec}" --arg t "$(now_iso)" '{lastRun:{ok:false,error:$e,at:$t}, lastFailure:$t}')"
    fi
  done
  rm -rf "$tmpdir"
  stage_destroy; trap - EXIT

  if [ "$JSON_OUT" = 1 ]; then
    printf '%s\n' "${results[@]}" | jq -sc --arg s "$started" --arg e "$(now_iso)" '{ok:(all(.ok)), startedAt:$s, endedAt:$e, targets:.}'
  fi
  if [ "$fails" -gt 0 ]; then
    warn "$fails cible(s) en échec sur ${#TARGETS[@]}."; exit 2
  fi
  log "✅ Sauvegarde terminée (${#TARGETS[@]} cible(s))."
}

cmd_init() {
  require_root; require_restic; one_target; trap 'target_close' EXIT; target_open
  local st=0; repo_status || st=$?
  case "$st" in
    0)  log "Le dépôt existe déjà sur « $T_ID »." ;;
    10) rq init >/dev/null && log "✅ Dépôt créé sur « $T_ID »." ;;
    12) die "Un dépôt existe mais le mot de passe ne correspond pas." ;;
    *)  die "Cible injoignable : $(tail -2 "$CACHE_DIR/.last-err" | tr '\n' ' ')" ;;
  esac
}

cmd_test() {
  require_root; require_restic; one_target; trap 'target_close' EXIT
  target_open
  local st=0 status msg count=0
  repo_status || st=$?
  case "$st" in
    0)  status=ok; count=$(rq snapshots --json --tag ryvie 2>/dev/null | jq length); msg="Dépôt accessible ($count sauvegarde(s))." ;;
    10) status=empty; msg="Cible accessible, dépôt pas encore créé (il le sera à la première sauvegarde)." ;;
    12) status=bad_password; msg="Un dépôt existe mais le mot de passe ne correspond pas." ;;
    *)  status=unreachable; msg="Cible injoignable : $(tail -2 "$CACHE_DIR/.last-err" | tr '\n' ' ')" ;;
  esac
  if [ "$JSON_OUT" = 1 ]; then
    jq -nc --arg id "$T_ID" --arg s "$status" --arg m "$msg" --argjson n "$count" --argjson cold "$T_COLD" \
      '{id:$id, ok:($s == "ok" or $s == "empty"), status:$s, message:$m, snapshots:$n, cold:($cold == 1)}'
  else
    if [ "$status" = ok ] || [ "$status" = empty ]; then log "✅ $msg"; else warn "$msg"; fi
  fi
  [ "$status" = ok ] || [ "$status" = empty ]
}

cmd_snapshots() {
  require_root; require_restic; one_target; trap 'target_close' EXIT; target_open; repo_require
  local args=(snapshots --json --tag ryvie); [ "$ALL_HOSTS" = 1 ] || args+=(--host "$(restic_host)")
  local list; list=$(rq "${args[@]}")
  if [ "$JSON_OUT" = 1 ]; then
    jq -c 'sort_by(.time) | reverse | map({id, short_id, time, hostname, host:.hostname,
      version:([.tags[]? | select(startswith("ryvie-v")) | ltrimstr("ryvie-v")] | first),
      apps:[.tags[]? | select(startswith("app:")) | ltrimstr("app:")],
      size:(.summary.total_bytes_processed // null)})' <<<"$list"
  else
    jq -r 'sort_by(.time) | reverse | .[] | [.short_id, (.time | .[0:19] | sub("T";" ")), .hostname,
      ([.tags[]? | select(startswith("ryvie-v")) | ltrimstr("ryvie-v")] | first // "?"),
      ([.tags[]? | select(startswith("app:")) | ltrimstr("app:")] | join(","))] | @tsv' <<<"$list" \
      | (printf 'ID\tDATE\tHÔTE\tVERSION\tAPPS\n'; cat) | column -t -s $'\t'
  fi
}

cmd_check() {
  require_root; require_restic; one_target; acquire_lock; trap 'target_close' EXIT; target_open; repo_require
  log "Vérification du dépôt « $T_ID »…"
  if rq check ${READ_SUBSET:+--read-data-subset "$READ_SUBSET"}; then
    state_merge "$T_ID" "{\"lastCheck\":\"$(now_iso)\",\"lastCheckOk\":true}"; log "✅ Dépôt sain."
  else
    state_merge "$T_ID" "{\"lastCheck\":\"$(now_iso)\",\"lastCheckOk\":false}"; die "Le dépôt présente des erreurs."
  fi
}

cmd_forget() {
  require_root; require_restic; one_target; acquire_lock; trap 'target_close' EXIT; target_open; repo_require
  retention_args
  local args=(forget --host "$(restic_host)" --tag ryvie --group-by host,paths "${RET_ARGS[@]}")
  [ "$DO_PRUNE" = 1 ] && args+=(--prune)
  [ "$DRY_RUN" = 1 ] && args+=(--dry-run)
  rq "${args[@]}"
  [ "$DO_PRUNE" = 1 ] && [ "$DRY_RUN" != 1 ] && state_merge "$T_ID" "{\"lastPrune\":\"$(now_iso)\"}"
  log "✅ Rotation appliquée."
}

cmd_keygen() {
  require_root; one_target
  [ "$T_TYPE" = sftp ] || die "keygen ne concerne que les cibles sftp."
  local key="$SECRETS_DIR/$T_ID.ssh_key"
  mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
  if [ ! -f "$key" ]; then
    ssh-keygen -q -t ed25519 -N '' -C "ryvie-backup@$(restic_host)" -f "$key"
    chmod 600 "$key"
  fi
  local pub; pub=$(cat "$key.pub")
  if [ "$JSON_OUT" = 1 ]; then jq -nc --arg k "$pub" '{publicKey:$k}'; else
    log "Ajoutez cette ligne dans ~/.ssh/authorized_keys de $(tj .user)@$(tj .host) :"
    echo "$pub"
  fi
}

cmd_unlock() {
  require_root; require_restic; one_target; trap 'target_close' EXIT; target_open; repo_require
  rq unlock && log "✅ Verrous orphelins retirés."
}


# ===========================================================================
# Commandes de gestion (appelées par le backend, toujours en root via sudo)
# ===========================================================================

# Valide et assainit la configuration (JSON sur stdin) puis l'écrit.
# Les secrets n'y figurent JAMAIS (voir secret-set).
CONFIG_JQ_VALIDATE='
def str($v): ($v | type) == "string" and (($v | test("[[:cntrl:]]")) | not);
def m($v; $re): str($v) and ($v | test($re));
def opt($k; $re): if has($k) and .[$k] != null and .[$k] != "" then (if m(.[$k]; $re) then . else error("champ invalide : " + $k) end) else . end;
def req($k; $re): if m(.[$k] // null; $re) then . else error("champ requis ou invalide : " + $k) end;
def pick($keys): with_entries(select(.key as $k | $keys | index($k)));
def nopath($v): if ($v | tostring | test("(^|/)\\.\\.(/|$)")) then error("chemin invalide") else . end;
($common | split(",")) as $common_keys
| if (.targets | type) != "array" then error("targets doit être une liste") else . end
| if ([.targets[].id] | length) != ([.targets[].id] | unique | length) then error("identifiants de cibles en double") else . end
| .targets |= map(
    req("id"; "^[a-z0-9][a-z0-9_-]{0,31}$")
    | req("type"; "^(local|usb|smb|sftp|s3|b2|rest|rclone)$")
    | opt("name"; "^.{1,80}$")
    | (if .type == "local" then req("path"; "^/[A-Za-z0-9._/ -]+$") | nopath(.path) | pick($common_keys + ["path"])
       elif .type == "usb" then req("uuid"; "^[A-Fa-f0-9-]{4,64}$") | opt("subpath"; "^[A-Za-z0-9._/ -]{1,200}$") | nopath(.subpath // "") | pick($common_keys + ["uuid","subpath"])
       elif .type == "smb" then req("host"; "^[A-Za-z0-9._-]{1,253}$") | req("share"; "^[A-Za-z0-9._$ -]{1,80}$") | opt("subpath"; "^[A-Za-z0-9._/ -]{1,200}$")
            | opt("username"; "^[A-Za-z0-9._@\\\\-]{1,64}$") | opt("domain"; "^[A-Za-z0-9._-]{1,64}$") | opt("smbVersion"; "^(2\\.0|2\\.1|3\\.0|3\\.1\\.1)$")
            | nopath(.subpath // "") | pick($common_keys + ["host","share","subpath","username","domain","smbVersion"])
       elif .type == "sftp" then req("host"; "^[A-Za-z0-9._-]{1,253}$") | req("user"; "^[a-z_][a-z0-9_.-]{0,31}$") | req("path"; "^[A-Za-z0-9._/~-]{1,200}$")
            | (if has("port") and .port != null then (if (.port | type) == "number" and .port > 0 and .port < 65536 then . else error("port invalide") end) else . end)
            | nopath(.path) | pick($common_keys + ["host","port","user","path"])
       elif .type == "s3" then req("bucket"; "^[a-z0-9][a-z0-9.-]{1,62}$") | opt("endpoint"; "^(https?://)?[A-Za-z0-9.-]+(:[0-9]{1,5})?$") | opt("prefix"; "^[A-Za-z0-9._/-]{0,200}$")
            | opt("region"; "^[a-z0-9-]{1,32}$") | opt("storageClass"; "^(STANDARD|STANDARD_IA|ONEZONE_IA|INTELLIGENT_TIERING|GLACIER_IR|GLACIER|DEEP_ARCHIVE)$")
            | nopath(.prefix // "") | pick($common_keys + ["bucket","endpoint","prefix","region","storageClass"])
       elif .type == "b2" then req("bucket"; "^[A-Za-z0-9-]{6,50}$") | opt("prefix"; "^[A-Za-z0-9._/-]{0,200}$") | nopath(.prefix // "") | pick($common_keys + ["bucket","prefix"])
       elif .type == "rest" then req("url"; "^https?://[A-Za-z0-9._:/-]+$") | pick($common_keys + ["url"])
       else req("remote"; "^[A-Za-z0-9_-]+:[A-Za-z0-9._/ -]*$") | pick($common_keys + ["remote"]) end)
    | opt("compression"; "^(off|auto|max)$")
    | (if has("enabled") then .enabled |= (. != false) else . end)
    | (if has("prune") and .prune != null then (if (.prune | tostring | test("^(auto|always|never|[0-9]{1,3})$")) then . else error("prune invalide") end) else . end)
    | (if has("retention") then .retention |= (with_entries(select(.key | test("^(last|hourly|daily|weekly|monthly|yearly|within)$")))
                                               | with_entries(if .key == "within" then (if (.value | tostring | test("^[0-9]+[hdwmy]$")) then . else error("retention.within invalide") end)
                                                              else (if (.value | type) == "number" and .value >= 0 and .value < 10000 then . else error("rétention invalide") end) end)) else . end)
    | (if has("check") then .check |= pick(["everyDays","readDataSubset","enabled"]) else . end)
    | (if has("excludes") then (if (.excludes | type) == "array" and all(.excludes[]; m(.; "^[^\\n]{1,300}$")) then . else error("exclusions invalides") end) else . end)
    | (if has("limitUploadKiB") and ((.limitUploadKiB | type) != "number") then error("limitUploadKiB invalide") else . end)
  )
| .schedule = ((.schedule // {}) | pick(["enabled","frequency","time","weekday"])
    | .enabled = (.enabled == true)
    | .frequency = (.frequency // "daily") | (if (.frequency | test("^(daily|weekly)$")) then . else error("fréquence invalide") end)
    | .time = (.time // "03:30") | (if (.time | test("^([01][0-9]|2[0-3]):[0-5][0-9]$")) then . else error("heure invalide") end)
    | .weekday = (.weekday // "Sun") | (if (.weekday | test("^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$")) then . else error("jour invalide") end))
| {version: 1, schedule, targets}
'
COMMON_TARGET_KEYS="id,name,type,enabled,retention,prune,check,excludes,compression,limitUploadKiB,limitDownloadKiB,restoreDays,restoreTimeout"

ensure_conf_dirs() {
  mkdir -p "$BACKUP_CONF_DIR" "$SECRETS_DIR" "$STATE_DIR"
  chown root:root "$BACKUP_CONF_DIR" "$SECRETS_DIR" "$STATE_DIR"
  chmod 755 "$BACKUP_CONF_DIR" "$STATE_DIR"; chmod 700 "$SECRETS_DIR"
}

cmd_config_set() {
  require_root; require_cmds jq
  local input clean
  input=$(cat)
  clean=$(jq -c --arg common "$COMMON_TARGET_KEYS" "$CONFIG_JQ_VALIDATE" <<<"$input" 2>&1) \
    || die "Configuration refusée : $(sed 's/^jq: error[^:]*: //' <<<"$clean" | head -1)"
  ensure_conf_dirs
  jq . <<<"$clean" >"$BACKUP_CONF.tmp" && chmod 644 "$BACKUP_CONF.tmp" && mv -f "$BACKUP_CONF.tmp" "$BACKUP_CONF"
  cmd_schedule_apply
  if [ "$JSON_OUT" = 1 ]; then jq -c '{ok:true, config:.}' "$BACKUP_CONF"; fi
  log "✅ Configuration enregistrée."
}

# secret-set --target ID --kind password|env|rclone : contenu sur stdin
cmd_secret_set() {
  require_root; one_target; ensure_conf_dirs
  local f
  case "$SECRET_KIND" in
    password)
      f="$SECRETS_DIR/$T_ID.password"
      if [ -s "$f" ] && [ "$FORCE" != 1 ]; then die "Un mot de passe existe déjà pour $T_ID (utilisez 'passwd' pour le changer)."; fi
      local line; IFS= read -r line || true
      [ ${#line} -ge 8 ] || die "Mot de passe trop court (8 caractères minimum)."
      umask 077; printf '%s\n' "$line" >"$f.tmp" && mv -f "$f.tmp" "$f" ;;
    env)
      f="$SECRETS_DIR/$T_ID.env"
      local content l; content=$(cat)
      while IFS= read -r l; do
        [ -z "$l" ] && continue
        [[ "$l" =~ ^(AWS_|B2_|AZURE_|GOOGLE_|OS_|ST_|RESTIC_REST_|RCLONE_|SMB_)[A-Z0-9_]*=[^[:cntrl:]]*$ ]] || die "Ligne d'identifiants refusée."
      done <<<"$content"
      umask 077; printf '%s\n' "$content" >"$f.tmp" && mv -f "$f.tmp" "$f" ;;
    rclone)
      f="$SECRETS_DIR/$T_ID.rclone.conf"; umask 077; cat >"$f.tmp" && mv -f "$f.tmp" "$f" ;;
    *) die "--kind password|env|rclone requis." ;;
  esac
  chmod 600 "$f"
  if [ "$JSON_OUT" = 1 ]; then jq -nc '{ok:true}'; fi
  log "✅ Secret enregistré pour $T_ID."
}

# passwd --target ID : nouveau mot de passe sur stdin (change la clé du dépôt)
cmd_passwd() {
  require_root; require_restic; one_target; acquire_lock
  NEWPW=$(read_secret_stdin)
  trap 'target_close; rm -f "${NEWPW:?}"' EXIT
  [ "$(wc -c <"$NEWPW")" -ge 9 ] || die "Mot de passe trop court (8 caractères minimum)."
  target_open
  local st=0; repo_status || st=$?
  if [ "$st" = 0 ]; then
    rq key passwd --new-password-file "$NEWPW" >/dev/null 2>"$CACHE_DIR/.passwd-err" \
      || die "Changement refusé : $(tail -2 "$CACHE_DIR/.passwd-err" | tr '\n' ' ')"
  elif [ "$st" != 10 ]; then
    die "Dépôt inaccessible ou mot de passe actuel incorrect : impossible de changer le mot de passe."
  fi
  install -m 600 "$NEWPW" "$T_PASSWORD_FILE"
  if [ "$JSON_OUT" = 1 ]; then jq -nc '{ok:true}'; fi
  log "✅ Mot de passe du dépôt changé pour $T_ID."
}

# target-delete --target ID : retire la cible de la config (les données distantes restent)
cmd_target_delete() {
  require_root; [ ${#TARGETS[@]} -eq 1 ] || die "--target ID requis."
  local id="${TARGETS[0]}"; valid_id "$id" || die "Identifiant invalide."
  [ -f "$BACKUP_CONF" ] || die "Aucune configuration."
  jq --arg id "$id" '.targets |= map(select(.id != $id))' "$BACKUP_CONF" >"$BACKUP_CONF.tmp" && mv -f "$BACKUP_CONF.tmp" "$BACKUP_CONF"
  chmod 644 "$BACKUP_CONF"
  local f
  for f in "${SECRETS_DIR:?}/${id:?}".password "${SECRETS_DIR:?}/${id:?}".env "${SECRETS_DIR:?}/${id:?}".rclone.conf \
           "${SECRETS_DIR:?}/${id:?}".ssh_key "${SECRETS_DIR:?}/${id:?}".ssh_key.pub "${SECRETS_DIR:?}/${id:?}".known_hosts \
           "${STATE_DIR:?}/${id:?}.json"; do
    [ -e "$f" ] && rm -f -- "$f"
  done
  cmd_schedule_apply
  if [ "$JSON_OUT" = 1 ]; then jq -nc '{ok:true}'; fi
  log "✅ Cible $id supprimée (les sauvegardes déjà envoyées n'ont pas été effacées)."
}

# Installe / retire le timer systemd selon config.schedule
SYSTEMD_DIR="${RYVIE_SYSTEMD_DIR:-/etc/systemd/system}"
cmd_schedule_apply() {
  require_root
  local en=false freq time wd ntargets=0
  if [ -f "$BACKUP_CONF" ]; then
    en=$(jq -r '.schedule.enabled // false' "$BACKUP_CONF")
    freq=$(jq -r '.schedule.frequency // "daily"' "$BACKUP_CONF")
    time=$(jq -r '.schedule.time // "03:30"' "$BACKUP_CONF")
    wd=$(jq -r '.schedule.weekday // "Sun"' "$BACKUP_CONF")
    ntargets=$(jq '[.targets[]? | select(.enabled != false)] | length' "$BACKUP_CONF")
  fi
  local svc="${SYSTEMD_DIR:?}/ryvie-backup.service" tmr="${SYSTEMD_DIR:?}/ryvie-backup.timer"
  if [ "$en" = true ] && [ "$ntargets" -gt 0 ]; then
    local cal; if [ "$freq" = weekly ]; then cal="$wd *-*-* $time:00"; else cal="*-*-* $time:00"; fi
    cat >"$svc" <<UNIT
[Unit]
Description=Ryvie - sauvegarde planifiée
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
Nice=10
IOSchedulingClass=idle
ExecStart=$RYVIE_DIR/scripts/backup/ryvie-job.sh run auto -- backup run --json
UNIT
    cat >"$tmr" <<UNIT
[Unit]
Description=Ryvie - planification des sauvegardes

[Timer]
OnCalendar=$cal
Persistent=true
RandomizedDelaySec=600

[Install]
WantedBy=timers.target
UNIT
    if [ -z "${RYVIE_SYSTEMD_DIR:-}" ]; then
      { systemctl daemon-reload && systemctl enable --now ryvie-backup.timer >/dev/null 2>&1; } || warn "Activation du timer impossible."
    fi
    log "Planification : $cal"
  else
    if [ -z "${RYVIE_SYSTEMD_DIR:-}" ] && [ -f "$tmr" ]; then systemctl disable --now ryvie-backup.timer >/dev/null 2>&1 || true; fi
    rm -f -- "$svc" "$tmr"
    if [ -z "${RYVIE_SYSTEMD_DIR:-}" ]; then systemctl daemon-reload 2>/dev/null || true; fi
    log "Planification désactivée."
  fi
}

# Disques candidats pour une cible "usb" (JSON)
cmd_usb_disks() {
  local sysdevs; sysdevs=$(findmnt -rno SOURCE / /boot /boot/efi "$DATA_ROOT" 2>/dev/null | xargs -r -n1 lsblk -no PKNAME 2>/dev/null | sort -u | tr '\n' ' ')
  lsblk -J -b -o NAME,PKNAME,UUID,FSTYPE,LABEL,SIZE,MOUNTPOINT,TRAN,RM,TYPE 2>/dev/null | jq -c --arg sys " $sysdevs " '
    [ .blockdevices[] | . as $d | ($d.children // [$d])[] | . + {tran:($d.tran // .tran), rm:($d.rm // .rm), disk:$d.name}
      | select(.uuid != null and .fstype != null and (.fstype | test("^(ext4|ext3|xfs|btrfs|exfat|vfat|ntfs|ntfs3)$")))
      | select((.tran == "usb") or (.rm == true))
      | select(($sys | contains(" " + .disk + " ")) | not)
      | {uuid, fstype, label, size, mountpoint, device:("/dev/" + .name)} ]'
}

# export : fichier .ryviebackup (tar : RYVIE-BACKUP.json + repo/ = dépôt restic chiffré)
EXPORT_WORK=""; EXPORT_PWF=""
export_cleanup() {
  [ -n "$EXPORT_PWF" ] && rm -f -- "$EXPORT_PWF"
  [ -n "$EXPORT_WORK" ] && [[ "$EXPORT_WORK" == "$DATA_ROOT"/snapshot/backups/export-* ]] && rm -rf -- "${EXPORT_WORK:?}"
  stage_destroy; target_close
}
# Reperes d'avancement pour l'interface (sur stderr ; stdout = le fichier exporte) :
#   @@EXPORT phase prepare|encrypt <octets>|copy <octets>|ready <octets du fichier>
#   @@EXPORT progress <pourcentage> <octets traites> <octets total>
export_mark() { printf '@@EXPORT %s\n' "$*" >&2; }

cmd_export() {
  require_root; require_restic; require_cmds jq tar btrfs flock
  [ "$PASSWORD_STDIN" = 1 ] || die "--password-stdin requis (mot de passe du fichier exporté)."
  EXPORT_PWF=$(read_secret_stdin)
  trap 'export_cleanup' EXIT
  [ "$(wc -c <"$EXPORT_PWF")" -ge 9 ] || die "Mot de passe trop court (8 caractères minimum)."
  acquire_lock
  EXPORT_WORK="$DATA_ROOT/snapshot/backups/export-$(date +%s)-$$"
  mkdir -p "$EXPORT_WORK"; chmod 700 "$EXPORT_WORK"
  local repo="$EXPORT_WORK/repo" created host version
  if [ "$LIVE" = 1 ]; then
    require_btrfs_data
    log "Préparation : snapshots lecture-seule de /data…"
    export_mark phase prepare
    discover_tree; stage_create; manifest_build
    local -a paths=() tags=(--tag ryvie --tag "fmt$FORMAT_VERSION" --tag export --tag "ryvie-v$(ryvie_version)")
    if [ -n "$APP" ]; then
      jq -e --arg a "$APP" '.apps | index($a)' "$MANIFEST_FILE" >/dev/null || die "App inconnue : $APP"
      jq --arg a "$APP" '. + {scope:{app:$a}}' "$MANIFEST_FILE" >"$MANIFEST_FILE.tmp" && mv -f "$MANIFEST_FILE.tmp" "$MANIFEST_FILE"
      local rel p
      while IFS= read -r rel; do
        while IFS= read -r p; do if [ -n "$p" ] && [ -e "$p" ]; then paths+=("$p"); fi; done < <(stage_paths_for_rel "$MANIFEST_FILE" "$rel" "$STAGE_DIR")
      done < <(app_rels "$MANIFEST_FILE" "$APP")
      [ ${#paths[@]} -gt 0 ] || die "Aucune donnée trouvée pour l'app $APP."
      paths+=("$STAGE_DIR/$MANIFEST_DIR_NAME"); tags+=(--tag "app:$APP")
    else
      paths=("$STAGE_DIR")
      local a; while IFS= read -r a; do [ -n "$a" ] && tags+=(--tag "app:$a"); done < <(jq -r '.apps[]' "$MANIFEST_FILE")
    fi
    local need; need=$(du -scB1 "${paths[@]}" 2>/dev/null | tail -1 | cut -f1)
    if [ "$(data_free_bytes)" -lt $(( need + need / 20 )) ] && [ "$FORCE" != 1 ]; then
      die "Espace insuffisant pour préparer l'export : $((need / 1048576)) Mo nécessaires."
    fi
    log "Chiffrement des données ($((need / 1048576)) Mo)…"
    export_mark phase encrypt "$need"
    RESTIC_OPTS=()
    RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD_FILE="$EXPORT_PWF" RESTIC_CACHE_DIR="$CACHE_DIR" rq init >/dev/null
    # --json : avancement lisible (1 point par seconde), converti en reperes @@EXPORT
    RESTIC_PROGRESS_FPS=1 RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD_FILE="$EXPORT_PWF" RESTIC_CACHE_DIR="$CACHE_DIR" \
      rq backup "${paths[@]}" --host "$(restic_host)" "${tags[@]}" --json \
      | jq --unbuffered -r 'select(.message_type == "status")
          | "@@EXPORT progress \(((.percent_done // 0) * 100) | floor) \(.bytes_done // 0) \(.total_bytes // 0)"' >&2
    created=$(jq -r .createdAt "$MANIFEST_FILE"); version=$(ryvie_version); host=$(hostname)
  else
    [ ${#TARGETS[@]} -eq 1 ] || die "Indiquez --live ou --target ID [--snapshot ID]."
    [ -z "$APP" ] || die "L'export d'une seule app se fait depuis l'état actuel (--live)."
    target_load "${TARGETS[0]}"; target_open; repo_require
    local snap; snap=$(resolve_snapshot "$SNAP_WANT"); [ -n "$snap" ] || die "Sauvegarde introuvable : $SNAP_WANT"
    local mtmp; mtmp=$(mktemp); fetch_manifest "$snap" "$mtmp" || die "Manifest absent de la sauvegarde."
    created=$(jq -r .createdAt "$mtmp"); version=$(jq -r .ryvie.version "$mtmp"); host=$(jq -r .hostname "$mtmp"); rm -f -- "$mtmp"
    local need; need=$( { rq stats "$snap" --mode raw-data --json 2>/dev/null || true; } | jq -r '.total_size // 0' 2>/dev/null | head -1)
    [[ "$need" =~ ^[0-9]+$ ]] || need=0   # pipefail : jamais "valeur + valeur de secours" sur deux lignes
    if [ "$need" -gt 0 ] && [ "$(data_free_bytes)" -lt $(( need + need / 20 )) ] && [ "$FORCE" != 1 ]; then
      die "Espace insuffisant pour préparer l'export : $((need / 1048576)) Mo nécessaires."
    fi
    log "Copie de la sauvegarde ${snap:0:8} ($((need / 1048576)) Mo)…"
    export_mark phase copy "$need"
    local src_repo="$RESTIC_REPOSITORY" src_pwf="$RESTIC_PASSWORD_FILE"
    RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD_FILE="$EXPORT_PWF" rq init --from-repo "$src_repo" --from-password-file "$src_pwf" --copy-chunker-params >/dev/null
    RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD_FILE="$EXPORT_PWF" rq copy --from-repo "$src_repo" --from-password-file "$src_pwf" "$snap" -q
  fi
  jq -n --arg c "$created" --arg v "$version" --arg h "$host" --arg app "$APP" \
    '{format:"ryviebackup", version:1, scope:(if $app == "" then "full" else "app" end), app:(if $app == "" then null else $app end),
      createdAt:$c, ryvieVersion:$v, hostname:$h}' >"$EXPORT_WORK/RYVIE-BACKUP.json"
  export_mark phase ready "$(du -sb "$EXPORT_WORK" 2>/dev/null | cut -f1)"
  if [ -z "$OUTPUT" ] || [ "$OUTPUT" = "-" ]; then
    tar -C "$EXPORT_WORK" -cf - RYVIE-BACKUP.json repo
  else
    tar -C "$EXPORT_WORK" -cf "$OUTPUT" RYVIE-BACKUP.json repo
    log "✅ Export écrit : $OUTPUT"
  fi
}

case "$CMD" in
  run)       cmd_run ;;
  export)          cmd_export ;;
  config-set)      cmd_config_set ;;
  secret-set)      cmd_secret_set ;;
  passwd)          cmd_passwd ;;
  target-delete)   cmd_target_delete ;;
  schedule-apply)  cmd_schedule_apply ;;
  usb-disks)       cmd_usb_disks ;;
  init)      cmd_init ;;
  test)      cmd_test ;;
  snapshots) cmd_snapshots ;;
  check)     cmd_check ;;
  forget)    cmd_forget ;;
  keygen)    cmd_keygen ;;
  unlock)    cmd_unlock ;;
  -h|--help|help) usage 0 ;;
  *) die "Commande inconnue : $CMD (run|init|test|snapshots|check|forget|keygen|unlock|export|config-set|secret-set|passwd|target-delete|schedule-apply|usb-disks)" ;;
esac
