#!/usr/bin/env bash
# tests/stop-listeners.sh: the MQTT listeners are stopped before the broker stops. EMQX 5.8.9 closes its listeners
# last when it shuts down and logs the password of a client that authenticates in that window; tests/smoke.sh's A8
# then failed and scripts/upgrade.sh rolled back.
#
#   - scripts/common.sh: app_stop_listeners makes the call the unit's ExecStop= makes, is bounded (a podman exec that
#     hangs, even one that ignores SIGTERM, is given up after 20 s and killed 5 s later), never fatal (a failing call
#     only warns, also under set -e), silent when the broker does not run, and only says what it would do under
#     QL_DRY_RUN=1; app_listeners_back opens the listeners again when the broker that ran before a failed stop or
#     restart still runs (and stays out of the way when that broker is gone or was replaced); app_broker_id;
#   - every place where a package script stops or restarts the broker calls app_stop_listeners shortly before (the
#     installed unit can be older than the unit's own listener stop): the cold backup that scripts/upgrade.sh --cold
#     takes before it installs the new units, a cold restore, an uninstall, the rollback of scripts/upgrade.sh, the
#     cutover and the rollback of scripts/migrate-legacy.sh; where the broker must go on serving after a failed stop or
#     restart, app_listeners_back follows it;
#   - scripts/upgrade.sh --cold starts the broker only under the new units: the cold backup leaves it stopped
#     (--leave-stopped), the new images are pulled before, and a hook starts the units again if the upgrade ends before
#     its install started them;
#   - scripts/uninstall.sh, run for real against the stand-ins: it stops the listeners only when its unit stop stops
#     this package's broker (app_unit_broker_id), and gives them back when that broker still runs after the stop; a
#     container named woow-emqx that no unit of this package runs (a compose-era broker) keeps its listeners, with or
#     without --purge; --purge deletes nothing while this package's broker still runs;
#   - scripts/migrate-legacy.sh --rollback, run for real against the stand-ins: the same guard before its unit stop (a
#     woow-emqx that no unit of this package runs keeps its listeners when the rollback stops on it), a broker that its
#     unit stop leaves running is removed with them still stopped, and one that the rollback leaves running when it
#     stops gets them back.
# The unit side (one ExecStop=, its place in the generated emqx.service, the time budget) is in tests/dryrun.local.sh.
#
# podman and systemctl are stand-ins on PATH: no container is created and no unit or user manager is touched. Two
# tests wait for the time bound (about 20 s and 25 s).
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

# write_podman_stub <dir>: STUB_RUNNING (true | false | none = no such container), STUB_ID (default cid-1) and
# STUB_LABEL (the container's PODMAN_SYSTEMD_UNIT label, default emqx.service; none = no label) answer `podman
# container inspect` and `podman inspect`; once the systemctl stand-in carried out a stop ($STUB_CALLS.stopped), the
# container no longer runs, and `podman container exists` no longer finds it (Quadlet runs it with --rm); after `podman
# rm` ($STUB_CALLS.removed) it is gone. A name listed in STUB_FOREIGN is another running container without a Quadlet
# label (ID cid-<name>) that no stop of the stand-ins touches. STUB_EXEC (ok | partial | fail | hang | ignore-term)
# decides what `podman exec` does. `podman volume|network|secret exists` find nothing; `podman --version` says 4.9.3.
# Every call is appended to $STUB_CALLS.
write_podman_stub() {
  mkdir -p "$1"
  cat >"$1/podman" <<'PODMAN'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >>"$STUB_CALLS"
name=${!#}
case ${1:-} in
  --version) echo 'podman version 4.9.3' ;;
  container | inspect)
    if [[ " ${STUB_FOREIGN:-} " == *" $name "* ]]; then
      [[ ${2:-} == exists ]] && exit 0
      if [[ $* == *PODMAN_SYSTEMD_UNIT* ]]; then echo '<no value>'; elif [[ $* == *'.Id'* ]]; then echo "true cid-$name"; else echo true; fi
      exit 0
    fi
    if [[ ${2:-} == exists ]]; then
      [[ ${STUB_RUNNING:-true} != none && ! -e $STUB_CALLS.stopped && ! -e $STUB_CALLS.removed ]]
      exit
    fi
    [[ ${STUB_RUNNING:-true} == none || -e $STUB_CALLS.removed ]] && { echo 'Error: no such container woow-emqx' >&2; exit 125; }
    running=${STUB_RUNNING:-true}
    [[ ! -e $STUB_CALLS.stopped ]] || running=false
    if [[ $* == *PODMAN_SYSTEMD_UNIT* ]]; then
      if [[ ${STUB_LABEL:-emqx.service} == none ]]; then echo '<no value>'; else printf '%s\n' "${STUB_LABEL:-emqx.service}"; fi
    elif [[ $* == *'.Id'* ]]; then
      printf '%s %s\n' "$running" "${STUB_ID:-cid-1}"
    else
      printf '%s\n' "$running"
    fi ;;
  exec)
    case ${STUB_EXEC:-ok} in
      ok) echo "[{'tcp:default',ok},{'ws:default',ok}]" ;;
      partial) echo "[{'tcp:default',ok},{'ws:default',{error,{failed_to_start,\"ws:default(0.0.0.0:8083) : eaddrinuse\"}}}]" ;;
      fail) echo "Node 'emqx@127.0.0.1' not responding to pings." >&2; exit 1 ;;
      hang) exec sleep 300 ;;
      ignore-term) trap '' TERM; sleep 300 ;;
    esac ;;
  rm) : >"$STUB_CALLS.removed" ;;
  volume | network | secret) exit 1 ;;
esac
PODMAN
  chmod +x "$1/podman"
}

# write_systemctl_stub <dir>: a stand-in for `systemctl --user` (no user manager is ever reached). STUB_UNIT_ACTIVE
# (active | inactive) answers is-active; show -p LoadState says loaded while the unit's Quadlet file is installed in
# $HOME/.config/containers/systemd; STUB_STOP (ok | fail | noop) decides what a stop does: ok stops the broker
# container (see write_podman_stub), fail exits 1 and leaves it running, noop exits 0 and leaves it running. Every call
# is appended to $STUB_CALLS.
write_systemctl_stub() {
  mkdir -p "$1"
  cat >"$1/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
set -u
printf 'systemctl %s\n' "$*" >>"$STUB_CALLS"
[[ ${1:-} == --user ]] || { echo "stand-in: systemctl without --user: $*" >&2; exit 99; }
shift
case ${1:-} in
  is-active) [[ ${STUB_UNIT_ACTIVE:-active} == active ]]; exit ;;
  show)
    unit=${!#}
    if [[ -f $HOME/.config/containers/systemd/${unit%.service}.container ]]; then echo loaded; else echo not-found; fi
    exit 0 ;;
  stop)
    case ${STUB_STOP:-ok} in
      ok) : >"$STUB_CALLS.stopped" ;;
      fail) echo "Job for ${!#} failed." >&2; exit 1 ;;
    esac
    exit 0 ;;
esac
exit 0
SYSTEMCTL
  chmod +x "$1/systemctl"
}

# helper <shell code>: run the code after sourcing scripts/common.sh the way the scripts source it, under set -euo
# pipefail like the scripts. Prints the helpers' log, then "after rc=<n>" from the line that follows the code.
helper() {
  (
    set -euo pipefail
    # shellcheck source=../scripts/lib/quadlet-lib.sh
    . "$REPO/scripts/lib/quadlet-lib.sh"
    # shellcheck source=../scripts/common.sh
    . "$REPO/scripts/common.sh"
    export QL_LOG_PREFIX=upgrade.sh
    rc=0
    eval "$1" || rc=$?
    echo "after rc=$rc"
  ) 2>&1
}
call_helper() { helper app_stop_listeners; }

# installed_units: what an install leaves for scripts/uninstall.sh: emqx.container in the Quadlet directory and in this
# package's manifest
installed_units() {
  local q=$HOME/.config/containers/systemd s=$HOME/.local/state/woow-quadlet/emqx
  mkdir -p "$q" "$s"
  printf '[Container]\nContainerName=woow-emqx\n' >"$q/emqx.container"
  sha256sum "$q/emqx.container" >"$s/manifest"
}
# uninstall [options]: the real scripts/uninstall.sh against the stand-ins; prints its log, then "rc=<n>"
uninstall() { local rc=0; "$REPO/scripts/uninstall.sh" "$@" 2>&1 || rc=$?; echo "rc=$rc"; }
# migrated: what a cutover of scripts/migrate-legacy.sh leaves for its --rollback: the units installed, the migration
# state (status cutover). The suffix is empty and the backup holds no rollback copy, so the rollback stops with an error
# once it reaches the restore of the legacy container (after the units and the Quadlet leftovers are gone).
migrated() {
  installed_units
  printf 'STATUS=cutover\nSUFFIX=\nBACKUP=%s\n' "$HOME/backup-of-the-attempt" >"$HOME/.local/state/woow-quadlet/emqx/migration.state"
}
# rollback [options]: the real scripts/migrate-legacy.sh --rollback --yes against the stand-ins (its preflight finds a
# stand-in Quadlet generator); prints its log, then "rc=<n>"
rollback() {
  local rc=0
  printf '#!/bin/sh\n' >"$HOME/quadlet" && chmod +x "$HOME/quadlet"
  QL_QUADLET_BIN=$HOME/quadlet QL_USER_GENERATOR=$HOME/quadlet "$REPO/scripts/migrate-legacy.sh" --rollback --yes "$@" 2>&1 || rc=$?
  echo "rc=$rc"
}
NO_RESTORE='neither the renamed container nor a rollback copy in'
stop_eval_calls() { grep -cF "exec woow-emqx /opt/emqx/bin/emqx eval $(unit_eval)" "$STUB_CALLS" || true; }
start_eval_calls() { grep -cF "exec woow-emqx /opt/emqx/bin/emqx eval $(start_eval)" "$STUB_CALLS" || true; }
# line_in_calls <fixed string>: the number of the first line of $STUB_CALLS that holds it (empty when none)
line_in_calls() { grep -nF -- "$1" "$STUB_CALLS" | head -n 1 | cut -d: -f1; }
# ordered <n>...: every argument is a number, each one smaller than the next
ordered() {
  local p=0 n
  for n; do
    [[ $n =~ ^[0-9]+$ ]] || return 1
    ((p < n)) || return 1
    p=$n
  done
}

unit_eval() { sed -nE 's|^ExecStop=-/usr/bin/timeout --kill-after=5 20 /usr/bin/podman exec woow-emqx /opt/emqx/bin/emqx eval "(.*)"$|\1|p' "$REPO/quadlet/emqx.container"; }
start_eval() { (. "$REPO/scripts/common.sh"; printf '%s' "$EMQX_START_LISTENERS_EVAL"); }
execs() { grep '^exec ' "$STUB_CALLS" || true; }

# line_of <file> <fixed string> [nth]: the line number of the nth line (default the first) that holds the string
line_of() { grep -nF -- "$2" "$REPO/$1" | sed -n "${3:-1}p" | cut -d: -f1; }
# in_order <file> <fixed string>...: each string's first line comes after the previous one's
in_order() {
  local f=$1 prev=0 prev_s='' s n
  shift
  for s in "$@"; do
    n=$(line_of "$f" "$s")
    [[ -n $n ]] || die_t "$f has no line with [$s]"
    ((n > prev)) || die_t "$f: [$s] (line $n) must come after [$prev_s] (line $prev)"
    prev=$n prev_s=$s
  done
}

# ---- the helpers --------------------------------------------------------------------------------

# The unit's stop path and the helper make the same call, with the same bound.
# shellcheck disable=SC2016 # the helper's literal command line is searched for
t_the_unit_and_the_helper_make_the_same_call() {
  local unit_call helper_call
  unit_call=$(unit_eval)
  [[ -n $unit_call ]] || die_t "quadlet/emqx.container has no ExecStop= of the expected shape"
  # shellcheck source=../scripts/common.sh
  helper_call=$(. "$REPO/scripts/common.sh"; printf '%s' "$EMQX_STOP_LISTENERS_EVAL")
  [[ $helper_call == "$unit_call" ]] || die_t "different calls: unit [$unit_call], scripts/common.sh [$helper_call]"
  grep -qF '_app_emqx_eval() { timeout --kill-after=5 20 podman exec "$1" /opt/emqx/bin/emqx eval "$2" 2>&1; }' \
    "$REPO/scripts/common.sh" || die_t "_app_emqx_eval does not use the unit's bound (timeout --kill-after=5 20)"
  [[ $(grep -c '_app_emqx_eval "$c" "$EMQX_\(STOP\|START\)_LISTENERS_EVAL"' "$REPO/scripts/common.sh") == 2 ]] \
    || die_t "app_stop_listeners and app_listeners_back must both make their call through _app_emqx_eval"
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

# The container is a parameter (scripts/migrate-legacy.sh stops the legacy container).
t_the_container_is_a_parameter() {
  export STUB_RUNNING=true STUB_EXEC=ok
  OUT=$(helper 'app_stop_listeners woow-emqx-legacy-x')
  has "$OUT" "stopped the MQTT listeners of woow-emqx-legacy-x first"
  [[ $(execs) == "exec woow-emqx-legacy-x /opt/emqx/bin/emqx eval $(unit_eval)" ]] \
    || die_t "unexpected podman exec calls:"$'\n'"$(execs)"
}

# A call that fails (the node does not answer) only warns: the stop goes on.
t_a_failing_call_warns_and_the_caller_goes_on() {
  export STUB_RUNNING=true STUB_EXEC=fail
  OUT=$(call_helper)
  has "$OUT" "upgrade.sh: WARNING: could not stop the MQTT listeners of woow-emqx first (the stop goes on)"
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
    [[ -z $(execs) ]] || die_t "STUB_RUNNING=$state: podman exec was called"
  done
}

# --dry-run (uninstall.sh): it says what it would do and calls nothing.
t_a_dry_run_only_says_what_it_would_do() {
  export STUB_RUNNING=true STUB_EXEC=ok QL_DRY_RUN=1
  OUT=$(call_helper)
  has "$OUT" "upgrade.sh: [dry-run] would stop the MQTT listeners of woow-emqx first"
  has "$OUT" "after rc=0"
  [[ -z $(execs) ]] || die_t "podman exec was called under QL_DRY_RUN=1"
}

# app_broker_id: the ID while the container runs, nothing when it is stopped or missing, never fatal.
# shellcheck disable=SC2016 # code for helper, expanded there
t_the_broker_id_is_known_only_while_it_runs() {
  export STUB_RUNNING=true STUB_ID=cid-77
  OUT=$(helper 'printf "id=[%s]\n" "$(app_broker_id)"')
  has "$OUT" "id=[cid-77]"
  local state
  for state in false none; do
    export STUB_RUNNING=$state
    OUT=$(helper 'printf "id=[%s]\n" "$(app_broker_id)"')
    has "$OUT" "id=[]"
    has "$OUT" "after rc=0"
  done
}

# The broker that ran before a failed stop or restart still runs: its listeners are opened again.
t_listeners_back_reopens_the_broker_that_still_runs() {
  export STUB_RUNNING=true STUB_ID=cid-1 STUB_EXEC=ok
  OUT=$(helper 'app_listeners_back cid-1')
  has "$OUT" "upgrade.sh: WARNING: woow-emqx was not stopped: it still runs, and its MQTT listeners are open again"
  has "$OUT" "after rc=0"
  [[ $(execs) == "exec woow-emqx /opt/emqx/bin/emqx eval $(start_eval)" ]] \
    || die_t "unexpected podman exec calls:"$'\n'"$(execs)"
  # what `emqx ctl listeners start <id>` does, for every enabled listener that does not run
  has "$(start_eval)" 'emqx_listeners:start_listener(Id)} || {Id, #{enable := true, running := false}} <- emqx_listeners:list()]'
}

# A listener that could not be started again, or a call that fails, is reported: return 1, never fatal.
t_listeners_back_reports_what_it_could_not_open() {
  local mode
  for mode in partial fail; do
    : >"$STUB_CALLS"
    export STUB_RUNNING=true STUB_ID=cid-1 STUB_EXEC=$mode
    OUT=$(helper 'app_listeners_back cid-1')
    has "$OUT" "woow-emqx was not stopped: it still runs, and its MQTT listeners could not all be opened again"
    has "$OUT" "after rc=1"
    hasnt "$OUT" "eaddrinuse" "the helper's log (the call's result is not shown)"
  done
}

# The broker is gone (stopped), was replaced (another ID) or the ID is unknown: nothing to open, no message.
t_listeners_back_leaves_a_stopped_or_replaced_broker_alone() {
  local case_
  for case_ in 'false cid-1 cid-1' 'none cid-1 cid-1' 'true cid-2 cid-1' 'true cid-1 -'; do
    read -r STUB_RUNNING STUB_ID before <<<"$case_"
    [[ $before != - ]] || before=''
    export STUB_RUNNING STUB_ID STUB_EXEC=ok
    : >"$STUB_CALLS"
    OUT=$(helper "app_listeners_back '$before'")
    [[ $OUT == 'after rc=0' ]] || die_t "[$case_]: unexpected output:"$'\n'"$OUT"
    [[ -z $(execs) ]] || die_t "[$case_]: podman exec was called"
  done
}

# Under QL_DRY_RUN=1 app_stop_listeners stops nothing, so app_listeners_back gives nothing back (no podman exec).
t_listeners_back_gives_nothing_back_under_a_dry_run() {
  export STUB_RUNNING=true STUB_ID=cid-1 STUB_EXEC=ok QL_DRY_RUN=1
  OUT=$(helper 'app_listeners_back cid-1')
  [[ $OUT == 'after rc=0' ]] || die_t "unexpected output:"$'\n'"$OUT"
  [[ -z $(execs) ]] || die_t "podman exec was called under QL_DRY_RUN=1"
}

# app_unit_broker_id: the running woow-emqx only when this package's emqx.service runs it (installed by this package,
# active, the container carries its PODMAN_SYSTEMD_UNIT label); never fatal, no podman exec.
# shellcheck disable=SC2016 # code for helper, expanded there
t_the_unit_broker_is_only_a_broker_that_this_packages_active_unit_runs() {
  installed_units
  export STUB_RUNNING=true STUB_ID=cid-9 STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active
  OUT=$(helper 'printf "id=[%s]\n" "$(app_unit_broker_id)"')
  has "$OUT" 'id=[cid-9]'
  local case_
  # another unit's label, no label, the unit not active, the container stopped or missing
  for case_ in 'true other.service active' 'true none active' 'true emqx.service inactive' \
    'false emqx.service active' 'none emqx.service active'; do
    read -r STUB_RUNNING STUB_LABEL STUB_UNIT_ACTIVE <<<"$case_"
    export STUB_RUNNING STUB_LABEL STUB_UNIT_ACTIVE
    OUT=$(helper 'printf "id=[%s]\n" "$(app_unit_broker_id)"')
    has "$OUT" 'id=[]' "[$case_]"
    has "$OUT" 'after rc=0' "[$case_]"
  done
  # this package's units are not installed (no manifest entry for emqx.container)
  rm -f -- "$HOME/.local/state/woow-quadlet/emqx/manifest"
  export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active
  OUT=$(helper 'printf "id=[%s]\n" "$(app_unit_broker_id)"')
  has "$OUT" 'id=[]' 'no manifest'
  [[ -z $(execs) ]] || die_t "podman exec was called"
}

# ---- the scripts --------------------------------------------------------------------------------

# Every place where a package script stops or restarts the broker calls app_stop_listeners shortly before. The one
# exception is uninstall.sh's ql_uninstall_units --purge: it runs after that script's own stop (checked below).
# shellcheck disable=SC2016 # the scripts' literal code is searched for
t_every_broker_stop_in_the_scripts_stops_the_listeners_first() {
  local f n line prev found=0
  while IFS=: read -r f n line; do
    found=$((found + 1))
    [[ $line == *'ql_uninstall_units "$APP" --purge'* ]] && continue
    prev=$(sed -n "$((n > 8 ? n - 8 : 1)),$((n - 1))p" "$f")
    grep -q 'app_stop_listeners' <<<"$prev" || die_t "${f#"$REPO"/}:$n stops the broker without app_stop_listeners shortly before: $line"
  done < <(grep -nE 'systemctl --user (stop|restart) [^|]*(emqx\.service|"\$\{units\[@\]\}")|podman stop |ql_uninstall_units "\$APP"' \
    "$REPO"/scripts/*.sh | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#|ql_(info|warn|die) ')
  ((found == 8)) || die_t "found $found places that stop the broker, want 8 (backup, restore, upgrade, uninstall x3, migrate-legacy x2): a new one needs app_stop_listeners, then update this count"
}

# scripts/upgrade.sh: the rollback stops the listeners after it put the saved units back and before it restarts them
# (the saved units can predate the unit's own listener stop); a restart that did not replace the broker gets the
# listeners opened again and stops the script with its own message.
# shellcheck disable=SC2016 # upgrade.sh's literal code is searched for
t_upgrade_rollback_stops_the_listeners_and_reopens_them_when_the_restart_fails() {
  in_order scripts/upgrade.sh 'app_snapshot_restore "$snap/units"' 'broker=$(app_broker_id)' 'app_stop_listeners' \
    'systemctl --user restart "${units[@]}" || true' 'if [[ -n $broker && $(app_broker_id) == "$broker" ]]; then' \
    'if app_listeners_back "$broker"; then' 'the rollback could not restart the broker' 'if ql_wait_container_healthy woow-emqx 180'
  [[ $(grep -c 'app_stop_listeners' "$REPO/scripts/upgrade.sh") == 1 ]] || die_t "upgrade.sh calls app_stop_listeners more than once"
}

# scripts/backup.sh --cold: scripts/upgrade.sh --cold takes it before it installs the new units, so the stop runs
# under the unit before this change: the listeners are stopped right before it, and a failed stop gives them back.
# shellcheck disable=SC2016 # literal code
t_the_cold_backup_stops_the_listeners_before_it_stops_the_broker() {
  in_order scripts/backup.sh 'if ((cold)); then' 'broker=$(app_broker_id)' 'app_stop_listeners' \
    'if ! systemctl --user stop emqx.service; then' 'app_listeners_back "$broker" || true' 'ql_cleanup restart start_again'
  in_order scripts/upgrade.sh 'started=$(date +%s.%6N)' '"$REPO/scripts/backup.sh" "${backup_args[@]}"' '"$REPO/scripts/install.sh" --no-smoke'
}

# scripts/upgrade.sh --cold: no start under the installed units between the cold copy and install.sh (they can predate
# the start gate, and opened the MQTT listeners while the broker booted). The running images are recorded and the new
# ones pulled first; the cold backup leaves the broker stopped (--leave-stopped: no start_again and no health wait once
# the copy is made, while a failed copy still starts it again); a hook starts the units again when upgrade.sh ends
# before install.sh started them. Without --cold nothing of this runs.
# shellcheck disable=SC2016 # literal code
t_the_cold_upgrade_starts_the_broker_only_under_the_new_units() {
  in_order scripts/upgrade.sh 'ql_lock "$APP"' ': >"$snap/images.txt"' 'start_stopped() {' 'if ((no_backup == 0)); then' \
    'if ((cold)); then' 'ql_pull_images "$REPO/quadlet"' 'ql_cleanup cold_start start_stopped' \
    'backup_args+=(--leave-stopped)' '"$REPO/scripts/backup.sh" "${backup_args[@]}"' 'app_snapshot "$snap/units"' \
    '"$REPO/scripts/install.sh" --no-smoke'
  in_order scripts/upgrade.sh 'start_stopped() {' 'active | activating | reloading | refreshing) ;;' \
    'systemctl --user start --no-block "$u"'
  in_order scripts/backup.sh '--leave-stopped) leave_stopped=1 ;;' '((cold || !leave_stopped)) || ql_die' \
    '>"$dest/image.txt"' 'if ((cold)); then' 'ql_cleanup restart start_again' 'ql_backup_volume woow_emqx_data' \
    'ql_cleanup_clear restart' 'if ((leave_stopped)); then' 'stopped (--leave-stopped)' '    start_again' \
    'app_wait_healthy woow-emqx 180 emqx.service'
  [[ $(grep -cF 'backup_args+=(--leave-stopped)' "$REPO/scripts/upgrade.sh") == 1 ]] ||
    die_t "upgrade.sh must pass --leave-stopped in exactly one place (with --cold)"
}

# --leave-stopped alone is refused before anything is touched.
t_the_backup_refuses_leave_stopped_without_cold() {
  local out rc=0
  out=$("$REPO/scripts/backup.sh" --leave-stopped 2>&1) || rc=$?
  [[ $rc == 1 ]] || die_t "rc $rc, want 1: $out"
  has "$out" '--leave-stopped needs --cold'
  [[ ! -s $STUB_CALLS ]] || die_t "it called podman or systemctl:"$'\n'"$(cat "$STUB_CALLS")"
}

# scripts/restore.sh (a cold volume): the same, before the pre-restore copy.
# shellcheck disable=SC2016 # literal code
t_the_cold_restore_stops_the_listeners_before_it_stops_the_broker() {
  in_order scripts/restore.sh 'woow_emqx_data-*.tar)' 'broker=$(app_broker_id)' 'app_stop_listeners' \
    'if ! systemctl --user stop emqx.service; then' 'app_listeners_back "$broker" || true' 'ql_backup_volume woow_emqx_data "$pre"'
}

# scripts/uninstall.sh: the listener stop only for this package's broker and right before the unit stop, the listeners
# back after it; with --purge only after the confirmation, and nothing deleted while that broker still runs.
# shellcheck disable=SC2016 # literal code
t_uninstall_stops_the_listeners_first_and_purge_only_after_the_confirmation() {
  in_order scripts/uninstall.sh 'if ((!purge)); then' 'broker=$(app_unit_broker_id)' '[[ -z $broker ]] || app_stop_listeners' \
    'ql_uninstall_units "$APP"' 'listeners_back "$broker"' 'app_confirm "$APP"' 'if [[ ${QL_DRY_RUN:-0} != 1 ]]; then'
  local confirm stop2 sysstop back2 die2 backup
  confirm=$(line_of scripts/uninstall.sh 'app_confirm "$APP"')
  stop2=$(line_of scripts/uninstall.sh '[[ -z $broker ]] || app_stop_listeners' 2)
  sysstop=$(line_of scripts/uninstall.sh 'systemctl --user stop emqx-ngrok.service emqx-entrance.service emqx.service')
  back2=$(line_of scripts/uninstall.sh 'listeners_back "$broker"' 2)
  die2=$(line_of scripts/uninstall.sh 'nothing was purged')
  backup=$(line_of scripts/uninstall.sh 'ql_backup_volume woow_emqx_data "$final"')
  [[ -n $stop2 && -n $sysstop && -n $back2 && -n $die2 && -n $backup ]] \
    || die_t "uninstall.sh: the --purge stop, its listener stop, the listeners back or the stop before the deletions is missing"
  ((confirm < stop2 && stop2 < sysstop && sysstop < back2 && back2 < die2 && die2 < backup)) \
    || die_t "uninstall.sh --purge order: confirm $confirm, listener stop $stop2, stop $sysstop, listeners back $back2, stop before deleting $die2, final backup $backup"
  [[ $(grep 'app_stop_listeners' "$REPO/scripts/uninstall.sh" | grep -vcF '[[ -z $broker ]] || app_stop_listeners') == 0 ]] \
    || die_t "uninstall.sh calls app_stop_listeners without the app_unit_broker_id guard"
}

# The regression of the first version: uninstall.sh stopped the listeners of any running container named woow-emqx and
# never gave them back. A compose-era broker of that name on a host without these units (no manifest, no Quadlet
# label, emqx.service not loaded), a Quadlet-labelled container without this package's manifest, and a container that
# outlived its unit (installed, not active) keep their listeners: no podman exec at all, with or without --purge.
t_uninstall_leaves_the_listeners_of_a_broker_that_its_unit_stop_does_not_stop_alone() {
  export STUB_RUNNING=true STUB_LABEL=none STUB_UNIT_ACTIVE=inactive STUB_STOP=noop STUB_EXEC=ok
  local args
  for args in '' '--purge --yes' '--dry-run'; do
    : >"$STUB_CALLS"
    # shellcheck disable=SC2086 # the options are split on purpose
    OUT=$(uninstall $args)
    has "$OUT" 'rc=0' "uninstall.sh $args"
    hasnt "$OUT" 'MQTT listeners' "uninstall.sh $args"
    [[ -z $(execs) ]] || die_t "uninstall.sh $args: podman exec was called:"$'\n'"$(execs)"
  done
  export STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active
  : >"$STUB_CALLS"
  OUT=$(uninstall)
  has "$OUT" 'rc=0' 'no manifest'
  [[ -z $(execs) ]] || die_t "no manifest: podman exec was called:"$'\n'"$(execs)"
  installed_units
  export STUB_UNIT_ACTIVE=inactive
  : >"$STUB_CALLS"
  OUT=$(uninstall)
  has "$OUT" 'rc=0' 'unit not active'
  [[ -z $(execs) ]] || die_t "unit not active: podman exec was called:"$'\n'"$(execs)"
}

# This package's broker (its active unit runs it): the listeners are stopped once, right before the unit stop, and not
# opened again when the stop worked.
t_uninstall_stops_the_listeners_of_this_packages_broker_right_before_its_unit_stop() {
  installed_units
  export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active STUB_STOP=ok STUB_EXEC=ok
  OUT=$(uninstall)
  has "$OUT" 'rc=0'
  has "$OUT" 'uninstall.sh: stopped the MQTT listeners of woow-emqx first'
  hasnt "$OUT" 'open again'
  [[ $(stop_eval_calls) == 1 && $(start_eval_calls) == 0 ]] || die_t "listener calls:"$'\n'"$(execs)"
  local s u
  s=$(line_in_calls "eval $(unit_eval)") u=$(line_in_calls 'systemctl --user stop emqx.service')
  ordered "$s" "$u" || die_t "listener stop (call $s) before the unit stop (call $u):"$'\n'"$(cat "$STUB_CALLS")"
  [[ ! -e $HOME/.config/containers/systemd/emqx.container ]] || die_t "the unit file is still installed"
}

# The unit stop fails or does not reach the broker: the broker that still runs gets its listeners back; a listener that
# cannot be opened again fails the script with a message.
t_uninstall_gives_the_listeners_back_when_the_unit_stop_leaves_the_broker_running() {
  local mode s u b
  for mode in fail noop; do
    installed_units
    : >"$STUB_CALLS"
    export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active STUB_STOP=$mode STUB_EXEC=ok
    OUT=$(uninstall)
    has "$OUT" 'rc=0' "STUB_STOP=$mode"
    has "$OUT" 'stopped the MQTT listeners of woow-emqx first' "STUB_STOP=$mode"
    has "$OUT" 'uninstall.sh: WARNING: woow-emqx was not stopped: it still runs, and its MQTT listeners are open again' "STUB_STOP=$mode"
    [[ $(stop_eval_calls) == 1 && $(start_eval_calls) == 1 ]] || die_t "STUB_STOP=$mode: listener calls:"$'\n'"$(execs)"
    s=$(line_in_calls "eval $(unit_eval)") u=$(line_in_calls 'systemctl --user stop emqx.service') b=$(line_in_calls "eval $(start_eval)")
    ordered "$s" "$u" "$b" || die_t "STUB_STOP=$mode: order stop $s, unit stop $u, back $b"
  done
  installed_units
  : >"$STUB_CALLS"
  export STUB_STOP=fail STUB_EXEC=partial
  OUT=$(uninstall)
  has "$OUT" 'rc=1'
  has "$OUT" 'uninstall.sh: ERROR: woow-emqx still runs with MQTT listeners stopped'
}

# --dry-run with this package's broker: it only reports the listener stop; nothing is called or stopped.
t_uninstall_dry_run_only_reports_the_listener_stop() {
  installed_units
  export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active STUB_STOP=ok STUB_EXEC=ok
  OUT=$(uninstall --dry-run)
  has "$OUT" 'rc=0'
  has "$OUT" 'uninstall.sh: [dry-run] would stop the MQTT listeners of woow-emqx first'
  [[ -z $(execs) ]] || die_t "podman exec was called under --dry-run:"$'\n'"$(execs)"
  ! grep -q '^systemctl --user stop' "$STUB_CALLS" || die_t "a unit was stopped under --dry-run"
}

# --purge with this package's broker: the listeners are stopped right before the stop of the units, after the
# confirmation; the purge goes on when the broker stopped.
t_uninstall_purge_stops_the_listeners_of_this_packages_broker_right_before_the_stop() {
  installed_units
  export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active STUB_STOP=ok STUB_EXEC=ok
  OUT=$(uninstall --purge --yes)
  has "$OUT" 'rc=0'
  has "$OUT" 'stopped the MQTT listeners of woow-emqx first'
  has "$OUT" 'final backup:'
  [[ $(stop_eval_calls) == 1 && $(start_eval_calls) == 0 ]] || die_t "listener calls:"$'\n'"$(execs)"
  local s u
  s=$(line_in_calls "eval $(unit_eval)") u=$(line_in_calls 'systemctl --user stop emqx-ngrok.service emqx-entrance.service emqx.service')
  ordered "$s" "$u" || die_t "listener stop (call $s) before the stop (call $u)"
}

# --purge when the stop leaves this package's broker running: it gets its listeners back, and nothing is deleted (the
# units, the settings and no final backup directory are left behind).
t_uninstall_purge_deletes_nothing_while_this_packages_broker_still_runs() {
  installed_units
  mkdir -p "$HOME/.config/emqx"
  : >"$HOME/.config/emqx/emqx.env"
  export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active STUB_STOP=fail STUB_EXEC=ok
  OUT=$(uninstall --purge --yes)
  has "$OUT" 'rc=1'
  has "$OUT" 'woow-emqx was not stopped: it still runs, and its MQTT listeners are open again'
  has "$OUT" 'uninstall.sh: ERROR: emqx.service did not stop woow-emqx: it still runs and serves its clients, and nothing was purged'
  [[ $(stop_eval_calls) == 1 && $(start_eval_calls) == 1 ]] || die_t "listener calls:"$'\n'"$(execs)"
  [[ -f $HOME/.config/containers/systemd/emqx.container && -f $HOME/.config/emqx/emqx.env ]] || die_t "something was deleted"
  [[ -z $(ls -A "$HOME/.local/share/woow-backups/emqx" 2>/dev/null) ]] \
    || die_t "a final backup directory was left: $(ls -A "$HOME/.local/share/woow-backups/emqx")"
}

# scripts/migrate-legacy.sh: the cutover stops the legacy broker's listeners before podman stop (no unit does it for
# that container) and gives them back if the stop fails; its rollback stops them only for this package's broker, right
# before the unit stop, with the hook that gives them back armed first.
# shellcheck disable=SC2016 # literal code
t_migrate_legacy_stops_the_listeners_of_the_legacy_broker_first() {
  in_order scripts/migrate-legacy.sh 'DOWN_FROM=$(now_s)' 'legacy_id=$(app_broker_id "$container")' \
    'app_stop_listeners "$container"' 'if ! podman stop -t 60 "$container" >/dev/null; then' \
    'app_listeners_back "$legacy_id" "$container" || true' '! running "$container" || ql_die "$container is still running"'
  in_order scripts/migrate-legacy.sh 'rollback() {' 'app_confirm ROLLBACK' 'broker=$(app_unit_broker_id)' \
    'if [[ -n $broker ]]; then' 'app_stop_listeners' 'ql_cleanup listeners_back rollback_listeners_back "$broker"' \
    'ql_uninstall_units "$APP"' 'not a Quadlet leftover' 'app_legacy_restore'
}

# The rollback's regression: it stopped the listeners of any running woow-emqx, and when that container was not a Quadlet
# leftover it stopped with an error and nothing gave them back. A compose-era woow-emqx (no Quadlet label) next to this
# package's installed units keeps its listeners whether the unit is active or not: no podman exec at all.
t_migrate_rollback_leaves_the_listeners_of_a_woow_emqx_that_no_unit_stop_stops_alone() {
  local active
  for active in inactive active; do
    migrated
    : >"$STUB_CALLS"
    export STUB_RUNNING=true STUB_LABEL=none STUB_UNIT_ACTIVE=$active STUB_STOP=noop STUB_EXEC=ok
    OUT=$(rollback)
    has "$OUT" 'rc=1' "unit $active"
    has "$OUT" 'migrate-legacy.sh: ERROR: container woow-emqx exists and is not a Quadlet leftover; resolve it by hand' "unit $active"
    hasnt "$OUT" 'MQTT listeners' "unit $active"
    [[ -z $(execs) ]] || die_t "unit $active: podman exec was called:"$'\n'"$(execs)"
  done
}

# This package's broker: its listeners are stopped once, right before the unit stop, which removes it; nothing gives
# them back, and the rollback goes on to the restore of the legacy container.
t_migrate_rollback_stops_the_listeners_of_this_packages_broker_right_before_its_unit_stop() {
  migrated
  export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active STUB_STOP=ok STUB_EXEC=ok
  OUT=$(rollback)
  has "$OUT" 'migrate-legacy.sh: stopped the MQTT listeners of woow-emqx first'
  has "$OUT" "$NO_RESTORE"
  hasnt "$OUT" 'not a Quadlet leftover'
  hasnt "$OUT" 'open again'
  [[ $(stop_eval_calls) == 1 && $(start_eval_calls) == 0 ]] || die_t "listener calls:"$'\n'"$(execs)"
  local s u
  s=$(line_in_calls "eval $(unit_eval)") u=$(line_in_calls 'systemctl --user stop emqx.service')
  ordered "$s" "$u" || die_t "listener stop (call $s) before the unit stop (call $u):"$'\n'"$(cat "$STUB_CALLS")"
  ! grep -q '^rm ' "$STUB_CALLS" || die_t "a container was removed although the unit stop removed the broker"
}

# The unit stop fails and leaves this package's broker running. With the default legacy name it is the Quadlet leftover
# that the rollback removes: with its listeners still stopped (no reopening before podman rm). With another legacy
# name (--container), the rollback stops on that container while the broker still runs: it gets its listeners back.
t_migrate_rollback_removes_or_gives_back_a_broker_that_its_unit_stop_leaves_running() {
  migrated
  export STUB_RUNNING=true STUB_LABEL=emqx.service STUB_UNIT_ACTIVE=active STUB_STOP=fail STUB_EXEC=ok
  OUT=$(rollback)
  has "$OUT" 'stopped the MQTT listeners of woow-emqx first' 'default name'
  has "$OUT" "$NO_RESTORE" 'default name'
  hasnt "$OUT" 'open again' 'default name'
  [[ $(stop_eval_calls) == 1 && $(start_eval_calls) == 0 ]] || die_t "default name: listener calls:"$'\n'"$(execs)"
  local s u r b
  s=$(line_in_calls "eval $(unit_eval)") u=$(line_in_calls 'systemctl --user stop emqx.service') r=$(line_in_calls 'rm -f woow-emqx')
  ordered "$s" "$u" "$r" || die_t "default name: order listener stop $s, unit stop $u, podman rm $r:"$'\n'"$(cat "$STUB_CALLS")"
  rm -f -- "$STUB_CALLS.removed"
  migrated
  : >"$STUB_CALLS"
  export STUB_FOREIGN=legacy-x
  OUT=$(rollback --container legacy-x)
  has "$OUT" 'rc=1' 'other name'
  has "$OUT" 'migrate-legacy.sh: ERROR: container legacy-x exists and is not a Quadlet leftover; resolve it by hand' 'other name'
  has "$OUT" 'migrate-legacy.sh: WARNING: woow-emqx was not stopped: it still runs, and its MQTT listeners are open again' 'other name'
  [[ $(stop_eval_calls) == 1 && $(start_eval_calls) == 1 ]] || die_t "other name: listener calls:"$'\n'"$(execs)"
  s=$(line_in_calls "eval $(unit_eval)") u=$(line_in_calls 'systemctl --user stop emqx.service') b=$(line_in_calls "eval $(start_eval)")
  ordered "$s" "$u" "$b" || die_t "other name: order listener stop $s, unit stop $u, back $b"
  ! grep -q '^rm ' "$STUB_CALLS" || die_t "other name: a container was removed"
}

run() {
  local t=$1 log rc
  [[ -z $FILTER || $t == *"$FILTER"* ]] || return 0
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    mkdir -p "$T/home" "$T/bin" "$T/run"
    write_podman_stub "$T/bin"
    write_systemctl_stub "$T/bin"
    export HOME=$T/home STUB_CALLS=$T/calls XDG_RUNTIME_DIR=$T/run
    : >"$STUB_CALLS"
    export PATH="$T/bin:$PATH"
    unset STUB_RUNNING STUB_EXEC STUB_ID STUB_LABEL STUB_UNIT_ACTIVE STUB_STOP STUB_FOREIGN QL_DRY_RUN QL_LOG_PREFIX \
      QL_STATE_ROOT QL_CONFIG_ROOT QL_SYSTEMD_USER_DIR QL_QUADLET_DIR QL_QUADLET_BIN QL_USER_GENERATOR QL_SD_PRIVATE \
      QL_LOCK_HELD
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
