#!/usr/bin/env bash
# End-to-end test of backup/puffer-save.sh: a real PufferPanel with a real Minecraft server, backed
# up by a real Backrest whose plan runs the script as hooks, the way bento does. Uses throwaway
# accounts, volumes and a local restic repo. By running it you accept the Minecraft EULA.
#
# Usage: scripts/test-backup.sh [pufferpanel image] [backrest image]
#        DOCKER=docker to use docker (default podman); needs curl + jq, 3 GB RAM and internet.
set -euo pipefail

pp_image="${1:-ghcr.io/rmonk/pufferpanel:latest-hardened}"
br_image="${2:-ghcr.io/rmonk/backrest:latest-hardened}"
d="${DOCKER:-podman}"
root="$(cd "$(dirname "$0")/.." && pwd)"
n="puffer-backup-$$"; pp="$n-pp"; br="$n-br"
base=http://127.0.0.1:18081; brurl=http://127.0.0.1:19899/v1.Backrest
tmp="$(mktemp -d)"; jar="$tmp/jar"
mc_version=1.21.8
servers=/var/lib/pufferpanel/servers

cleanup() {
  rc=$?
  if [ $rc -ne 0 ]; then
    echo "--- pufferpanel"; $d logs --tail 15 "$pp" 2>&1 || true
    echo "--- backrest"; $d logs --tail 25 "$br" 2>&1 || true
    echo "--- console"; console 0 2>/dev/null | tail -25 || true
  fi
  $d rm -f -t 2 "$pp" "$br" >/dev/null 2>&1 || true
  $d volume rm -f "$n-data" "$n-config" >/dev/null 2>&1 || true
  $d network rm "$n" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit $rc
}
trap cleanup EXIT
fail() { echo "test: FAIL $*"; exit 1; }
ok() { echo "test: ok   [${SECONDS}s] $*"; }

api() { curl -sSf -b "$jar" -X "$1" -H 'Content-Type: application/json' ${3:+-d "$3"} "$base$2"; }
login() { curl -sSf -o /dev/null -c "$jar" -H 'Content-Type: application/json' \
  -d '{"email":"admin@example.com","password":"admin-pass-123"}' "$base/auth/login"; }
console() { api GET "/api/servers/mc1/console?time=$1" | jq -r .logs | base64 -d | tr -d '\r'; }
epoch() { api GET '/api/servers/mc1/console?time=9000000000000000' | jq .epoch; }
say() { curl -sSf -b "$jar" -X POST --data-binary "$2" "$base/api/servers/$1/console"; }
wait_console() {  # <epoch> <regex> <seconds>
  for _ in $(seq "$3"); do console "$1" >"$tmp/out"; grep -qE "$2" "$tmp/out" && return 0; sleep 1; done
  return 1
}
# order of the save messages since <epoch>, e.g. "off saved on"
sequence() { console "$1" | sed -nE 's/.*\]: Automatic saving is now disabled.*/off/p; s/.*\]: Saved the game.*/saved/p; s/.*\]: Automatic saving is now enabled.*/on/p' | xargs; }
brapi() { curl -sS -X POST -H 'Content-Type: application/json' -d "$2" "$brurl/$1"; }
backup() { brapi Backup "{\"value\":\"$1\"}"; }
signal_java() {  # <signal>; fails if there is no java process
  $d exec "$pp" sh -c 'n=1; for p in /proc/[0-9]*; do case "$(cat $p/comm 2>/dev/null)" in java*) kill -'"$1"' ${p#/proc/} && n=0 ;; esac; done; exit $n'
}
snapshots() { brapi ListSnapshots "{\"repoId\":\"local\",\"planId\":\"$1\"}" | jq '.snapshots // [] | length'; }
setenv() {  # <password> [extra line]
  printf 'PUFFERPANEL_URL=http://%s:8080\nPUFFERPANEL_USER=backup@example.com\nPUFFERPANEL_PASSWORD="%s"\nPUFFER_SAVE_TIMEOUT=8\n%s\n' \
    "$pp" "$1" "${2:-}" | $d exec -i "$br" sh -c 'umask 077; cat >/config/pufferpanel/env'
}

# --- message matching for other server types (no server needed)
re="$(sed -n "s/.*grep -qE '\([^']*\)'; then/\1/p" "$root/backup/puffer-save.sh")"
[ -n "$re" ] || fail "cannot find the save message pattern in puffer-save.sh"
while IFS='|' read -r want line; do
  got=no; grep -qE "$re" <<<"$line" && got=yes
  [ "$got" = "$want" ] || fail "pattern: expected $want for: $line"
done <<'EOF'
yes|[17:21:58] [Server thread/INFO]: Saved the game
yes|[17:21:58] [Server thread/INFO]: Saved the world
yes|[27Dec2026 17:21:58.123] [Server thread/INFO] [minecraft/MinecraftServer]: Saved the game
yes|[17:21:58 INFO]: Saved the game
no|[17:21:58] [Server thread/INFO]: <bob> Saved the game
no|[17:21:58] [Server thread/INFO]: <bob> x]: Saved the game
no|[17:21:58] [Server thread/INFO]: [Not Secure] <bob> hi]: Saved the game
no|[17:21:58] [Server thread/INFO]: [bob: Saved the game]
no|[17:21:58] [Server thread/INFO]: Saving the game (this may take a moment!)
EOF
ok "save message pattern: vanilla, old, Forge, Paper match; chat does not"

# --- PufferPanel, Backrest, and a retention check of its own in parallel
$d network create "$n" >/dev/null
$d run -d --name "$pp" --network "$n" --cap-drop ALL --security-opt no-new-privileges \
  -e PUFFER_SECURITY_DISABLEUNSHARE=true -e PUFFER_DOCKER_DISALLOWHOST=false \
  -v "$n-config:/etc/pufferpanel" -v "$n-data:/var/lib/pufferpanel" \
  -p 127.0.0.1:18081:8080 "$pp_image" >/dev/null
$d run -d --name "$br" --network "$n" --security-opt label=disable \
  -v "$n-data:/userdata/pufferpanel_servers/_data:ro" -p 127.0.0.1:19899:9898 "$br_image" >/dev/null
$d exec "$br" mkdir -p /config/pufferpanel
$d exec -i "$br" sh -c 'cat >/config/pufferpanel/puffer-save.sh' <"$root/backup/puffer-save.sh"
for _ in $(seq 60); do curl -sf -o /dev/null "$base/" && curl -sf -o /dev/null http://127.0.0.1:19899/ && break; sleep 1; done

# 40 days of history: every 4 h for the last 2 days, daily before that.
$d exec -i -e RESTIC_PASSWORD=x "$br" sh -eu >"$tmp/retention" 2>&1 <<'EOF' &
mkdir /tmp/r; echo x >/tmp/r/f; restic -q -r /tmp/rr init
now=$(date +%s)
snap() { restic -q -r /tmp/rr backup --tag plan:t --time "$(date -d "@$1" '+%Y-%m-%d %H:%M:%S')" /tmp/r; }
i=0; while [ $i -lt 12 ]; do snap $((now - i * 14400)); i=$((i + 1)); done
i=2; while [ $i -lt 40 ]; do snap $((now - i * 86400)); i=$((i + 1)); done
restic -r /tmp/rr forget --keep-hourly 6 --keep-daily 7 --keep-weekly 4 -q
restic -r /tmp/rr snapshots --json
EOF
retention_pid=$!

$d exec "$pp" pufferpanel user add --admin --name admin --email admin@example.com --password admin-pass-123 >/dev/null
# Quotes, backslash and $ on purpose: the password must survive the env file, JSON and curl's config.
pw='b4ck"up\pa$s w'
$d exec "$pp" pufferpanel user add --name backup --email backup@example.com --password "$pw" >/dev/null
login
uid="$(api GET '/api/users?limit=100' | jq '.users[]|select(.email=="backup@example.com").id')"
api PUT "/api/users/$uid/perms" '{"scopes":["login"]}' >/dev/null

mc() { jq -nc --arg v "$mc_version" --arg port "$1" '{
  name:"mc", node:0, users:[], type:"minecraft-java", display:"Minecraft", data:{},
  install:[{type:"javadl",version:"21"},{type:"mojangdl",version:$v,target:"server.jar"},
    {type:"writefile",target:"eula.txt",text:"eula=true"},
    {type:"writefile",target:"server.properties",text:("server-port="+$port+"\nlevel-type=minecraft\\:flat\nview-distance=3\nspawn-protection=0\nonline-mode=false\n")}],
  run:{command:[{command:"java21 -Xmx1G -jar server.jar nogui"}],stop:"stop"}, environment:{type:"host"}}'; }
api PUT /api/servers/mc1 "$(mc 25565)" >/dev/null
api PUT /api/servers/mc2 "$(mc 25566)" >/dev/null      # stays stopped
perms='{"scopes":["server.view","server.status","server.console","server.console.send"]}'
for s in mc1 mc2; do api PUT "/api/servers/$s/user/backup@example.com" "$perms" >/dev/null; done
api POST /api/servers/mc1/install >/dev/null
for _ in $(seq 180); do [ "$(api GET /api/servers/mc1/status | jq .installing)" = false ] && break; sleep 1; done
api POST /api/servers/mc1/start >/dev/null
wait_console 0 'Done \([0-9.,]+s\)!' 150 || fail "Minecraft did not start"
ok "PufferPanel runs Minecraft $mc_version"

hooks='[{conditions:["CONDITION_SNAPSHOT_START"],onError:"ON_ERROR_FATAL",actionCommand:{command:"sh /config/pufferpanel/puffer-save.sh pre"}},
        {conditions:["CONDITION_SNAPSHOT_END","CONDITION_SNAPSHOT_ERROR"],onError:"ON_ERROR_FATAL",actionCommand:{command:"sh /config/pufferpanel/puffer-save.sh post"}}]'
D=/userdata/pufferpanel_servers/_data
brapi SetConfig "$(brapi GetConfig '{}' | jq -c '.instance="test"')" >/dev/null
brapi AddRepo '{"repo":{"id":"local","uri":"/tmp/repo","password":"x"}}' >/dev/null
brapi SetConfig "$(brapi GetConfig '{}' | jq -c --arg d "$D" ".plans=[
  {id:\"pufferpanel\",repo:\"local\",paths:[\$d],excludes:[\$d+\"/backups\",\$d+\"/binaries\",\$d+\"/cache\",\$d+\"/.cache\"],schedule:{disabled:true},
   retention:{policyTimeBucketed:{hourly:6,daily:7,weekly:4}},hooks:$hooks},
  {id:\"broken\",repo:\"local\",paths:[\"/does-not-exist\"],schedule:{disabled:true},hooks:$hooks}]")" \
  | jq -e '.plans|length==2' >/dev/null || fail "Backrest rejected the plans"

# --- 1. normal backup, with a marker block that only a flushed world contains
setenv "$pw"
say mc1 'forceload add 0 0'; say mc1 'setblock 1 -50 1 minecraft:diamond_block'; sleep 1
t="$(epoch)"; out="$(backup pufferpanel)"
[ "$(jq -r '.code // "ok"' <<<"$out")" = ok ] || fail "backup: $out"
wait_console "$t" 'Automatic saving is now enabled' 10 || fail "no save-on after the backup"
[ "$(sequence "$t")" = "off saved on" ] || fail "order was '$(sequence "$t")'"
[ "$(snapshots pufferpanel)" = 1 ] || fail "no snapshot"
ok "backup: save-off, flush, snapshot, save-on, in that order"

# --- 2. the backup itself fails
t="$(epoch)"; out="$(backup broken)"
[ "$(jq -r '.code // "ok"' <<<"$out")" != ok ] || fail "the broken plan did not fail"
wait_console "$t" 'Automatic saving is now enabled' 10 || fail "saving stayed off after a failed backup"
ok "failed backup: saving is back on"

# --- 3. the server hangs, so the save is never confirmed
signal_java STOP
t="$(epoch)"; out="$(backup pufferpanel)"
signal_java CONT
[ "$(jq -r '.code // "ok"' <<<"$out")" != ok ] || fail "a backup without a confirmed save went through"
[ "$(snapshots pufferpanel)" = 1 ] || fail "a snapshot was made without a confirmed save"
wait_console "$t" 'Automatic saving is now enabled' 20 || fail "saving stayed off after a hang"
ok "unconfirmed save: backup cancelled, saving is back on"

# --- 4. wrong password
setenv wrong; t="$(epoch)"; out="$(backup pufferpanel)"
[ "$(jq -r '.code // "ok"' <<<"$out")" != ok ] || fail "backup ran with a wrong password"
[ "$(snapshots pufferpanel)" = 1 ] && [ -z "$(sequence "$t")" ] || fail "wrong password still did something"
ok "wrong password: backup refused, server untouched"

# --- 5. a server the account can't see: the backup is kept but reported as failed
setenv "$pw"; api DELETE /api/servers/mc2/user/backup@example.com >/dev/null
sleep 1; out="$(backup pufferpanel)"
[ "$(jq -r '.code // "ok"' <<<"$out")" != ok ] || fail "missing access was not reported"
[ "$(snapshots pufferpanel)" = 2 ] || fail "missing access: expected a snapshot anyway"
setenv "$pw" 'PUFFER_IGNORE_SERVERS=mc2'
$d exec "$br" sh /config/pufferpanel/puffer-save.sh check >/dev/null || fail "ignore list not honoured, or check rejects a limited account that works"
api PUT /api/servers/mc1/user/backup@example.com '{"scopes":["server.view","server.status","server.console"]}' >/dev/null
if $d exec "$br" sh /config/pufferpanel/puffer-save.sh check >"$tmp/check"; then fail "check missed a lacking permission"; fi
grep -q 'mc1: missing server.console.send' "$tmp/check" || { cat "$tmp/check"; fail "check output"; }
ok "server without access: snapshot kept, failure reported; ignore list works"

# --- 6. safety net: PufferPanel's own scheduled save-on, with Backrest out of the picture
say mc1 save-off; t="$(epoch)"
api PUT /api/servers/mc1/tasks/resume-saving '{"name":"Resume saving","cronSchedule":"*/5 * * * * *","operations":[{"type":"stdin","command":"save-on"}]}' >/dev/null
wait_console "$t" 'Automatic saving is now enabled' 15 || fail "the scheduled save-on did not run"
api DELETE /api/servers/mc1/tasks/resume-saving >/dev/null
ok "scheduled save-on in PufferPanel works by itself"

# --- 7. restore the first snapshot and start a server from it
api POST /api/servers/mc1/stop >/dev/null
for _ in $(seq 40); do [ "$(api GET /api/servers/mc1/status | jq .running)" = false ] && break; sleep 1; done
$d exec -e RESTIC_PASSWORD=x "$br" sh -eu -c '
  restic -q -r /tmp/repo check --read-data
  first=$(restic -r /tmp/repo snapshots --tag plan:pufferpanel --compact | grep -E "^[0-9a-f]{8}" | head -n 1 | cut -c1-8)
  restic -q -r /tmp/repo restore "$first:'"$D"'" --target /tmp/restore
  test ! -e /tmp/restore/binaries; test -f /tmp/restore/pufferpanel.db'
$d exec "$pp" rm -rf "$servers/mc1"
$d exec "$br" tar -C /tmp/restore/servers -cf - mc1 | $d exec -i "$pp" tar -C "$servers" -xf -
t="$(epoch)"; api POST /api/servers/mc1/start >/dev/null
wait_console "$t" 'Done \([0-9.,]+s\)!' 90 || fail "the restored server did not start"
say mc1 'execute if block 1 -50 1 minecraft:diamond_block run say marker-found'
wait_console "$t" 'marker-found' 10 || fail "the restored world lacks the block placed before the backup"
ok "restore: repo check clean, server starts, last-second block is there"

# --- retention result
wait $retention_pid || { cat "$tmp/retention"; fail "retention run"; }
tail -n 1 "$tmp/retention" | jq -r '.[].time' | sort -r >"$tmp/kept"
kept="$(wc -l <"$tmp/kept")"; newest4h="$(head -n 6 "$tmp/kept" | tail -n 1)"
[ "$kept" -ge 13 ] && [ "$kept" -le 17 ] || { cat "$tmp/kept"; fail "retention kept $kept"; }
oldest="$(( ($(date +%s) - $(date -d "$(tail -n 1 "$tmp/kept")" +%s)) / 86400 ))"
ok "retention 6/7/4: 50 snapshots -> $kept, 6th newest $newest4h, oldest $oldest days"
echo "test: PASS"
