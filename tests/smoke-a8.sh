#!/usr/bin/env bash
# tests/smoke-a8.sh: tests/smoke.sh's A8 (no secret in the journal, the container log or podman inspect) counts the
# journal of the current broker run only. EMQX 5.8.9 logged the password of a client that connected while the broker
# stopped; A8 searched the whole emqx.service journal, so one such line failed every later smoke test and rolled back
# every scripts/upgrade.sh until the journal rotated.
#
# The window starts when the current emqx.service invocation started, or at --since (install.sh and upgrade.sh pass
# the moment they started) when that is earlier; a password of an earlier run is a WARN. When systemd cannot say when
# the run started, the whole journal counts, as before.
#
# This drives the real tests/smoke.sh (--no-mqtt: A5/A6/A10 need client containers) against stand-ins for podman,
# systemctl, journalctl and curl. The journal stand-in keeps a timestamp per line and honours --since/--until the way
# journalctl does. No container is created and no network call leaves the host.
#
#   tests/smoke-a8.sh [name-filter]
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/.." && pwd -P)
FILTER=${1:-}
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/emqx-smoke-a8.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
npass=0 nfail=0
FAILED=()

die_t() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
has() { [[ $1 == *"$2"* ]] || die_t "${3:-output} lacks [$2] in:"$'\n'"$1"; }
hasnt() { [[ $1 != *"$2"* ]] || die_t "${3:-output} must not contain [$2] in:"$'\n'"$1"; }

# The current broker run started at RUN (systemd's InactiveExitTimestamp); journal lines get times around it.
RUN_TEXT='Mon 2026-12-28 09:00:00.000000 UTC'
RUN=$(date -u -d '2026-12-28 09:00:00 UTC' +%s)
MQTT_PW=dummy-mqtt-pw-7Hq2
DASH_PW=dummy-dash-pw-K9x4

# ---- stand-ins ------------------------------------------------------------------------------
write_stubs() {
  local bin=$1
  mkdir -p "$bin"
  cat >"$bin/podman" <<'PODMAN'
#!/usr/bin/env bash
set -u
cmd=${1:-}; shift || true
case $cmd in
  inspect)
    fmt=''
    while (($#)); do
      case $1 in
        --format | -f) fmt=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ -z $fmt ]]; then
      # A8 reads the whole inspect output.
      printf '[{"Name": "woow-emqx", "Config": {"Env": ["%s"]}}]\n' "${SMOKE_INSPECT_ENV:-EMQX_NODE__NAME=emqx@127.0.0.1}"
    fi
    if [[ $fmt == *.Mounts* ]]; then echo false; fi
    if [[ $fmt == *State.Status* ]]; then echo "running|hc|healthy|2026-12-28T09:00:00Z"; fi
    exit 0 ;;
  port)
    printf '1883/tcp -> 127.0.0.1:1883\n8883/tcp -> 127.0.0.1:8883\n8083/tcp -> 127.0.0.1:8083\n8084/tcp -> 127.0.0.1:8084\n18083/tcp -> 127.0.0.1:18083\n'
    exit 0 ;;
  secret)
    name=${*: -1}
    case $name in
      woow-emqx-dashboard-password) printf '%s\n' "$SMOKE_DASH_PW" ;;
      woow-emqx-mqtt-password) printf '%s\n' "$SMOKE_MQTT_PW" ;;
    esac
    exit 0 ;;
  exec)
    if [[ ${2:-} == test ]]; then exit 1; fi   # A0: no Home Assistant import marker
    echo '400 emqx'; exit 0 ;;
  logs)
    [[ -n ${SMOKE_LOG_LINE:-} ]] && printf '%s\n' "$SMOKE_LOG_LINE"
    exit 0 ;;
  *) exit 0 ;;
esac
PODMAN
  cat >"$bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
set -u
[[ ${1:-} == --user ]] || exit 99
shift
cmd=${1:-}; shift || true
case $cmd in
  is-active) exit 0 ;;
  show)
    # show -p InactiveExitTimestamp --value --timestamp=us+utc emqx.service
    [[ " $* " == *" -p InactiveExitTimestamp "* && " $* " == *" --timestamp=us+utc "* ]] || exit 0
    printf '%s\n' "${SMOKE_RUN_START-}" ;;
  *) exit 0 ;;
esac
SYSTEMCTL
  # journalctl: $SMOKE_JOURNAL holds "<microseconds since the epoch> <message>" lines; --since/--until take "@S.U"
  # (the form tests/smoke.sh uses) and are inclusive, as in journalctl. -o cat prints the message only.
  cat >"$bin/journalctl" <<'JOURNALCTL'
#!/usr/bin/env bash
set -u
since='' until=''
to_us() { local s=${1#@} frac=000000; [[ $s == *.* ]] && frac="${s#*.}000000"; printf '%s%s' "${s%%.*}" "${frac:0:6}"; }
while (($#)); do
  case $1 in
    --since) since=$(to_us "$2"); shift ;;
    --until) until=$(to_us "$2"); shift ;;
  esac
  shift
done
printf '%s\n' "${since:-none} ${until:-none}" >>"$SMOKE_JOURNAL.calls"
[[ -f $SMOKE_JOURNAL ]] || exit 0
while IFS=' ' read -r t msg; do
  [[ -n $since ]] && ((10#$t < 10#$since)) && continue
  [[ -n $until ]] && ((10#$t > 10#$until)) && continue
  printf '%s\n' "$msg"
done <"$SMOKE_JOURNAL"
JOURNALCTL
  cat >"$bin/curl" <<'CURL'
#!/usr/bin/env bash
set -u
file='' url=''
for a in "$@"; do
  case $a in
    @*) file=${a#@} ;;
    http://*) url=$a ;;
  esac
done
case $file in
  *login.json) printf '200' ;;
  *default.json) printf '401' ;;
  *)
    case $url in
      */mqtt) printf '101' ;;
      */status | */status/ | */api/v5/status | */api/v5/status/ | */api/v5/prometheus/stats | */api-docs) printf '404' ;;
      */) printf '200' ;;
      *) printf '000' ;;
    esac ;;
esac
CURL
  chmod +x "$bin/podman" "$bin/systemctl" "$bin/journalctl" "$bin/curl"
}

write_env_file() {
  mkdir -p "$1/.config/emqx"
  cat >"$1/.config/emqx/emqx.env" <<'ENVF'
EMQX_LOG__CONSOLE__LEVEL=warning
WOOW_EMQX_BIND=127.0.0.1
WOOW_EMQX_PORT_MQTT=1883
WOOW_EMQX_PORT_MQTTS=8883
WOOW_EMQX_PORT_WS=8083
WOOW_EMQX_PORT_WSS=8084
WOOW_EMQX_PORT_DASHBOARD=18083
WOOW_EMQX_MQTT_USER=woow
WOOW_EMQX_NGROK=0
WOOW_EMQX_NGROK_REMOTE_ADDR=
ENVF
}

# line <seconds relative to RUN> <message>: append a journal line
line() { local rel=$1; printf '%s %s\n' "$(((RUN + rel) * 1000000))" "$2" >>"$SMOKE_JOURNAL"; }
# leak_line <password>: what EMQX 5.8.9 logged (shortened), with that password
leak_line() {
  printf "[error] msg: failed_to_execute, reason: badarg, failed_call: {emqx_authn_chains,authenticate,[#{password => <<\"%s\">>, username => <<\"woow\">>}]}" "$1"
}
smoke() { if OUT=$("$REPO/tests/smoke.sh" --no-mqtt "$@" 2>&1); then RC=0; else RC=$?; fi; }
no_secret_in_output() {
  hasnt "$OUT" "$MQTT_PW" "smoke output (the MQTT password)"
  hasnt "$OUT" "$DASH_PW" "smoke output (the dashboard password)"
}

# ---- scenarios ------------------------------------------------------------------------------

# The finding: a client's password from a stop of an earlier run. A8 used to fail on it (every later upgrade rolled
# back); now it is a WARN and A8 passes.
t_a_password_of_an_earlier_run_is_a_warning_not_a_failure() {
  line -3600 'Started Woow EMQX MQTT broker.'
  line -120 "$(leak_line "$MQTT_PW")"
  line 1 'Started Woow EMQX MQTT broker.'
  smoke
  ((RC == 0)) || die_t "an earlier run's line must not fail the smoke test (rc $RC):"$'\n'"$OUT"
  has "$OUT" "PASS A8 no secret in the emqx.service journal since 2026-12-28 09:00:00 UTC"
  has "$OUT" "WARN A8 a password appears in the emqx.service journal of an earlier broker run"
  hasnt "$OUT" "FAIL A8"
  no_secret_in_output
}

# The current run logs the password: still a failure.
t_a_password_of_the_current_run_fails() {
  line -120 'Stopping Woow EMQX MQTT broker...'
  line 30 "$(leak_line "$MQTT_PW")"
  smoke
  ((RC != 0)) || die_t "a password in the current run must fail the smoke test"
  has "$OUT" "FAIL A8 the MQTT password appears in podman inspect, the emqx.service journal since 2026-12-28 09:00:00 UTC or the container log"
  hasnt "$OUT" "WARN A8 a password appears in the emqx.service journal of an earlier broker run"
  no_secret_in_output
}

# upgrade.sh started before the restart it caused: a password logged while that restart stopped the old broker (before
# the new run began) counts, because --since is earlier than the run start.
t_since_before_the_run_start_counts_the_restart_of_this_upgrade() {
  line -3600 "$(leak_line other-old-password)"
  line -5 "$(leak_line "$MQTT_PW")"
  smoke --since "$((RUN - 60)).250000"
  ((RC != 0)) || die_t "a password logged during this upgrade's restart must fail"
  has "$OUT" "FAIL A8 the MQTT password appears in podman inspect, the emqx.service journal since 2026-12-28 08:59:00 UTC"
  grep -qx "$(((RUN - 60) * 1000000 + 250000)) none" "$SMOKE_JOURNAL.calls" \
    || die_t "journalctl was not asked for the lines since --since; calls:"$'\n'"$(cat "$SMOKE_JOURNAL.calls")"
}

# --since after the run start (an install.sh run that restarted nothing): the whole current run still counts.
t_since_after_the_run_start_keeps_the_whole_current_run() {
  line 30 "$(leak_line "$MQTT_PW")"
  smoke --since "$((RUN + 600))"
  ((RC != 0)) || die_t "a password logged earlier in the current run must fail even with a later --since"
  has "$OUT" "FAIL A8 the MQTT password appears in podman inspect, the emqx.service journal since 2026-12-28 09:00:00 UTC"
}

# The same window for the dashboard password: earlier run = WARN, current run = FAIL.
t_the_dashboard_password_follows_the_same_window() {
  line -60 "dashboard $DASH_PW"
  smoke
  ((RC == 0)) || die_t "an earlier run's dashboard password must not fail (rc $RC):"$'\n'"$OUT"
  has "$OUT" "WARN A8 a password appears in the emqx.service journal of an earlier broker run"
  line 60 "dashboard $DASH_PW"
  smoke
  ((RC != 0)) || die_t "a dashboard password in the current run must fail"
  has "$OUT" "FAIL A8 the dashboard password appears in the emqx.service journal since 2026-12-28 09:00:00 UTC or the container log"
  no_secret_in_output
}

# systemd cannot say when the run started: the whole journal counts, as before the change.
t_an_unknown_run_start_counts_the_whole_journal() {
  export SMOKE_RUN_START=''
  line -3600 "$(leak_line "$MQTT_PW")"
  smoke --since "$((RUN - 60))"
  ((RC != 0)) || die_t "without a run start the whole journal must count"
  has "$OUT" "FAIL A8 the MQTT password appears in podman inspect, the whole emqx.service journal (the start of the current broker run is unknown) or the container log"
  grep -qx 'none none' "$SMOKE_JOURNAL.calls" || die_t "journalctl was not asked for the whole journal"
}

# The container log and podman inspect are the current container's and always count.
t_the_container_log_and_podman_inspect_still_count() {
  export SMOKE_LOG_LINE="client password $MQTT_PW"
  smoke
  ((RC != 0)) || die_t "a password in the container log must fail"
  has "$OUT" "FAIL A8 the MQTT password appears in podman inspect"
  unset SMOKE_LOG_LINE
  export SMOKE_INSPECT_ENV="SOME_VAR=$MQTT_PW"
  smoke
  ((RC != 0)) || die_t "a password in podman inspect must fail"
  has "$OUT" "FAIL A8 the MQTT password appears in podman inspect"
  no_secret_in_output
}

# A clean journal: A8 passes and names its window; nothing is warned.
t_a_clean_journal_passes() {
  line -60 'Stopping Woow EMQX MQTT broker...'
  line 5 'Started Woow EMQX MQTT broker.'
  smoke
  ((RC == 0)) || die_t "a clean broker must pass (rc $RC):"$'\n'"$OUT"
  has "$OUT" "PASS A8 no secret in the emqx.service journal since 2026-12-28 09:00:00 UTC, the container log or (for the MQTT password) podman inspect"
  hasnt "$OUT" "WARN A8 a password"
  grep -qx "$((RUN * 1000000)) none" "$SMOKE_JOURNAL.calls" || die_t "the window must start at the run start"
}

t_a_bad_since_value_is_refused() {
  smoke --since yesterday
  ((RC != 0)) || die_t "--since yesterday must be refused"
  has "$OUT" "--since yesterday: expected seconds since the epoch"
  smoke --since
  ((RC != 0)) || die_t "--since without a value must be refused"
  has "$OUT" "--since needs a time in seconds since the epoch"
}

# install.sh and upgrade.sh take the time before they change anything and hand it to the smoke test.
# shellcheck disable=SC2016 # the scripts' literal code is searched for
t_install_and_upgrade_pass_the_moment_they_started() {
  local f first started
  for f in scripts/install.sh scripts/upgrade.sh; do
    started=$(grep -nx 'started=$(date +%s.%6N)' "$REPO/$f" | cut -d: -f1)
    first=$(grep -nE '^ql_preflight ' "$REPO/$f" | cut -d: -f1)
    if [[ -z $started || -z $first ]] || ((started > first)); then
      die_t "$f: no started=\$(date +%s.%6N) before ql_preflight"
    fi
    grep -qF '"$REPO/tests/smoke.sh" --since "$started"' "$REPO/$f" || die_t "$f does not pass --since \"\$started\" to tests/smoke.sh"
  done
}

run() {
  local t=$1 log rc
  [[ -z $FILTER || $t == *"$FILTER"* ]] || return 0
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    mkdir -p "$T/home/.config" "$T/bin"
    write_stubs "$T/bin"
    write_env_file "$T/home"
    export HOME=$T/home
    export PATH="$T/bin:$PATH"
    export QL_POLL_INTERVAL=0.05
    export SMOKE_JOURNAL=$T/journal SMOKE_RUN_START=$RUN_TEXT SMOKE_MQTT_PW=$MQTT_PW SMOKE_DASH_PW=$DASH_PW
    unset SMOKE_LOG_LINE SMOKE_INSPECT_ENV
    : >"$SMOKE_JOURNAL"
    "$t"
  ) >"$log" 2>&1
  rc=$?
  if ((rc == 0)); then
    npass=$((npass + 1))
    printf 'ok    %s\n' "$t"
  else
    nfail=$((nfail + 1))
    FAILED+=("$t")
    printf 'FAIL  %s\n' "$t"
    tail -n 40 "$log" | sed 's/^/      | /'
  fi
}

for t in $(declare -F | sed -n 's/^declare -f \(t_.*\)$/\1/p'); do run "$t"; done
printf '\n%d passed, %d failed\n' "$npass" "$nfail"
((nfail == 0)) || { printf 'failed: %s\n' "${FAILED[*]}"; exit 1; }
