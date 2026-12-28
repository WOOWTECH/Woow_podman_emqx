#!/usr/bin/env bash
# tests/smoke.sh: post-install checks for Woow EMQX, run on the host where it is installed (install.sh
# and upgrade.sh call it too). Read-only apart from throwaway MQTT client containers
# (eclipse-mosquitto, pinned) and a retained test message that is cleared again.
#
#   tests/smoke.sh [--quick] [--no-mqtt] [--skip-dashboard-login] [--since T]
#
#   --quick                units, health, published ports, dashboard login and entrance routes
#   --no-mqtt               skip the MQTT client checks (hosts that cannot pull the client image)
#   --skip-dashboard-login  skip A4's login attempts. For a cutover run with
#                           --keep-dashboard-password: the admin password was deliberately left as
#                           whatever the legacy deployment had, which this script has no way to know
#                           (EMQX stores it hashed in the data volume, never in plaintext), so a
#                           login with the *generated* woow-emqx-dashboard-password secret is expected
#                           to fail and is not a sign the cutover is broken. Dashboard reachability is
#                           still proved earlier, by install.sh's own http wait and by A1/A2 here.
#   --since T               A8 also counts the emqx.service journal since T (seconds since the epoch, a fraction
#                           allowed: date +%s.%6N) when T is before the current broker run started. install.sh
#                           and upgrade.sh pass the moment they started, so a password logged while they
#                           restarted the broker still fails A8.
#
# A8 counts the journal of the current broker run only (from the start of the current emqx.service invocation, or from
# --since when that is earlier). A password that an earlier run wrote to the journal stays there until the journal
# rotates (EMQX 5.8.9 logged it when a client connected while a unit without the listener stop stopped the broker);
# it is reported as a WARN, so that it cannot fail every later smoke test and roll back every upgrade.
#
# A Home Assistant import (the Cockpit's) leaves the marker woow-ha-import.json in the data volume: its Dashboard
# accounts, authentication, ACL file and MQTT accounts are then Home Assistant's on purpose, so A4 and A5/A6/A10 are
# reported as WARN instead of being checked against this package's own settings (see A0 below).
#
# Secrets are read with `podman secret inspect --showsecret` into variables and compared in-process;
# nothing secret is printed, and passwords reach curl and the MQTT clients through 0600 files.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=../scripts/lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=../scripts/common.sh
. "$REPO/scripts/common.sh"
export QL_LOG_PREFIX=smoke
MOSQUITTO_IMAGE=docker.io/library/eclipse-mosquitto:2.0.22@sha256:212f89e1eaeb2c322d6441b64396e3346026674db8fa9c27beac293405c32b3c

# epoch_us <seconds since the epoch, a fraction allowed>: the same moment in microseconds since the epoch
epoch_us() {
  [[ $1 =~ ^([0-9]{1,11})(\.([0-9]+))?$ ]] || return 1
  local frac="${BASH_REMATCH[3]}000000"
  printf '%s%s' "${BASH_REMATCH[1]}" "${frac:0:6}"
}
# run_start_us: when the current run of emqx.service began (the unit left the inactive state), in microseconds since
# the epoch; empty when systemd cannot say (the unit never ran)
run_start_us() {
  local ts
  ts=$(systemctl --user show -p InactiveExitTimestamp --value --timestamp=us+utc emqx.service 2>/dev/null) || return 0
  [[ -n $ts && $ts != n/a ]] || return 0
  date -u -d "$ts" +%s%6N 2>/dev/null || true
}

quick=0 mqtt=1 skip_dash_login=0 since_us=''
while (($#)); do
  case $1 in
    --quick) quick=1 ;;
    --no-mqtt) mqtt=0 ;;
    --skip-dashboard-login) skip_dash_login=1 ;;
    --since)
      (($# >= 2)) || ql_die "--since needs a time in seconds since the epoch"
      since_us=$(epoch_us "$2") || ql_die "--since $2: expected seconds since the epoch, for example from date +%s.%6N"
      shift ;;
    -h | --help) sed -n '2,32p' "$0"; exit 0 ;;
    *) ql_die "unknown option $1 (see --help)" ;;
  esac
  shift
done

npass=0 nfail=0 nwarn=0
pass() { printf 'PASS %s\n' "$*"; npass=$((npass + 1)); }
fail() { printf 'FAIL %s\n' "$*"; nfail=$((nfail + 1)); }
warn() { printf 'WARN %s\n' "$*"; nwarn=$((nwarn + 1)); }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/emqx-smoke.XXXXXX")
chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

[[ -f $ENV_FILE ]] || ql_die "$ENV_FILE not found; is EMQX installed?"
app_env_load
bind=$(ql_env_get WOOW_EMQX_BIND)
host=$(app_local_host "$bind")
dash=$(ql_env_get WOOW_EMQX_PORT_DASHBOARD)
mqtt_user=$(ql_env_get WOOW_EMQX_MQTT_USER)
with_ngrok=$(ql_env_get WOOW_EMQX_NGROK 0)

# A1 units
if systemctl --user is-active --quiet emqx.service; then pass "A1 emqx.service is active"; else fail "A1 emqx.service is not active"; fi
if systemctl --user is-active --quiet emqx-entrance.service; then pass "A1 emqx-entrance.service is active"; else fail "A1 emqx-entrance.service is not active"; fi
if [[ $with_ngrok == 1 ]]; then
  if systemctl --user is-active --quiet emqx-ngrok.service; then pass "A1 emqx-ngrok.service is active"; else fail "A1 emqx-ngrok.service is not active"; fi
fi

# A2 health (the podman health timer runs under Quadlet)
if ql_wait_container_healthy woow-emqx 180 2>/dev/null; then pass "A2 woow-emqx is healthy"; else fail "A2 woow-emqx is not healthy"; fi
if ql_wait_container_healthy woow-emqx-entrance 90 2>/dev/null; then pass "A2 woow-emqx-entrance is healthy"; else fail "A2 woow-emqx-entrance is not healthy"; fi

# A3 exactly the five configured ports, on the configured address
ports=$(podman port woow-emqx 2>/dev/null || true)
nports=$(grep -c . <<<"$ports" || true)
bad=''
for spec in MQTT:1883 MQTTS:8883 WS:8083 WSS:8084 DASHBOARD:18083; do
  hp=$(ql_env_get "WOOW_EMQX_PORT_${spec%%:*}")
  line=$(grep -E "^${spec#*:}/tcp -> " <<<"$ports" || true)
  if [[ $bind == all ]]; then
    re="-> (0\.0\.0\.0|\[::\]|::):$hp\$"
    [[ $line =~ $re ]] || bad+=" ${spec#*:}"
  else
    [[ $line == "${spec#*:}/tcp -> $bind:$hp" ]] || bad+=" ${spec#*:}"
  fi
done
if [[ -z $bad && $nports == 5 ]]; then pass "A3 five ports published on ${bind}"; else fail "A3 published ports differ from the settings (container ports:${bad:- count $nports})"; fi

# A0 who owns the access settings: the Cockpit's Home Assistant import leaves a marker in the data volume. Its Dashboard
# accounts, authentication, ACL file and MQTT accounts are then Home Assistant's, on purpose (the same as restoring a Home
# Assistant backup on Home Assistant OS): A4 (login with the generated password), A5 (anonymous refused), A6 (this
# package's MQTT user) and A10 (other users' topics denied) check what this package installed and would fail every
# upgrade (upgrade.sh rolls back on a failing smoke test). They are said, not failed. Reachability, health, ports and
# the entrance (A1-A3, A7-A9) still count.
imported=0
if podman exec woow-emqx test -e /opt/emqx/data/woow-ha-import.json >/dev/null 2>&1; then imported=1; fi

# A4 dashboard login with the generated password; the well-known default is rejected
json_str() { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; printf '"%s"' "$s"; }
login() { curl -s -o /dev/null -w '%{http_code}' -m 10 -H 'Content-Type: application/json' --data @"$1" "http://$host:$dash/api/v5/login" 2>/dev/null || true; }
dash_pw=''
if ((imported)); then
  warn "A4 dashboard login skipped: this broker's Dashboard accounts come from a Home Assistant import (marker woow-ha-import.json in the data volume); reachability was already proved by A1/A2/A9"
elif ((skip_dash_login)); then
  warn "A4 dashboard login skipped (--skip-dashboard-login): the admin password was intentionally kept from the legacy deployment and this script cannot know it; reachability was already proved by A1/A2 and by install.sh's own wait"
else
  dash_pw=$(app_secret_read woow-emqx-dashboard-password || true)
  if [[ -z $dash_pw ]]; then
    fail "A4 secret woow-emqx-dashboard-password is missing"
  else
    (umask 077 && printf '{"username":"admin","password":%s}' "$(json_str "$dash_pw")" >"$TMP/login.json")
    printf '{"username":"admin","password":"public"}' >"$TMP/default.json"
    code=$(login "$TMP/login.json")
    if [[ $code == 200 ]]; then
      pass "A4 dashboard login with the generated password"
    else
      fail "A4 dashboard login returned HTTP $code (on an adopted volume the admin password predates the secret; see README)"
    fi
    code=$(login "$TMP/default.json")
    if [[ $code == 401 ]]; then pass "A4 admin/public is rejected"; else fail "A4 admin/public returned HTTP $code, want 401"; fi
    rm -f "$TMP/login.json"
  fi
fi

# A9: dashboard and MQTT-over-WebSocket share the published HTTP port. The
# private status and scrape endpoints must not be reachable through it.
gateway="http://$host:$dash"
code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 "$gateway/" || true)
if [[ $code == 200 ]]; then pass "A9 dashboard entrance answers HTTP 200"; else fail "A9 dashboard entrance returned HTTP $code"; fi
blocked=''
for path in /status /status/ /api/v5/status /api/v5/status/ /api/v5/prometheus/stats /api-docs; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 "$gateway$path" || true)
  [[ $code == 404 ]] || blocked+=" $path:$code"
done
if [[ -z $blocked ]]; then pass "A9 private endpoints return 404"; else fail "A9 private endpoints exposed:$blocked"; fi
code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H 'Sec-WebSocket-Protocol: mqtt' \
  "$gateway/mqtt" || true)
if [[ $code == 101 ]]; then pass "A9 MQTT WebSocket upgrade through /mqtt"; else fail "A9 MQTT WebSocket upgrade returned HTTP $code"; fi

if ((quick)); then
  printf '%s passed, %s failed, %s warnings (quick)\n' "$npass" "$nfail" "$nwarn"
  ((nfail == 0))
  exit
fi

mqtt_pw=$(app_secret_read woow-emqx-mqtt-password || true)
if ((imported)); then
  warn "A5/A6/A10 MQTT access checks skipped: this broker's authentication and ACL come from a Home Assistant import (marker woow-ha-import.json in the data volume)"
elif ((mqtt)); then
  run_client() { podman run --rm --pull=missing --network woow_emqx_network "$@" "$MOSQUITTO_IMAGE" "${cmd[@]}"; }
  # A5 anonymous MQTT is refused: THE key check of this repo
  cmd=(mosquitto_pub -h woow-emqx -p 1883 -t woow/smoke/anon -m x -q 1)
  # EMQX 5.8.9 answers an empty username with CONNACK code 4, "bad user name or password", not
  # code 5 "not authorised" - verified against this repo's pinned broker and mosquitto 2.0.22 on
  # a rehearsal host, where a wrong password gives the identical message. Accept either wording: an
  # anonymous client that is ACCEPTED is still a FAIL above, so this only classifies the refusal.
  if out=$(run_client 2>&1); then
    fail "A5 an anonymous MQTT client was accepted"
  elif grep -qiE 'not authori|bad user name or password' <<<"$out"; then
    pass "A5 anonymous MQTT is refused ($(grep -oiE 'not authori[sz]ed|bad user name or password' <<<"$out" | head -n1))"
  else
    fail "A5 anonymous publish failed for another reason: $(tail -n1 <<<"$out")"
  fi
  # A6 authenticated round trip through a retained message (no timing race), then cleared
  if [[ -z $mqtt_pw ]]; then
    fail "A6 secret woow-emqx-mqtt-password is missing"
  else
    mkdir -m 700 "$TMP/cfg"
    for c in mosquitto_pub mosquitto_sub; do
      (umask 077 && printf -- '-u %s\n-P %s\n' "$mqtt_user" "$mqtt_pw" >"$TMP/cfg/$c")
    done
    topic=woow/smoke/$$-$RANDOM msg=hello-$$
    auth=(-e XDG_CONFIG_HOME=/cfg -v "$TMP/cfg:/cfg:ro")
    cmd=(mosquitto_pub -h woow-emqx -p 1883 -t "$topic" -m "$msg" -r -q 1)
    if run_client "${auth[@]}" >/dev/null 2>&1; then
      cmd=(mosquitto_sub -h woow-emqx -p 1883 -t "$topic" -C 1 -W 20)
      got=$(run_client "${auth[@]}" 2>/dev/null || true)
      if [[ $got == "$msg" ]]; then pass "A6 authenticated publish/subscribe as $mqtt_user"; else fail "A6 subscriber did not receive the test message"; fi
      cmd=(mosquitto_pub -h woow-emqx -p 1883 -t "$topic" -r -n -q 1)
      run_client "${auth[@]}" >/dev/null 2>&1 || warn "A6 could not clear the retained test message on $topic"
      # Mosquitto can return exit 0 after the broker rejects SUBSCRIBE. Check
      # the broker's denial message, not the client's exit status.
      cmd=(mosquitto_sub -d -h woow-emqx -p 1883 -t 'another-user/#' -C 1 -W 5)
      denied=$(run_client "${auth[@]}" 2>&1 || true)
      if grep -q 'All subscription requests were denied' <<<"$denied"; then
        pass "A10 cross-user topic subscription is denied"
      else
        fail "A10 cross-user topic subscription was not explicitly denied"
      fi
    else
      fail "A6 authenticated publish as $mqtt_user was refused"
    fi
    rm -rf "$TMP/cfg"
  fi
else
  warn "A5/A6 MQTT client checks skipped (--no-mqtt)"
fi

# A7 the bootstrap CSV is private to the broker, base.hocon is mounted read-only
perm=$(podman exec woow-emqx stat -c '%a %U' /opt/emqx/etc/woow-mqtt-bootstrap.csv 2>/dev/null || true)
if [[ $perm == '400 emqx' ]]; then pass "A7 bootstrap CSV is 0400 emqx"; else fail "A7 bootstrap CSV is '${perm:-missing}', want '400 emqx'"; fi
rw=$(podman inspect --format '{{range .Mounts}}{{if eq .Destination "/opt/emqx/etc/base.hocon"}}{{.RW}}{{end}}{{end}}' woow-emqx 2>/dev/null || true)
if [[ $rw == false ]]; then pass "A7 base.hocon is mounted read-only"; else fail "A7 base.hocon mount RW=${rw:-missing}"; fi

# A8 secret hygiene: compared in-process, nothing is printed. The journal part is the current broker run (see the
# header): from the start of the current emqx.service invocation, or from --since when that is earlier. When systemd
# cannot say when the run started, the whole journal counts.
inspect=$(podman inspect woow-emqx 2>/dev/null || true)
logs=$(podman logs --tail 2000 woow-emqx 2>&1 || true)
win_us=$(run_start_us)
if [[ -n $win_us && -n $since_us ]] && ((10#$since_us < 10#$win_us)); then win_us=$since_us; fi
older=''
if [[ -n $win_us ]]; then
  win_arg="@$((10#$win_us / 1000000)).$(printf '%06d' $((10#$win_us % 1000000)))"
  window="the emqx.service journal since $(date -u -d "@$((10#$win_us / 1000000))" '+%F %T') UTC"
  journal=$(journalctl --user -u emqx.service -o cat --no-pager --since "$win_arg" 2>/dev/null || true)
  older=$(journalctl --user -u emqx.service -o cat --no-pager --until "$win_arg" 2>/dev/null || true)
else
  window="the whole emqx.service journal (the start of the current broker run is unknown)"
  journal=$(journalctl --user -u emqx.service -o cat --no-pager 2>/dev/null || true)
fi
leak=0
if [[ -n $mqtt_pw && ( $inspect == *"$mqtt_pw"* || $journal == *"$mqtt_pw"* || $logs == *"$mqtt_pw"* ) ]]; then
  fail "A8 the MQTT password appears in podman inspect, $window or the container log"
  leak=1
fi
if [[ -n $dash_pw && ( $journal == *"$dash_pw"* || $logs == *"$dash_pw"* ) ]]; then
  fail "A8 the dashboard password appears in $window or the container log"
  leak=1
fi
if [[ -n $dash_pw && $inspect == *"$dash_pw"* ]]; then
  warn "A8 podman inspect shows the env-type dashboard secret (podman behaviour; it is only read on first boot)"
fi
if [[ -n $older ]] && { [[ -n $mqtt_pw && $older == *"$mqtt_pw"* ]] || [[ -n $dash_pw && $older == *"$dash_pw"* ]]; }; then
  warn "A8 a password appears in the emqx.service journal of an earlier broker run (not counted; it stays there until the journal rotates, see README)"
fi
((leak)) || pass "A8 no secret in $window, the container log or (for the MQTT password) podman inspect"
unset dash_pw mqtt_pw inspect journal logs older

if [[ $with_ngrok == 1 ]]; then
  if "$REPO/scripts/ngrok-url.sh" >/dev/null 2>&1; then pass "ngrok tunnel reported its address"; else warn "ngrok tunnel has not reported an address yet"; fi
fi

printf '%s passed, %s failed, %s warnings\n' "$npass" "$nfail" "$nwarn"
((nfail == 0))
