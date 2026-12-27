#!/bin/sh
# Pause and resume world saving on running Minecraft servers around a backup.
# Runs in the backrest container as a plan hook; needs only busybox sh and curl.
#
#   puffer-save.sh pre    save-off + save-all flush on each running server, wait for "Saved the game".
#                         On any failure: save-on everywhere, exit 1 (the hook then cancels the backup).
#   puffer-save.sh post   save-on on each running server. Safe to run twice or without a "pre".
#                         Exits 1 if a server could not be resumed or the account can't see it.
#   puffer-save.sh check  log in and show what "pre" would act on. Sends no commands.
#
# Servers are found by their definition files, so a new server is picked up by itself, and one the
# account has no access to is reported instead of silently skipped.
#
# Config file: $PUFFER_BACKUP_ENV, default /config/pufferpanel/env. KEY=value lines, read literally:
#   PUFFERPANEL_URL, PUFFERPANEL_USER (the account's email), PUFFERPANEL_PASSWORD
#   PUFFER_SERVERS_DIR     default /userdata/pufferpanel_servers/_data/servers
#   PUFFER_IGNORE_SERVERS  space-separated ids to leave alone (e.g. leftover definition files)
#   PUFFER_SAVE_TIMEOUT    seconds to wait for each server's save, default 180
set -u
umask 077

conf="${PUFFER_BACKUP_ENV:-/config/pufferpanel/env}"

log() { echo "puffer-save: $*"; }
die() { log "ERROR: $*"; exit 1; }

# setting <KEY> [default]: last KEY= line, with one pair of surrounding quotes removed
setting() {
  v="$(sed -n "s/^$1=//p" "$conf" | tr -d '\r' | tail -n 1)"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  printf '%s' "${v:-${2:-}}"
}

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Reads JSON, prints its "scopes" list as " a b c "
scopes_in() { printf ' %s ' "$(sed -n 's/.*"scopes":\[\([^]]*\)\].*/\1/p' | tr -d '"' | tr ',' ' ')"; }

# Secrets go to curl on stdin (-K -), so they never show up in the process list.
login() {
  body="{\"email\":\"$(json_escape "$user")\",\"password\":\"$(json_escape "$pass")\"}"
  reply="$(printf 'data = "%s"\n' "$(json_escape "$body")" \
    | curl -sS -m 20 -K - -i -H 'Content-Type: application/json' "$url/auth/login")" \
    || die "cannot reach PufferPanel at $url"
  token="$(printf '%s\n' "$reply" | tr -d '\r' | sed -n 's/^[Ss]et-[Cc]ookie: puffer_auth=\([^;]*\).*/\1/p' | head -n 1)"
  [ -n "$token" ] || die "login refused ($(printf '%s\n' "$reply" | head -n 1 | tr -d '\r')); 400: wrong password, or PUFFERPANEL_USER is not the account's email; 403: the account lacks the Login permission; 200: it has two-factor on"
  global="$(printf '%s\n' "$reply" | scopes_in)"
}

# api <curl args...> <path>: body on stdout, fails on HTTP >= 400
api() {
  for path; do :; done
  n=$#; i=1
  while [ $i -lt $n ]; do a="$1"; shift; set -- "$@" "$a"; i=$((i + 1)); done
  shift
  printf 'header = "Authorization: Bearer %s"\n' "$token" | curl -sS -f -m 30 -K - "$@" "$url$path"
}

logout() {
  [ -n "${token:-}" ] || return 0
  printf 'header = "Cookie: puffer_auth=%s"\n' "$token" \
    | curl -s -m 10 -K - -o /dev/null -X POST "$url/auth/logout" || true
}

command_to() { api -X POST --data-binary "$2" -o /dev/null "/api/servers/$1/console"; }

# Ids of all Minecraft (Java) servers on disk, minus the ignored ones.
minecraft_servers() {
  for f in "$dir"/*.json; do
    [ -f "$f" ] || continue
    grep -qE '"type": *"minecraft-java"' "$f" || continue
    id="$(basename "$f" .json)"
    case " $ignore " in *" $id "*) continue ;; esac
    printf '%s\n' "$id"
  done
}

# Sets $running and $denied.
survey() {
  running=""; denied=""
  [ -d "$dir" ] || die "$dir not found"
  for id in $(minecraft_servers); do
    if ! st="$(api "/api/servers/$id/status" 2>/dev/null)"; then denied="$denied $id"; continue; fi
    case "$st" in *'"running":true'*) running="$running $id" ;; esac
  done
  log "running:${running:- none}"
  [ -z "$denied" ] || log "WARNING: no access to:$denied (grant view, status, console and send-command, or add to PUFFER_IGNORE_SERVERS)"
}

resume() {
  rc=0
  for id in $running; do
    ok=""
    for wait in 0 3 10; do
      sleep $wait
      if command_to "$id" save-on; then ok=1; break; fi
    done
    if [ -n "$ok" ]; then log "$id: saving on"; else log "ERROR: $id: could not send save-on"; rc=1; fi
  done
  return $rc
}

# Console output since <epoch>, without colour codes.
console_since() {
  api "/api/servers/$1/console?time=$2" \
    | sed -n 's/.*"logs":"\([^"]*\)".*/\1/p' | base64 -d 2>/dev/null \
    | tr -d '\r' | sed 's/'"$(printf '\033')"'\[[0-9;]*[A-Za-z]//g'
}

pause() {
  id="$1"
  # The server's own clock, so only output from here on counts.
  epoch="$(api "/api/servers/$id/console?time=9000000000000000" | sed -n 's/.*"epoch":\([0-9]*\).*/\1/p')"
  [ -n "$epoch" ] || { log "ERROR: $id: cannot read the console"; return 1; }
  command_to "$id" save-off && command_to "$id" 'save-all flush' \
    || { log "ERROR: $id: cannot send commands"; return 1; }
  start="$(date +%s)"
  while :; do
    # "]: Saved the game" straight after the log prefix; chat ("]: <name> ...") can't match.
    # Before 1.13 the message is "Saved the world".
    if console_since "$id" "$epoch" | grep -qE '^\[[^<]*\]: Saved the (game|world)$'; then
      log "$id: saved and paused after $(($(date +%s) - start))s"; return 0
    fi
    [ $(($(date +%s) - start)) -lt "$timeout" ] || { log "ERROR: $id: save not confirmed within ${timeout}s"; return 1; }
    sleep 1
  done
}

[ $# -eq 1 ] || die "usage: puffer-save.sh pre|post|check"
[ -r "$conf" ] || die "cannot read $conf"
url="$(setting PUFFERPANEL_URL)"; url="${url%/}"
user="$(setting PUFFERPANEL_USER)"
pass="$(setting PUFFERPANEL_PASSWORD)"
dir="$(setting PUFFER_SERVERS_DIR /userdata/pufferpanel_servers/_data/servers)"
ignore="$(setting PUFFER_IGNORE_SERVERS)"
timeout="$(setting PUFFER_SAVE_TIMEOUT 180)"
[ -n "$url" ] && [ -n "$user" ] && [ -n "$pass" ] || die "PUFFERPANEL_URL, _USER and _PASSWORD must be set in $conf"

token=""
trap logout EXIT
case "$1" in
  pre)
    login; survey
    trap 'log "interrupted"; resume; exit 1' INT TERM
    for s in $running; do
      pause "$s" || { log "cancelling the backup, turning saving back on"; resume; exit 1; }
    done ;;
  post)
    login; survey
    resume || exit 1
    [ -z "$denied" ] || die "the backup was made, but these servers were not paused if they were running:$denied" ;;
  check)
    login; survey
    rc=0; [ -z "$denied" ] || rc=1
    case "$global" in *" admin "*) log "note: this account is a panel admin; view, status, console and send-command on the Minecraft servers are enough" ;; esac
    for id in $(minecraft_servers); do
      case " $denied " in *" $id "*) continue ;; esac
      scopes="$global$(api "/api/servers/$id?perms" | scopes_in)"
      missing=""
      for want in server.console server.console.send; do
        case "$scopes" in *" admin "*|*" $want "*) ;; *) missing="$missing $want" ;; esac
      done
      if [ -z "$missing" ]; then log "$id: permissions ok"; else log "ERROR: $id: missing$missing"; rc=1; fi
    done
    exit $rc ;;
  *) die "usage: puffer-save.sh pre|post|check" ;;
esac
