#!/usr/bin/env bash
# tests/stop-listeners.sh: the MQTT listeners are stopped before the broker stops. EMQX 5.8.9 closes its listeners
# last when it shuts down and logs the password of a client that authenticates in that window; tests/smoke.sh's A8
# then failed and scripts/upgrade.sh rolled back.
#
#   - scripts/common.sh app_stop_listeners (the rollback of scripts/upgrade.sh uses it) makes the call the unit's
#     ExecStop= makes, is bounded (a podman exec that hangs, even one that ignores SIGTERM, is given up after 20 s and
#     killed 5 s later), never fatal (a failing call only warns, also under set -e) and silent when the broker does
#     not run;
#   - scripts/upgrade.sh stops the listeners before its rollback restarts the saved units.
# The unit side (one ExecStop=, its place in the generated emqx.service, the time budget) is in tests/dryrun.local.sh.
#
# podman is a stand-in on PATH: no container is created and no unit is touched. Two tests wait for the time bound
# (about 20 s and 25 s).
#
#   tests/stop-listeners.sh [name-filter]
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/.." && pwd -P)
FILTER=${1:-}
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/emqx-stop-listeners.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
npass=0 nfail=0
FAILED=()

die_t() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
has() { [[ $1 == *"$2"* ]] || die_t "${3:-output} lacks [$2] in:"$'\n'"$1"; }
hasnt() { [[ $1 != *"$2"* ]] || die_t "${3:-output} must not contain [$2] in:"$'\n'"$1"; }

# write_podman_stub <dir>: STUB_RUNNING (true | false | none = no such container) answers `podman container inspect`;
# STUB_EXEC (ok | fail | hang | ignore-term) decides what `podman exec` does. Every call is appended to $STUB_CALLS.
write_podman_stub() {
  mkdir -p "$1"
  cat >"$1/podman" <<'PODMAN'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >>"$STUB_CALLS"
case ${1:-} in
  container)
    [[ ${STUB_RUNNING:-true} == none ]] && { echo 'Error: no such container woow-emqx' >&2; exit 125; }
    printf '%s\n' "${STUB_RUNNING:-true}" ;;
  exec)
    case ${STUB_EXEC:-ok} in
      ok) echo "[{'tcp:default',ok},{'ws:default',ok}]" ;;
      fail) echo "Node 'emqx@127.0.0.1' not responding to pings." >&2; exit 1 ;;
      hang) exec sleep 300 ;;
      ignore-term) trap '' TERM; sleep 300 ;;
    esac ;;
esac
PODMAN
  chmod +x "$1/podman"
}

# call_helper: app_stop_listeners from scripts/common.sh, sourced the way the scripts source it, under set -euo
# pipefail like scripts/upgrade.sh. Prints the helper's log, then "after rc=<n>" from the line that follows the call.
call_helper() {
  (
    set -euo pipefail
    # shellcheck source=../scripts/lib/quadlet-lib.sh
    . "$REPO/scripts/lib/quadlet-lib.sh"
    # shellcheck source=../scripts/common.sh
    . "$REPO/scripts/common.sh"
    export QL_LOG_PREFIX=upgrade.sh
    app_stop_listeners
    echo "after rc=$?"
  ) 2>&1
}

unit_eval() { sed -nE 's|^ExecStop=-/usr/bin/timeout --kill-after=5 20 /usr/bin/podman exec woow-emqx /opt/emqx/bin/emqx eval "(.*)"$|\1|p' "$REPO/quadlet/emqx.container"; }

# ---- tests ------------------------------------------------------------------------------------

# The unit's stop path and the helper make the same call, with the same bound.
# shellcheck disable=SC2016 # the helper's literal command line is searched for
t_the_unit_and_the_helper_make_the_same_call() {
  local unit_call helper_call
  unit_call=$(unit_eval)
  [[ -n $unit_call ]] || die_t "quadlet/emqx.container has no ExecStop= of the expected shape"
  # shellcheck source=../scripts/common.sh
  helper_call=$(. "$REPO/scripts/common.sh"; printf '%s' "$EMQX_STOP_LISTENERS_EVAL")
  [[ $helper_call == "$unit_call" ]] || die_t "different calls: unit [$unit_call], scripts/common.sh [$helper_call]"
  grep -qF 'timeout --kill-after=5 20 podman exec woow-emqx /opt/emqx/bin/emqx eval "$EMQX_STOP_LISTENERS_EVAL"' \
    "$REPO/scripts/common.sh" || die_t "app_stop_listeners does not use the unit's bound (timeout --kill-after=5 20)"
}

# A running broker: one podman exec with exactly that call, an info line, return 0.
t_a_running_broker_gets_its_listeners_stopped() {
  export STUB_RUNNING=true STUB_EXEC=ok
  OUT=$(call_helper)
  has "$OUT" "upgrade.sh: stopped the MQTT listeners of woow-emqx first"
  has "$OUT" "after rc=0"
  local want
  want="exec woow-emqx /opt/emqx/bin/emqx eval $(unit_eval)"
  grep -qxF -- "$want" "$STUB_CALLS" || die_t "podman exec was not called with the unit's call; calls:"$'\n'"$(cat "$STUB_CALLS")"
}

# A call that fails (the node does not answer) only warns: the restart goes on.
t_a_failing_call_warns_and_the_caller_goes_on() {
  export STUB_RUNNING=true STUB_EXEC=fail
  OUT=$(call_helper)
  has "$OUT" "upgrade.sh: WARNING: could not stop the MQTT listeners of woow-emqx first (continuing with the restart)"
  has "$OUT" "after rc=0"
  hasnt "$OUT" "not responding to pings" "the helper's log (podman's own output is not shown)"
}

# A call that hangs is given up after 20 s.
t_a_hanging_call_is_given_up_after_20_s() {
  export STUB_RUNNING=true STUB_EXEC=hang
  local t0=$SECONDS took
  OUT=$(call_helper)
  took=$((SECONDS - t0))
  has "$OUT" "could not stop the MQTT listeners of woow-emqx first"
  has "$OUT" "after rc=0"
  ((took >= 19 && took <= 30)) || die_t "the helper returned after ${took}s, want about 20s"
}

# A call that ignores SIGTERM is killed 5 s after that.
t_a_call_that_ignores_sigterm_is_killed_5_s_later() {
  export STUB_RUNNING=true STUB_EXEC=ignore-term
  local t0=$SECONDS took
  OUT=$(call_helper)
  took=$((SECONDS - t0))
  has "$OUT" "could not stop the MQTT listeners of woow-emqx first"
  has "$OUT" "after rc=0"
  ((took >= 24 && took <= 35)) || die_t "the helper returned after ${took}s, want about 25s"
}

# No running broker (stopped, or no container at all): nothing to stop, no exec, no message.
t_no_running_broker_means_no_call_and_no_message() {
  local state
  for state in false none; do
    : >"$STUB_CALLS"
    export STUB_RUNNING=$state STUB_EXEC=fail
    OUT=$(call_helper)
    [[ $OUT == 'after rc=0' ]] || die_t "STUB_RUNNING=$state: unexpected output:"$'\n'"$OUT"
    if grep -q '^exec ' "$STUB_CALLS"; then die_t "STUB_RUNNING=$state: podman exec was called"; fi
  done
}

# scripts/upgrade.sh: the rollback stops the listeners after it put the saved units back and before it restarts them
# (the saved units can predate the unit's own listener stop).
# shellcheck disable=SC2016 # upgrade.sh's literal code is searched for
t_upgrade_rollback_stops_the_listeners_before_its_restart() {
  local restore stop restart
  restore=$(grep -n 'app_snapshot_restore "\$snap/units"' "$REPO/scripts/upgrade.sh" | cut -d: -f1)
  stop=$(grep -nx 'app_stop_listeners' "$REPO/scripts/upgrade.sh" | cut -d: -f1)
  restart=$(grep -n 'systemctl --user restart "\${units\[@\]}"' "$REPO/scripts/upgrade.sh" | cut -d: -f1)
  [[ -n $restore && -n $stop && -n $restart ]] || die_t "upgrade.sh: restore=${restore:-none} stop=${stop:-none} restart=${restart:-none}"
  ((restore < stop && stop < restart)) || die_t "upgrade.sh order: restore line $restore, listener stop line $stop, restart line $restart"
  [[ $(grep -c 'app_stop_listeners' "$REPO/scripts/upgrade.sh") == 1 ]] || die_t "upgrade.sh calls app_stop_listeners more than once"
}

run() {
  local t=$1 log rc
  [[ -z $FILTER || $t == *"$FILTER"* ]] || return 0
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    mkdir -p "$T/home" "$T/bin"
    write_podman_stub "$T/bin"
    export HOME=$T/home STUB_CALLS=$T/calls
    : >"$STUB_CALLS"
    export PATH="$T/bin:$PATH"
    unset STUB_RUNNING STUB_EXEC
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
