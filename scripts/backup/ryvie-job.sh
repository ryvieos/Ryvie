#!/usr/bin/env bash
# =============================================================================
# Ryvie — exécution des tâches longues de sauvegarde/restauration
# =============================================================================
# Le backend ne lance pas directement une sauvegarde ou une restauration : une
# restauration complète ARRÊTE le backend lui-même. Chaque tâche tourne donc
# dans une unité systemd transitoire, indépendante de PM2, et écrit son état
# dans /var/lib/ryvie-backup/jobs/<id>/ (lisible par le backend après redémarrage).
#
#   ryvie-job.sh start <id> [--password-stdin] -- <backup|restore> <commande> [args]
#   ryvie-job.sh run   <id|auto> [--password-file F] -- <backup|restore> <commande> [args]
#   ryvie-job.sh status <id>          état + fin du journal (JSON)
#   ryvie-job.sh list                 dernières tâches (JSON)
#   ryvie-job.sh cancel <id>          (sauvegardes uniquement)
#
# Commandes autorisées : backup run|check|forget, restore full|app|cleanup
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
LOG_TAG="job"
JOBS_DIR="${RYVIE_JOBS_DIR:-/var/lib/ryvie-backup/jobs}"
KEEP_JOBS=30

valid_job_id() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{5,63}$ ]]; }
job_dir() { printf '%s/%s' "$JOBS_DIR" "$1"; }

status_set() { # $1=id $2=json à fusionner
  local f; f="$(job_dir "$1")/status.json"
  local cur; cur=$(cat "$f" 2>/dev/null || echo '{}')
  jq -c --argjson add "$2" '. * $add' <<<"$cur" >"$f.tmp" && chmod 644 "$f.tmp" && mv -f "$f.tmp" "$f"
}

allowed_command() { # $1=script $2=commande
  case "$1 $2" in
    "backup run"|"backup check"|"backup forget"|"restore full"|"restore app"|"restore cleanup") return 0 ;;
    *) return 1 ;;
  esac
}

pid_alive() { [ -n "$1" ] && [ "$1" != null ] && kill -0 "$1" 2>/dev/null; }

# Une tâche marquée "running" dont le processus a disparu → "failed (interrompue)"
refresh_stale() {
  local id="$1" f st pid
  f="$(job_dir "$id")/status.json"; [ -f "$f" ] || return 0
  st=$(jq -r .state "$f"); pid=$(jq -r '.pid // empty' "$f")
  if [ "$st" = running ] && ! pid_alive "$pid"; then
    status_set "$id" "$(jq -nc --arg t "$(now_iso)" '{state:"failed", error:"Tâche interrompue (redémarrage ?)", endedAt:$t}')"
  elif [ "$st" = queued ]; then
    local created; created=$(jq -r '.createdAt // empty' "$f")
    [ "$(( $(date +%s) - $(date -d "${created:-now}" +%s) ))" -gt 120 ] \
      && status_set "$id" "$(jq -nc --arg t "$(now_iso)" '{state:"failed", error:"La tâche n a jamais démarré.", endedAt:$t}')"
  fi
  return 0
}

running_job() { # affiche l'id d'une tâche en cours, s'il y en a une
  [ -d "$JOBS_DIR" ] || return 0
  local d id
  for d in "$JOBS_DIR"/*/; do
    [ -f "$d/status.json" ] || continue
    id=$(basename "$d"); refresh_stale "$id"
    case "$(jq -r .state "$d/status.json")" in running|queued) echo "$id"; return 0 ;; esac
  done
  return 0
}

prune_jobs() {
  [ -d "$JOBS_DIR" ] || return 0
  local old
  # shellcheck disable=SC2012
  ls -1t "$JOBS_DIR" 2>/dev/null | tail -n +$((KEEP_JOBS + 1)) | while IFS= read -r old; do
    valid_job_id "$old" && rm -rf -- "${JOBS_DIR:?}/${old:?}"
  done
}

# Arguments affichables (sans chemin de mot de passe)
public_args() { [ $# -gt 0 ] || { echo '[]'; return; }; printf '%s\n' "$@" | jq -Rsc 'split("\n")[:-1] | map(select(test("^/run/ryvie-backup/") | not))'; }

cmd_start() {
  local id="$1"; shift
  valid_job_id "$id" || die "Identifiant de tâche invalide."
  local pw_stdin=0
  [ "${1:-}" = --password-stdin ] && { pw_stdin=1; shift; }
  [ "${1:-}" = -- ] || die "Usage : start <id> [--password-stdin] -- <backup|restore> <commande> [args]"; shift
  local script="${1:-}" sub="${2:-}"
  allowed_command "$script" "$sub" || die "Tâche non autorisée : $script $sub"
  local cur; cur=$(running_job)
  [ -z "$cur" ] || die "Une tâche est déjà en cours ($cur)."
  local d; d=$(job_dir "$id"); [ -e "$d/status.json" ] && die "Tâche déjà existante : $id"
  mkdir -p "$d"; chmod 755 "$JOBS_DIR" "$d"
  local -a extra=()
  if [ "$pw_stdin" = 1 ]; then
    local pf; pf=$(read_secret_stdin); extra=(--password-file "$pf")
  fi
  status_set "$id" "$(jq -nc --arg id "$id" --arg s "$script" --arg c "$sub" --argjson a "$(public_args "${@:3}")" --arg t "$(now_iso)" \
    '{id:$id, script:$s, command:$c, args:$a, state:"queued", createdAt:$t}')"
  if command -v systemd-run >/dev/null 2>&1 && [ -z "${RYVIE_JOB_NO_SYSTEMD:-}" ]; then
    systemd-run --quiet --unit="ryvie-job-$id" --collect --no-block \
      --property=KillMode=mixed --property=TimeoutStopSec=120 \
      "$SCRIPT_DIR/ryvie-job.sh" run "$id" "${extra[@]}" -- "$@" \
      || { status_set "$id" '{"state":"failed","error":"Lancement impossible"}'; die "Lancement de la tâche impossible."; }
  else
    setsid nohup "$SCRIPT_DIR/ryvie-job.sh" run "$id" "${extra[@]}" -- "$@" >/dev/null 2>&1 < /dev/null &
  fi
  jq -nc --arg id "$id" '{ok:true, id:$id}'
}

cmd_run() {
  local id="$1"; shift
  if [ "$id" = auto ]; then id="sched-$(date +%Y%m%d-%H%M%S)"; fi
  valid_job_id "$id" || die "Identifiant de tâche invalide."
  local pf=""
  if [ "${1:-}" = --password-file ]; then pf="${2:?}"; shift 2; fi
  [ "${1:-}" = -- ] || die "Usage : run <id> [--password-file F] -- <backup|restore> <commande> [args]"; shift
  local script="${1:-}" sub="${2:-}"; shift 2
  allowed_command "$script" "$sub" || die "Tâche non autorisée : $script $sub"
  local d; d=$(job_dir "$id"); mkdir -p "$d"; chmod 755 "$JOBS_DIR" "$d"
  [ -f "$d/status.json" ] || status_set "$id" "$(jq -nc --arg id "$id" --arg s "$script" --arg c "$sub" --argjson a "$(public_args "$@")" --arg t "$(now_iso)" \
    '{id:$id, script:$s, command:$c, args:$a, createdAt:$t, scheduled:true}')"
  status_set "$id" "$(jq -nc --argjson pid "$$" --arg t "$(now_iso)" '{state:"running", pid:$pid, startedAt:$t}')"
  : >"$d/log"; chmod 644 "$d/log"
  local -a args=("$sub" "$@")
  [ -n "$pf" ] && args+=(--password-file "$pf")
  local rc=0
  bash "$SCRIPT_DIR/ryvie-$script.sh" "${args[@]}" </dev/null >"$d/result.out" 2>"$d/log" || rc=$?
  [ -n "$pf" ] && rm -f -- "$pf"
  local result; result=$(grep -E '^\{' "$d/result.out" 2>/dev/null | tail -1 | jq -c . 2>/dev/null || echo null)
  [ -n "$result" ] || result=null
  local err=""; [ "$rc" = 0 ] || err=$(grep -E '❌' "$d/log" | tail -1 | sed 's/^.*❌ //')
  status_set "$id" "$(jq -nc --argjson rc "$rc" --argjson r "$result" --arg t "$(now_iso)" --arg e "$err" \
    '{state:(if $rc == 0 then "succeeded" elif $rc == 2 then "partial" else "failed" end), exitCode:$rc, result:$r, endedAt:$t}
     + (if $e != "" then {error:$e} else {} end)')"
  chmod 644 "$d/result.out" 2>/dev/null || true
  prune_jobs
  return "$rc"
}

cmd_status() {
  local id="$1"; valid_job_id "$id" || die "Identifiant de tâche invalide."
  local d; d=$(job_dir "$id"); [ -f "$d/status.json" ] || die "Tâche inconnue : $id"
  refresh_stale "$id"
  jq -c --arg log "$(tail -n 60 "$d/log" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g')" '. + {logTail:$log}' "$d/status.json"
}

cmd_list() {
  local out='[]' d id
  if [ -d "$JOBS_DIR" ]; then
    # shellcheck disable=SC2012
    for id in $(ls -1t "$JOBS_DIR" 2>/dev/null | head -n "$KEEP_JOBS"); do
      d="$JOBS_DIR/$id"; [ -f "$d/status.json" ] || continue
      refresh_stale "$id"
      out=$(jq -c --slurpfile s "$d/status.json" '. + [$s[0] | del(.pid)]' <<<"$out")
    done
  fi
  printf '%s\n' "$out"
}

cmd_cancel() {
  local id="$1"; valid_job_id "$id" || die "Identifiant de tâche invalide."
  local f; f="$(job_dir "$id")/status.json"; [ -f "$f" ] || die "Tâche inconnue."
  [ "$(jq -r .script "$f")" = backup ] || die "Une restauration ne peut pas être interrompue (risque d'état incohérent)."
  systemctl stop "ryvie-job-$id" 2>/dev/null || { local pid; pid=$(jq -r '.pid // empty' "$f"); pid_alive "$pid" && kill "$pid"; } || true
  status_set "$id" "$(jq -nc --arg t "$(now_iso)" '{state:"cancelled", endedAt:$t}')"
  jq -nc '{ok:true}'
}

require_root; require_cmds jq
mkdir -p "$JOBS_DIR"; chmod 755 "$JOBS_DIR"
CMD="${1:-}"; shift || true
case "$CMD" in
  start)  cmd_start "$@" ;;
  run)    cmd_run "$@" ;;
  status) cmd_status "${1:-}" ;;
  list)   cmd_list ;;
  cancel) cmd_cancel "${1:-}" ;;
  *) die "Usage : ryvie-job.sh start|run|status|list|cancel" ;;
esac
